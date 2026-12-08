use ci_cgi::{
    api, branch_entries, branch_get_results, commitdir_get_results_full,
    format_duration, ktestrc_read, Ktestrc, BranchEntry,
    TestStatus,
};
use clap::{Parser, Subcommand};
use std::io::Read;

#[derive(Parser)]
#[command(about = "CLI interface for bcachefs CI test results")]
struct Args {
    #[command(subcommand)]
    command: Command,

    /// Read from local output_dir (default if the local config exists)
    #[arg(long, global = true)]
    local: bool,

    /// Fetch capnp over HTTPS from remote URL
    #[arg(long, global = true)]
    remote: Option<String>,

    /// CI user: query the dashboard over HTTPS instead of local state.
    /// Needs no git repos, no results mirror, no config beyond the
    /// dashboard URL.
    #[arg(long, short, global = true)]
    user: Option<String>,

    /// Dashboard URL for --user mode
    #[arg(long, global = true, default_value = "https://evilpiepirate.org/~testdashboard/ci")]
    dashboard: String,

    /// Branch context for `show` in --user mode (the server resolves
    /// commits against the branch's repo)
    #[arg(long, short, global = true)]
    branch: Option<String>,

    /// Output as JSON
    #[arg(long, global = true)]
    json: bool,

    /// Only tests whose name matches this regex: log counts only those,
    /// show and grep look only at those
    #[arg(long, short, global = true)]
    test: Option<String>,
}

// ---- server mode: the dashboard's format=json API (ci_cgi::api) ------------

fn server_get<T: serde::de::DeserializeOwned>(url: &str) -> anyhow::Result<T> {
    let resp = reqwest::blocking::get(url)?;
    let status = resp.status();
    let body = resp.bytes()?;
    if !status.is_success() {
        if let Ok(e) = serde_json::from_slice::<api::ApiError>(&body) {
            anyhow::bail!("{}", e.error);
        }
        anyhow::bail!("{} fetching {}", status, url);
    }
    if body.starts_with(b"<") {
        anyhow::bail!(
            "server returned HTML, not JSON — dashboard at {} predates format=json?",
            url.split('?').next().unwrap_or(url)
        );
    }
    Ok(serde_json::from_slice(&body)?)
}

/// A dashboard query, the test filter passed on: the server applies it.
fn server_url(dashboard: &str, params: &[(&str, &str)], test: Option<&str>) -> anyhow::Result<reqwest::Url> {
    let mut url = reqwest::Url::parse_with_params(dashboard, params)?;
    if let Some(test) = test {
        url.query_pairs_mut().append_pair("test", test);
    }
    url.query_pairs_mut().append_pair("format", "json");
    Ok(url)
}

fn server_log(dashboard: &str, user: &str, branch: &str, test: Option<&str>) -> anyhow::Result<Vec<BranchEntry>> {
    server_get(server_url(dashboard, &[("user", user), ("branch", branch)], test)?.as_str())
}

fn server_show(
    dashboard: &str,
    user: &str,
    branch: &str,
    commit: &str,
    test: Option<&str>,
) -> anyhow::Result<api::CommitTests> {
    server_get(server_url(dashboard, &[("user", user), ("branch", branch), ("commit", commit)], test)?.as_str())
}

fn server_branches(dashboard: &str, user: &str) -> anyhow::Result<api::UserBranches> {
    server_get(&format!("{}?user={}&format=json", dashboard, user))
}

#[derive(Subcommand)]
enum Command {
    /// Branch log: commit list with pass/fail counts
    Log {
        /// Git ref — branch name resolved against ci_remote,
        /// or explicit remote/branch (e.g. bcachefs/bcachefs-testing)
        branch: String,
    },
    /// Commit detail: per-test status and duration
    Show {
        /// Commit hash (prefix ok)
        commit: String,
    },
    /// List branches from CI user config
    Branches,
    /// Fetch and display test log
    Logs {
        /// Commit hash (prefix ok)
        commit: String,
        /// Test name (or substring to filter).
        /// If omitted, lists failed tests.
        test: Option<String>,
        /// Show full log instead of summary
        #[arg(long, short)]
        full: bool,
    },
    /// Search the logs of a branch's tests (--branch; --test to narrow) for
    /// a regex: each matching line as commit, test, line. Failed tests'
    /// logs only, unless --all. With --user the server searches them.
    Grep {
        /// Regex to search the logs for
        pattern: String,
        /// Passed tests' logs too: a test that repaired what it hit passes
        #[arg(long)]
        all: bool,
    },
    /// Fetch CI user config from server
    PullConfig,
    /// Push CI user config to server
    PushConfig,
}

// ANSI color helpers
fn color_passed(s: &str) -> String   { format!("\x1b[32m{}\x1b[0m", s) }
fn color_failed(s: &str) -> String   { format!("\x1b[31m{}\x1b[0m", s) }
fn color_inprog(s: &str) -> String   { format!("\x1b[33m{}\x1b[0m", s) }
fn color_dim(s: &str) -> String      { format!("\x1b[2m{}\x1b[0m", s) }

fn color_status(status: TestStatus) -> String {
    let s = status.to_str();
    match status {
        TestStatus::Passed     => color_passed(s),
        TestStatus::Failed     => color_failed(s),
        TestStatus::Inprogress => color_inprog(s),
        _                      => color_dim(s),
    }
}

/// Resolve a branch name to a git ref, trying:
/// 1. ci_remote/name (e.g. "bcachefs/bcachefs-testing") — preferred, tracks remote
/// 2. The name as-is (e.g. explicit "bcachefs/bcachefs-testing", "HEAD", a commit hash)
fn resolve_branch(repo: &git2::Repository, ktest: &Ktestrc, name: &str) -> anyhow::Result<String> {
    // Try ci_remote/name first — we want the remote tracking branch, not a stale local
    if let Some(ref remote) = ktest.ci_remote {
        let with_remote = format!("{}/{}", remote, name);
        if repo.revparse_single(&with_remote).is_ok() {
            return Ok(with_remote);
        }
    }

    // Fall back to as-is (explicit ref, commit hash, etc.)
    if repo.revparse_single(name).is_ok() {
        return Ok(name.to_string());
    }

    anyhow::bail!("can't resolve '{}' — try a full ref like 'remote/branch'", name)
}

/// Open the git repo a branch's commits live in. Branches name their
/// repo in the user config (e.g. bcachefs-tools); fall back to
/// linux_repo for branches not found there.
fn open_branch_repo(ktest: &Ktestrc, branch: &str) -> anyhow::Result<git2::Repository> {
    let repo_path = (|| -> Option<std::path::PathBuf> {
        let config = std::fs::read_to_string(user_config_path(ktest)).ok()?;
        let userrc = ci_cgi::users::userrc_read_str(&config).ok()?;
        let b = userrc.branches.get(branch)?;
        ktest.repo_path(&b.repo).map(|p| p.to_path_buf())
    })().unwrap_or_else(|| ktest.linux_repo.clone());

    Ok(git2::Repository::open(repo_path)?)
}

/// Expand a short commit prefix to a full hash by matching against the
/// result dirs in output_dir — the authoritative set of tested commits,
/// and the same place commitdir_get_results_full reads from. Avoids
/// guessing which git repo a bare commit hash belongs to.
fn resolve_commit_prefix(ktest: &Ktestrc, prefix: &str) -> anyhow::Result<String> {
    if prefix.len() >= 40 {
        return Ok(prefix.to_string());
    }

    let mut matches: Vec<String> = std::fs::read_dir(&ktest.output_dir)?
        .filter_map(|d| d.ok())
        .filter_map(|d| d.file_name().into_string().ok())
        .filter(|name| name.len() == 40 && name.starts_with(prefix))
        .collect();
    matches.sort();
    matches.dedup();

    match matches.len() {
        0 => anyhow::bail!("no test results for commit {}", prefix),
        1 => Ok(matches.pop().unwrap()),
        n => anyhow::bail!("ambiguous commit prefix {} ({} matches)", prefix, n),
    }
}

fn cmd_log(
    branch: &str,
    tests: &regex::Regex,
    ktest: &Ktestrc,
    json: bool,
) -> anyhow::Result<()> {
    unsafe {
        git2::opts::set_verify_owner_validation(false)
            .expect("set_verify_owner_validation should never fail");
    }

    let repo = open_branch_repo(ktest, branch)?;
    let gitref = resolve_branch(&repo, ktest, branch)?;
    let results = branch_get_results(&repo, ktest, None, None, Some(&gitref), tests)
        .map_err(|e| anyhow::anyhow!(e))?;

    let entries = branch_entries(results);
    render_log(&entries, branch, json)
}

fn render_log(entries: &[BranchEntry], branch: &str, json: bool) -> anyhow::Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(entries)?);
        return Ok(());
    }

    if entries.is_empty() {
        println!("No results for {}", branch);
        return Ok(());
    }

    // Header
    println!("{:<14} {:>6} {:>6} {:>6} {:>6} {:>8}  {}",
        "COMMIT", "PASS", "FAIL", "FTRUN", "INPRO", "DURATION", "MESSAGE");
    println!("{}", "-".repeat(80));

    for e in entries {
        let subject = e.message.lines().next().unwrap_or("");
        let subject = if subject.len() > 50 { &subject[..50] } else { subject };

        let commit = if e.commit_id.len() >= 12 { &e.commit_id[..12] } else { &e.commit_id };

        let pass_s = format!("{}", e.passed);
        let fail_s = format!("{}", e.failed);

        println!("{:<14} {:>6} {:>6} {:>6} {:>6} {:>8}  {}",
            commit,
            if e.passed > 0 { color_passed(&pass_s) } else { pass_s },
            if e.failed > 0 { color_failed(&fail_s) } else { fail_s },
            e.failed_to_run,
            e.inprogress,
            format_duration(e.duration),
            subject,
        );
    }

    Ok(())
}

fn cmd_show(
    commit: &str,
    tests: &regex::Regex,
    ktest: &Ktestrc,
    json: bool,
) -> anyhow::Result<()> {
    let commit = resolve_commit_prefix(ktest, commit)?;

    let full = commitdir_get_results_full(ktest, &commit)?;

    let detail = api::CommitTests {
        commit,
        message: full.message.clone(),
        tests: full
            .tests
            .iter()
            .filter(|(name, _)| tests.is_match(name))
            .map(|(name, r)| api::TestEntry {
                name: name.clone(),
                status: r.status.to_str().to_string(),
                duration: r.duration,
            })
            .collect(),
    };
    render_show(&detail, json)
}

fn render_show(detail: &api::CommitTests, json: bool) -> anyhow::Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(detail)?);
        return Ok(());
    }

    if !detail.message.is_empty() {
        let subject = detail.message.lines().next().unwrap_or("");
        println!("{} {}", detail.commit, subject);
        println!();
    }

    if detail.tests.is_empty() {
        println!("No test results for {}", detail.commit);
        return Ok(());
    }

    // Sort tests: failed first, then in-progress, then passed, then rest
    let mut tests: Vec<_> = detail.tests.iter().collect();
    tests.sort_by_key(|t| match TestStatus::from_str(&t.status) {
        TestStatus::Failed     => 0,
        TestStatus::Inprogress => 1,
        TestStatus::Notrun     => 2,
        TestStatus::Unknown    => 3,
        TestStatus::FailedToRun => 4,
        TestStatus::Passed     => 5,
    });

    println!("{:<60} {:>12} {:>8}", "TEST", "STATUS", "DURATION");
    println!("{}", "-".repeat(82));

    for t in &tests {
        println!("{:<60} {:>12} {:>8}",
            t.name,
            color_status(TestStatus::from_str(&t.status)),
            format_duration(t.duration),
        );
    }

    fn count(tests: &[api::TestEntry], s: TestStatus) -> usize {
        tests.iter().filter(|t| TestStatus::from_str(&t.status) == s).count()
    }
    let total_duration: u64 = detail.tests.iter().map(|t| t.duration).sum();

    println!();
    println!("{} total: {} passed, {} failed, {} in progress, {}",
        detail.tests.len(),
        color_passed(&count(&detail.tests, TestStatus::Passed).to_string()),
        color_failed(&count(&detail.tests, TestStatus::Failed).to_string()),
        count(&detail.tests, TestStatus::Inprogress),
        format_duration(total_duration),
    );

    Ok(())
}

fn user_config_path(ktest: &Ktestrc) -> std::path::PathBuf {
    ktest.output_dir.join("ci-user.json5")
}

fn ci_scp_path(ktest: &Ktestrc) -> anyhow::Result<String> {
    let host = ktest.ci_host.as_deref()
        .ok_or_else(|| anyhow::anyhow!("ci_host not set in config"))?;
    Ok(format!("{}:ci.json5", host))
}

fn cmd_pull_config(ktest: &Ktestrc) -> anyhow::Result<()> {
    let remote = ci_scp_path(ktest)?;
    let dest = user_config_path(ktest);
    let _ = std::fs::create_dir_all(&ktest.output_dir);

    let status = std::process::Command::new("scp")
        .arg(&remote)
        .arg(&dest)
        .status()?;

    if !status.success() {
        anyhow::bail!("scp {} failed — you may need to set up ~/ci.json5 on the server", remote);
    }

    println!("Config saved to {}", dest.display());
    Ok(())
}

fn cmd_push_config(ktest: &Ktestrc) -> anyhow::Result<()> {
    let remote = ci_scp_path(ktest)?;
    let src = user_config_path(ktest);

    if !src.exists() {
        anyhow::bail!("no local config at {} — run pull-config first", src.display());
    }

    let status = std::process::Command::new("scp")
        .arg(&src)
        .arg(&remote)
        .status()?;

    if !status.success() {
        anyhow::bail!("scp failed");
    }

    println!("Config pushed to {}", remote);
    Ok(())
}

fn cmd_branches(ktest: &Ktestrc, json: bool) -> anyhow::Result<()> {
    let config_path = user_config_path(ktest);
    let config = std::fs::read_to_string(&config_path)
        .map_err(|_| anyhow::anyhow!("no user config — run `ci-status pull-config` first"))?;
    let userrc = ci_cgi::users::userrc_read_str(&config)?;

    if json {
        let branches: Vec<serde_json::Value> = userrc.branches.iter().map(|(name, b)| {
            serde_json::json!({
                "name": name,
                "fetch": &b.fetch,
                "test_groups": &b.test_groups,
            })
        }).collect();
        println!("{}", serde_json::to_string_pretty(&branches)?);
        return Ok(());
    }

    for (name, b) in &userrc.branches {
        let tests = b.test_groups.join(", ");
        println!("{:<40} {}", name, color_dim(&tests));
    }

    Ok(())
}

/// A log, as text: the console's escape sequences aren't always UTF-8.
fn decompress_brotli(data: &[u8]) -> anyhow::Result<String> {
    let mut decoder = brotli::Decompressor::new(data, 4096);
    let mut output = Vec::new();
    decoder.read_to_end(&mut output)?;
    Ok(String::from_utf8_lossy(&output).into_owned())
}

fn fetch_log(ktest: &Ktestrc, commit: &str, test: &str, full: bool) -> anyhow::Result<String> {
    let filename = if full { "full_log.br" } else { "log.br" };

    // Try local first
    let local_path = ktest.output_dir.join(commit).join(test).join(filename);
    if local_path.exists() {
        let data = std::fs::read(&local_path)?;
        return decompress_brotli(&data);
    }

    // Fall back to remote
    let ci_url = ktest.ci_url.as_deref()
        .ok_or_else(|| anyhow::anyhow!("no ci_url configured and log not found locally"))?;

    let url = format!("{}/{}/{}/{}", ci_url, commit, test, filename);
    let resp = reqwest::blocking::get(&url)?;

    if !resp.status().is_success() {
        anyhow::bail!("HTTP {} fetching {}", resp.status(), url);
    }

    let data = resp.bytes()?;
    decompress_brotli(&data)
}

fn cmd_logs(
    commit: &str,
    test: Option<&str>,
    full: bool,
    ktest: &Ktestrc,
) -> anyhow::Result<()> {
    let commit = resolve_commit_prefix(ktest, commit)?;

    let results = commitdir_get_results_full(ktest, &commit)?;

    match test {
        Some(filter) => {
            // Find matching test(s)
            let matches: Vec<_> = results.tests.iter()
                .filter(|(name, _)| name.contains(filter))
                .collect();

            if matches.is_empty() {
                anyhow::bail!("no test matching '{}' for commit {}", filter, &commit[..12]);
            }

            if matches.len() > 1 {
                // Multiple matches — list them
                eprintln!("Multiple tests match '{}' — showing all:\n", filter);
                for (name, r) in &matches {
                    eprintln!("  {} {}", color_status(r.status), name);
                }
                eprintln!();

                // If there's an exact match, use it; otherwise show the first failed one
                let exact = matches.iter().find(|(name, _)| *name == filter);
                let first_failed = matches.iter().find(|(_, r)| r.status == TestStatus::Failed);
                let chosen = exact.or(first_failed).unwrap_or(&matches[0]);

                eprintln!("Showing log for: {}\n", chosen.0);
                let log = fetch_log(ktest, &commit, chosen.0, full)?;
                print!("{}", log);
            } else {
                let (name, _) = matches[0];
                let log = fetch_log(ktest, &commit, name, full)?;
                print!("{}", log);
            }
        }
        None => {
            // No test specified — list failed tests
            let mut failed: Vec<_> = results.tests.iter()
                .filter(|(_, r)| r.status == TestStatus::Failed)
                .collect();
            failed.sort_by_key(|(name, _)| (*name).clone());

            if failed.is_empty() {
                println!("No failed tests for {}", &commit[..12]);
                return Ok(());
            }

            println!("{} failed tests for {}:\n", failed.len(), &commit[..12]);
            for (i, (name, r)) in failed.iter().enumerate() {
                println!("  {:>3}. {} ({}s)", i + 1, name, r.duration);
            }
            println!("\nUse: ci-status logs {} <test-name-or-substring>", &commit[..12]);
        }
    }

    Ok(())
}

fn server_grep(
    dashboard: &str,
    user: &str,
    branch: &str,
    test: Option<&str>,
    pattern: &str,
    all: bool,
) -> anyhow::Result<Vec<api::LogMatch>> {
    let mut params = vec![("user", user), ("branch", branch), ("grep", pattern)];
    if all {
        params.push(("all", "1"));
    }
    server_get(server_url(dashboard, &params, test)?.as_str())
}

fn cmd_grep(branch: &str, test: &regex::Regex, pattern: &str, all: bool, ktest: &Ktestrc)
    -> anyhow::Result<Vec<api::LogMatch>>
{
    let pattern = regex::Regex::new(pattern)?;
    let repo = open_branch_repo(ktest, branch)?;
    let gitref = resolve_branch(&repo, ktest, branch)?;
    let results = branch_get_results(&repo, ktest, None, None, Some(&gitref), test)
        .map_err(|e| anyhow::anyhow!(e))?;
    Ok(ci_cgi::grep_logs(ktest, &results, &pattern, all))
}

fn render_grep(matches: &[api::LogMatch], json: bool) -> anyhow::Result<()> {
    if json {
        println!("{}", serde_json::to_string_pretty(matches)?);
        return Ok(());
    }
    for m in matches {
        println!("{} {}: {}", &m.commit[..m.commit.len().min(12)], m.test, m.line);
    }
    eprintln!("{} matching lines", matches.len());
    Ok(())
}

fn main() {
    // expected failures (bad ref, missing log, no config) print as one
    // clean line; returning Err from main Debug-prints the whole anyhow
    // backtrace whenever RUST_BACKTRACE is set
    if let Err(e) = run() {
        eprintln!("ci-status: {:#}", e);
        std::process::exit(1);
    }
}

fn run() -> anyhow::Result<()> {
    let args = Args::parse();

    // --user: pure server mode. Everything over HTTPS from the dashboard;
    // no local repos, no results mirror, no config required.
    let test = args.test.as_deref();
    let branch = || args.branch.as_deref().ok_or_else(|| {
        anyhow::anyhow!("needs --branch (the server resolves commits per-branch)")
    });

    if let Some(ref user) = args.user {
        return match args.command {
            Command::Log { ref branch } => {
                let entries = server_log(&args.dashboard, user, branch, test)?;
                render_log(&entries, branch, args.json)
            }
            Command::Show { ref commit } => {
                let detail = server_show(&args.dashboard, user, branch()?, commit, test)?;
                render_show(&detail, args.json)
            }
            Command::Grep { ref pattern, all } => {
                let matches = server_grep(&args.dashboard, user, branch()?, test, pattern, all)?;
                render_grep(&matches, args.json)
            }
            Command::Branches => {
                let b = server_branches(&args.dashboard, user)?;
                if args.json {
                    println!("{}", serde_json::to_string_pretty(&b)?);
                } else {
                    for name in &b.branches {
                        println!("{}", name);
                    }
                }
                Ok(())
            }
            _ => anyhow::bail!("--user mode supports log, show, grep and branches"),
        };
    }

    let mut ktest = ktestrc_read()?;

    // --remote overrides ci_url from config
    if let Some(ref url) = args.remote {
        ktest.ci_url = Some(url.clone());
    }

    let tests = regex::Regex::new(test.unwrap_or(""))?;

    match args.command {
        Command::Log { ref branch } => {
            cmd_log(branch, &tests, &ktest, args.json)
        }
        Command::Show { ref commit } => {
            cmd_show(commit, &tests, &ktest, args.json)
        }
        Command::Grep { ref pattern, all } => {
            let matches = cmd_grep(branch()?, &tests, pattern, all, &ktest)?;
            render_grep(&matches, args.json)
        }
        Command::Logs { ref commit, ref test, full } => {
            cmd_logs(commit, test.as_deref(), full, &ktest)
        }
        Command::Branches => {
            cmd_branches(&ktest, args.json)
        }
        Command::PullConfig => {
            cmd_pull_config(&ktest)
        }
        Command::PushConfig => {
            cmd_push_config(&ktest)
        }
    }
}
