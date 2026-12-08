use anyhow;
use anyhow::Context;
use serde_derive::Deserialize;
use std::collections::{BTreeMap, HashMap};
use std::fs::{create_dir_all, read_to_string, File};
use std::io::prelude::*;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub mod api;
pub mod branchlog_capnp;
pub mod durations_capnp;
pub mod jobs;
pub mod testresult_capnp;
pub mod users;
pub use users::RcTestGroup;
pub use users::Userrc;

pub fn git_get_commit(
    repo: &git2::Repository,
    reference: String,
) -> Result<git2::Commit<'_>, git2::Error> {
    let r = repo.revparse_single(&reference);
    if let Err(e) = r {
        eprintln!(
            "Error from resolve_reference_from_short_name {} in {}: {}",
            reference,
            repo.path().display(),
            e
        );
        return Err(e);
    }

    let r = r.unwrap().peel_to_commit();
    if let Err(e) = r {
        eprintln!(
            "Error from peel_to_commit {} in {}: {}",
            reference,
            repo.path().display(),
            e
        );
        return Err(e);
    }
    r
}

/// One worker host in the `executors` config: the daemon expands this
/// into `slots` named executors (`<host>:0` … `<host>:slots-1`), each a
/// slot it ssh's into to run jobs.
#[derive(Deserialize, Clone, Debug)]
pub struct ExecutorHost {
    pub slots: u32,
}

/// One entry in the `repos` config, keyed by repo short name.
///
/// The daemon fetches every user's branch into the single shared local
/// repo at `path` (as `<user>/<branch>` refs), so an external
/// contributor's commits live there even though they were never pushed
/// to the public upstream `url`. Workers therefore check out from
/// `path_url` — a git:// serving of `path` — and not from `url`, which
/// only carries the maintainer's own commits.
///
/// git:// and never ssh, so a fleet of concurrent fetches can't storm
/// the jobserver's sshd.
#[derive(Deserialize, Clone, Debug)]
pub struct RepoConfig {
    /// Local shared repo the daemon fetches all users' branches into.
    pub path: PathBuf,
    /// Public upstream the daemon fetches this repo's branches *from*.
    pub url: String,
    /// git:// serving of `path` that workers check out *from*. Empty
    /// falls back to `url` (for repos whose upstream already carries
    /// every branch's commits).
    #[serde(default)]
    pub path_url: String,
}

#[derive(Deserialize)]
pub struct Ktestrc {
    pub linux_repo: PathBuf,
    pub output_dir: PathBuf,
    pub ktest_dir: PathBuf,
    /// Git URL workers sync their ~/ktest from before each batch (the
    /// jobserver's checkout, served like a repo path_url). Unset = no
    /// sync - but the job matrix is enumerated from the jobserver's
    /// ktest, so a stale worker fails new tests with "not found".
    #[serde(default)]
    pub ktest_url: Option<String>,
    /// Per-repo config on the jobserver, keyed by short name (e.g.
    /// "bcachefs-tools"). "linux" falls back to `linux_repo` if absent.
    #[serde(default)]
    pub repos: BTreeMap<String, RepoConfig>,
    #[serde(default)]
    pub ci_url: Option<String>,
    /// Git remote name for resolving branch refs (e.g. "bcachefs")
    #[serde(default)]
    pub ci_remote: Option<String>,
    /// SSH host for config pull/push (e.g. "evilpiepirate.org")
    #[serde(default)]
    pub ci_host: Option<String>,
    #[serde(default)]
    pub users_dir: Option<PathBuf>,
    #[serde(default)]
    pub subtest_duration_max: Option<u64>,
    #[serde(default)]
    pub subtest_duration_def: Option<u64>,
    /// How many commits back from each branch tip to preserve results
    /// for (used by gc-results and the cgi viewer). Defaults to 500.
    #[serde(default)]
    pub keep_results_commits: Option<u64>,
    /// Past this much of output_dir's filesystem used, in percent, gc-results
    /// goes on to remove results keep_results_commits keeps: oldest first -
    /// farthest from the nearest branch tip - and never those the CI still
    /// tests, within a branch's test groups' max_commits. Unset: no limit.
    #[serde(default)]
    pub results_max_used_percent: Option<u64>,
    #[serde(default)]
    pub verbose: bool,
    #[serde(default)]
    pub user_nice: BTreeMap<String, i64>,
    /// Worker hosts for the push-mode daemon, keyed by hostname.
    #[serde(default)]
    pub executors: BTreeMap<String, ExecutorHost>,
}

impl Ktestrc {
    /// Resolve a branchconfig `repo` short name to the on-disk path.
    /// Returns None if the name isn't configured (and isn't the
    /// special-case "linux" fallback).
    pub fn repo_path(&self, name: &str) -> Option<&Path> {
        if let Some(r) = self.repos.get(name) {
            Some(r.path.as_path())
        } else if name == "linux" {
            Some(self.linux_repo.as_path())
        } else {
            None
        }
    }

    /// Public upstream URL (git://…) the daemon fetches the repo's
    /// branches from. None for the "linux" fallback — workers get
    /// kernels from the store, not a fetch — and for unconfigured names.
    pub fn repo_url(&self, name: &str) -> Option<&str> {
        self.repos.get(name).map(|r| r.url.as_str())
    }

    /// git:// URL workers check the repo out from — a serving of the
    /// daemon's local `path`, which carries every user's fetched
    /// branches. Falls back to `url` when `path_url` is unset. None for
    /// the "linux" fallback and unconfigured names.
    pub fn repo_path_url(&self, name: &str) -> Option<&str> {
        self.repos.get(name).map(|r| {
            if r.path_url.is_empty() { r.url.as_str() } else { r.path_url.as_str() }
        })
    }
}

pub fn ktestrc_read() -> anyhow::Result<Ktestrc> {
    // The cgi runs as www-data under Apache, with no usable $HOME, so
    // locate the config by walking up from our own binary until we find
    // the public_html/ktest-ci.json5 in the CI user's home directory.
    let exe = std::env::current_exe().context("locating own binary")?;
    let path = exe
        .ancestors()
        .map(|dir| dir.join("public_html/ktest-ci.json5"))
        .find(|p| p.exists())
        .context("public_html/ktest-ci.json5 not found above the binary")?;
    let config = read_to_string(&path)
        .with_context(|| format!("reading {}", path.display()))?;
    let ktestrc: Ktestrc = json_five::from_str(&config)
        .with_context(|| format!("parsing {}", path.display()))?;
    Ok(ktestrc)
}

pub struct CiConfig {
    pub ktest: Ktestrc,
    pub users: BTreeMap<String, anyhow::Result<Userrc>>,
}

pub fn ciconfig_read() -> anyhow::Result<CiConfig> {
    let mut rc = CiConfig {
        ktest: ktestrc_read()?,
        users: BTreeMap::new(),
    };

    if let Some(ref users_dir) = rc.ktest.users_dir {
        for i in std::fs::read_dir(users_dir)?
            .filter_map(|x| x.ok())
            .map(|i| i.path())
            .filter(|p| p.extension().and_then(|e| e.to_str()) == Some("json5"))
        {
            rc.users.insert(
                i.file_stem().unwrap().to_string_lossy().to_string(),
                users::userrc_read(&i),
            );
        }
    }

    Ok(rc)
}

pub use testresult_capnp::test_result::Status as TestStatus;

impl TestStatus {
    pub fn from_str(status: &str) -> TestStatus {
        /* exact inverse of to_str() first - the JSON wire format */
        match status {
            "In progress"   => return TestStatus::Inprogress,
            "Passed"        => return TestStatus::Passed,
            "Failed"        => return TestStatus::Failed,
            "Not run"       => return TestStatus::Notrun,
            "Failed to run" => return TestStatus::FailedToRun,
            "Unknown"       => return TestStatus::Unknown,
            _ => {}
        }

        if status.is_empty() {
            TestStatus::Inprogress
        } else if status.contains("IN PROGRESS") {
            TestStatus::Inprogress
        } else if status.contains("PASSED") {
            TestStatus::Passed
        } else if status.contains("FAILED") {
            TestStatus::Failed
        } else if status.contains("NOTRUN") {
            TestStatus::Notrun
        } else if status.contains("FAILED TO RUN") || status.contains("NOT STARTED") {
            TestStatus::FailedToRun
        } else {
            TestStatus::Unknown
        }
    }

    pub fn to_str(&self) -> &'static str {
        match self {
            TestStatus::Inprogress => "In progress",
            TestStatus::Passed => "Passed",
            TestStatus::Failed => "Failed",
            TestStatus::Notrun => "Not run",
            TestStatus::FailedToRun => "Failed to run",
            TestStatus::Unknown => "Unknown",
        }
    }

    pub fn table_class(&self) -> &'static str {
        match self {
            TestStatus::Inprogress => "table-secondary",
            TestStatus::Passed => "table-success",
            TestStatus::Failed => "table-danger",
            TestStatus::Notrun => "table-secondary",
            TestStatus::FailedToRun => "table-secondary",
            TestStatus::Unknown => "table-secondary",
        }
    }
}

#[derive(Copy, Clone, Debug)]
pub struct TestResult {
    pub status: TestStatus,
    pub starttime: DateTime<Utc>,
    pub duration: u64,
}

pub type TestResultsMap = BTreeMap<String, TestResult>;

/// Process-wide store of per-commit test results, mirrored to per-commit
/// .capnp files for the cgi to read.
///
/// Loaded once at startup from the existing on-disk per-commit dirs
/// (stale IN PROGRESS entries are dropped — they're from a previous
/// daemon run); subsequently the in-memory map is the source of truth
/// and the capnp files are derived. Every `update` takes a global lock
/// and holds it across the merge + capnp rewrite, so concurrent updates
/// for the same commit serialise and the on-disk file always reflects
/// the latest committed snapshot.
///
/// Replaces the old read-disk-then-rewrite-capnp model, which raced when
/// two batches finished for the same commit at the same time (an older
/// snapshot's capnp could land after a newer one's, clobbering verdicts
/// and dropping the pass count).
pub struct TestResultsStore {
    output_dir: PathBuf,
    by_commit: Mutex<HashMap<String, TestResultsMap>>,
}

impl TestResultsStore {
    /// Load every commit's results from `output_dir` into memory.
    ///
    /// IN PROGRESS entries are always dropped: the previous daemon died
    /// mid-run, the subtests need to be re-emitted by desired_jobs().
    /// `clear_failed_to_run`, when set, also drops FailedToRun verdicts —
    /// for recovering after an infra event (worker/daemon version skew,
    /// /tmp full) terminalized subtests spuriously.
    ///
    /// For every dropped entry the per-subtest disk dir is removed and
    /// the per-commit capnp is rewritten, so the cgi (which reads the
    /// capnp) doesn't keep showing the cleared status on the dashboard.
    pub fn load(output_dir: PathBuf, clear_failed_to_run: bool) -> Self {
        let drop_status = |s: TestStatus| -> bool {
            s == TestStatus::Inprogress
                || (clear_failed_to_run && s == TestStatus::FailedToRun)
        };

        let mut by_commit: HashMap<String, TestResultsMap> = HashMap::new();
        if let Ok(entries) = output_dir.read_dir() {
            for e in entries.filter_map(|i| i.ok()) {
                let commit_id = e.file_name().into_string().unwrap_or_default();
                if commit_id.len() != 40
                    || !commit_id.bytes().all(|b| b.is_ascii_hexdigit())
                    || !e.path().is_dir()
                {
                    continue;
                }
                // Read the per-commit capnp - the only source of truth
                // for results at load time. A commit dir without a capnp
                // has nothing for the daemon to act on.
                let capnp_path = output_dir.join(format!("{}.capnp", commit_id));
                let mut m = match std::fs::read(&capnp_path)
                    .ok()
                    .and_then(|buf| parse_test_results(&buf).ok())
                {
                    Some(c) => c.tests,
                    None => continue,
                };
                let stale: Vec<String> = m.iter()
                    .filter(|(_, r)| drop_status(r.status))
                    .map(|(k, _)| k.clone())
                    .collect();
                if !stale.is_empty() {
                    for k in &stale {
                        m.remove(k);
                        let _ = std::fs::remove_dir_all(
                            output_dir.join(&commit_id).join(k),
                        );
                    }
                    if let Err(e) = results_to_capnp(&output_dir, &commit_id, None, &m) {
                        eprintln!("TestResultsStore::load: capnp for {}: {:#}",
                                  commit_id, e);
                    }
                }
                if !m.is_empty() {
                    by_commit.insert(commit_id, m);
                }
            }
        }
        TestResultsStore {
            output_dir,
            by_commit: Mutex::new(by_commit),
        }
    }

    /// Look up one subtest's recorded status. `key` is the subtest's
    /// result_key (see `subtest_result_key`).
    pub fn lookup(&self, commit: &str, key: &str) -> Option<TestStatus> {
        let g = self.by_commit.lock().unwrap();
        g.get(commit).and_then(|m| m.get(key)).map(|r| r.status)
    }

    /// Cloned snapshot of one commit's full map. Use this when an op
    /// needs to iterate without holding the store lock.
    pub fn commit_results(&self, commit: &str) -> Option<TestResultsMap> {
        let g = self.by_commit.lock().unwrap();
        g.get(commit).cloned()
    }

    /// Merge `updates` into the commit's map, then rewrite the capnp.
    /// Both happen under the global lock — concurrent callers serialise.
    /// Failure to write the capnp is logged but not propagated; the
    /// in-memory state is authoritative, the capnp is a render of it.
    pub fn update(&self, commit: &str, updates: TestResultsMap) {
        if updates.is_empty() {
            return;
        }
        let mut g = self.by_commit.lock().unwrap();
        let entry = g.entry(commit.to_string()).or_default();
        for (k, v) in updates {
            entry.insert(k, v);
        }
        if let Err(e) = results_to_capnp(&self.output_dir, commit, None, entry) {
            eprintln!("TestResultsStore: capnp for {}: {:#}", commit, e);
        }
    }

    /// Convenience: update one subtest. Same semantics as `update`.
    pub fn update_one(&self, commit: &str, key: String, result: TestResult) {
        let mut m = BTreeMap::new();
        m.insert(key, result);
        self.update(commit, m);
    }

    /// Drop entries for these subtests, then rewrite the capnp. Used by
    /// the daemon when cleaning up stale IN PROGRESS markers — same lock
    /// discipline as `update`.
    pub fn delete(&self, commit: &str, keys: &[String]) {
        if keys.is_empty() {
            return;
        }
        let mut g = self.by_commit.lock().unwrap();
        let entry = match g.get_mut(commit) {
            Some(e) => e,
            None => return,
        };
        let mut changed = false;
        for k in keys {
            if entry.remove(k).is_some() {
                changed = true;
            }
        }
        if !changed {
            return;
        }
        if let Err(e) = results_to_capnp(&self.output_dir, commit, None, entry) {
            eprintln!("TestResultsStore: capnp for {}: {:#}", commit, e);
        }
    }
}

/// Read one subtest's result dir (the `status` + `duration` files).
/// Returns None if there's no `status` or it can't be read — caller
/// treats that as "no result yet."
pub fn read_test_result(testdir: &Path) -> Option<TestResult> {
    let mut f = File::open(testdir.join("status")).ok()?;
    let mut status = String::new();
    f.read_to_string(&mut status).ok()?;
    Some(TestResult {
        status: TestStatus::from_str(&status),
        starttime: f.metadata().ok()?.modified().ok()?.into(),
        duration: read_to_string(testdir.join("duration"))
            .unwrap_or("0".to_string())
            .parse()
            .unwrap_or(0),
    })
}

fn commitdir_get_results_fs(output_dir: &Path, commit_id: &str) -> TestResultsMap {
    let mut results = BTreeMap::new();

    if let Ok(results_dir) = output_dir.join(commit_id).read_dir() {
        for d in results_dir.filter_map(|i| i.ok()) {
            if let Some(r) = read_test_result(&d.path()) {
                results.insert(d.file_name().into_string().unwrap(), r);
            }
        }
    }

    results
}

use capnp::serialize;
use testresult_capnp::test_results;

fn results_to_capnp(
    output_dir: &Path,
    commit_id: &str,
    commit_message: Option<&str>,
    results_in: &TestResultsMap,
) -> anyhow::Result<()> {
    let mut message = capnp::message::Builder::new_default();
    let mut results = message.init_root::<test_results::Builder>();

    if let Some(msg) = commit_message {
        results.reborrow().set_message(msg);
    }
    results.reborrow().set_commit_id(commit_id);

    let mut result_list = results.init_entries(results_in.len().try_into().unwrap());

    for (idx, (name, result_in)) in results_in.iter().enumerate() {
        let mut result = result_list.reborrow().get(idx.try_into().unwrap());

        result.set_name(name);
        result.set_duration(result_in.duration.try_into().unwrap());
        result.set_status(result_in.status);
    }

    // Unique temp name per call: many jobs for one commit can finish at
    // once (the daemon's window concentrates on a single commit), and a
    // shared "<commit>.capnp.new" races — the loser's rename() ENOENTs.
    static TMP_SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let fname = output_dir.join(format!("{commit_id}.capnp"));
    let fname_new = output_dir.join(format!(
        "{commit_id}.capnp.{}.{}.new",
        std::process::id(),
        TMP_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed),
    ));

    let mut out = File::create(&fname_new)
        .map(std::io::BufWriter::new)
        .with_context(|| format!("creating {}", fname_new.display()))?;
    serialize::write_message(&mut out, &message)
        .with_context(|| format!("writing {}", fname_new.display()))?;
    out.into_inner()
        .with_context(|| format!("flushing {}", fname_new.display()))?;
    std::fs::rename(&fname_new, &fname)
        .with_context(|| format!("renaming {} -> {}", fname_new.display(), fname.display()))?;

    Ok(())
}

pub fn commit_update_results_from_fs(ktestrc: &Ktestrc, commit_id: &str) {
    commit_update_results(&ktestrc.output_dir, commit_id);
}

pub fn commit_update_results(output_dir: &Path, commit_id: &str) {
    let results = commitdir_get_results_fs(output_dir, commit_id);
    results_to_capnp(output_dir, commit_id, None, &results)
        .map_err(|e| eprintln!("error generating capnp for {}: {:#}", commit_id, e))
        .ok();
}

pub fn commit_update_results_with_message(
    output_dir: &Path,
    commit_id: &str,
    message: &str,
) {
    let results = commitdir_get_results_fs(output_dir, commit_id);
    results_to_capnp(output_dir, commit_id, Some(message), &results)
        .map_err(|e| eprintln!("error generating capnp for {}: {:#}", commit_id, e))
        .ok();
}

/// Delete result entries left "in progress". Intended for daemon
/// startup, where every such marker is stale by definition: the daemon
/// is running nothing, so an Inprogress status on disk is a job a
/// previous daemon was running when it died. Deleting the entry makes
/// the subtest look never-run, so desired_jobs() emits it again — which
/// it will *not* do for a live Inprogress (see job_wanted()).
pub fn cleanup_inprogress_results(output_dir: &Path) {
    let entries = match output_dir.read_dir() {
        Ok(d) => d,
        Err(e) => {
            eprintln!("cleanup_inprogress_results: reading {}: {}",
                      output_dir.display(), e);
            return;
        }
    };

    for commit in entries.filter_map(|i| i.ok()) {
        // Commit result dirs are named by a full 40-char git sha — this
        // skips <commit>.capnp files and the daemon's other state.
        let commit_id = commit.file_name().into_string().unwrap_or_default();
        if commit_id.len() != 40
            || !commit_id.bytes().all(|b| b.is_ascii_hexdigit())
            || !commit.path().is_dir()
        {
            continue;
        }

        // Each subdir is one subtest result; <subdir>/status holds it.
        let subtests = match commit.path().read_dir() {
            Ok(s) => s,
            Err(_) => continue,
        };
        let mut deleted = 0;
        for s in subtests.filter_map(|i| i.ok()) {
            let status = read_to_string(s.path().join("status"))
                .map(|t| TestStatus::from_str(&t));
            if matches!(status, Ok(TestStatus::Inprogress)) {
                match std::fs::remove_dir_all(s.path()) {
                    Ok(()) => deleted += 1,
                    Err(e) => eprintln!("cleanup_inprogress_results: removing {}: {}",
                                        s.path().display(), e),
                }
            }
        }

        if deleted != 0 {
            eprintln!("cleanup_inprogress_results: {commit_id}: deleted \
                       {deleted} stale in-progress result(s)");
            commit_update_results(output_dir, &commit_id);
        }
    }
}

/// Rewrite an existing capnp file to add/update the commit message,
/// preserving the test results from the capnp (not re-reading from filesystem).
/// Used by migrate-capnp where commit dirs may have been GC'd.
pub fn commit_capnp_set_message(
    output_dir: &Path,
    commit_id: &str,
    message: &str,
) -> anyhow::Result<()> {
    let f = std::fs::read(output_dir.join(commit_id.to_owned() + ".capnp"))?;
    let existing = parse_test_results(&f)?;
    results_to_capnp(output_dir, commit_id, Some(message), &existing.tests)
}

pub struct CommitResultsCapnp {
    pub message: String,
    pub commit_id: String,
    pub tests: TestResultsMap,
}

fn parse_test_results(f: &[u8]) -> anyhow::Result<CommitResultsCapnp> {
    let message_reader =
        serialize::read_message_from_flat_slice(&mut &f[..], capnp::message::ReaderOptions::new())?;
    let root = message_reader.get_root::<test_results::Reader>()?;

    let message = root.get_message()
        .ok().and_then(|s| s.to_string().ok())
        .unwrap_or_default();
    let commit_id = root.get_commit_id()
        .ok().and_then(|s| s.to_string().ok())
        .unwrap_or_default();
    let entries = root.get_entries()?;

    let mut results = BTreeMap::new();
    for e in entries {
        let r = TestResult {
            status: e.get_status()?,
            starttime: Utc.timestamp_opt(e.get_starttime(), 0).unwrap(),
            duration: e.get_duration(),
        };

        results.insert(e.get_name()?.to_string()?, r);
    }

    Ok(CommitResultsCapnp {
        message,
        commit_id,
        tests: results,
    })
}

/// Conditional HTTP fetch of one capnp file; updates local cache.
/// Returns Ok(true) if data was fetched/cached, Ok(false) if 404.
fn fetch_capnp_cached(
    client: &reqwest::blocking::Client,
    base_url: &str,
    cache_dir: &Path,
    commit_id: &str,
) -> anyhow::Result<bool> {
    let cache_path = cache_dir.join(format!("{}.capnp", commit_id));
    let url = format!("{}/{}.capnp", base_url.trim_end_matches('/'), commit_id);

    let mut req = client.get(&url);

    // Conditional request if we have a cached copy
    if let Ok(meta) = std::fs::metadata(&cache_path) {
        if let Ok(mtime) = meta.modified() {
            let dt: DateTime<Utc> = mtime.into();
            req = req.header("If-Modified-Since",
                dt.format("%a, %d %b %Y %H:%M:%S GMT").to_string());
        }
    }

    let resp = req.send()?;
    match resp.status().as_u16() {
        304 => Ok(true),
        200 => {
            let bytes = resp.bytes()?;
            let _ = std::fs::write(&cache_path, &bytes);
            Ok(true)
        }
        404 => Ok(false),
        s   => anyhow::bail!("HTTP {}: {}", s, url),
    }
}

/// Prefetch capnp files for multiple commits in parallel.
/// Uses HTTP/2 multiplexing over a shared client with 8 worker threads.
/// Commits already cached are skipped entirely (cache invalidation
/// happens via the freshness window on recent commits).
fn prefetch_capnp(base_url: &str, cache_dir: &Path, commit_ids: &[String]) {
    let _ = create_dir_all(cache_dir);

    // Split: first N_FRESH commits get conditional requests (might still be updating),
    // the rest only fetch if not cached at all.
    const N_FRESH: usize = 5;

    let to_fetch: Vec<(&str, bool)> = commit_ids.iter().enumerate()
        .filter_map(|(i, id)| {
            let cache_path = cache_dir.join(format!("{}.capnp", id));
            let cached = cache_path.exists();

            if i < N_FRESH {
                // Recent: always check (conditional request if cached)
                Some((id.as_str(), cached))
            } else if cached {
                None  // Old + cached: skip entirely
            } else {
                Some((id.as_str(), false))  // Old + not cached: fetch
            }
        })
        .collect();

    if to_fetch.is_empty() { return; }

    let client = reqwest::blocking::Client::new();
    let n_threads = 8.min(to_fetch.len()).max(1);
    let chunk_size = to_fetch.len().div_ceil(n_threads).max(1);

    std::thread::scope(|s| {
        for chunk in to_fetch.chunks(chunk_size) {
            let client = client.clone();
            s.spawn(move || {
                for &(id, _) in chunk {
                    if let Err(e) = fetch_capnp_cached(&client, base_url, cache_dir, id) {
                        eprintln!("warning: fetch {}: {}", &id[..12.min(id.len())], e);
                    }
                }
            });
        }
    });
}

fn commit_read_capnp(ktestrc: &Ktestrc, commit_id: &str) -> anyhow::Result<Vec<u8>> {
    Ok(std::fs::read(ktestrc.output_dir.join(format!("{}.capnp", commit_id)))?)
}

pub fn commitdir_get_results(ktestrc: &Ktestrc, commit_id: &str) -> anyhow::Result<TestResultsMap> {
    Ok(parse_test_results(&commit_read_capnp(ktestrc, commit_id)?)?.tests)
}

pub fn commitdir_get_results_full(ktestrc: &Ktestrc, commit_id: &str) -> anyhow::Result<CommitResultsCapnp> {
    // For single-commit access, ensure cache is fresh
    if let Some(ref base_url) = ktestrc.ci_url {
        let _ = create_dir_all(&ktestrc.output_dir);
        let client = reqwest::blocking::Client::new();
        fetch_capnp_cached(&client, base_url, &ktestrc.output_dir, commit_id)?;
    }
    parse_test_results(&commit_read_capnp(ktestrc, commit_id)?)
}

use chrono::{DateTime, TimeZone, Utc};

use file_lock::{FileLock, FileOptions};

pub fn update_lcov(rc: &Ktestrc, commit_id: &str) -> Option<()> {
    let commit_dir = rc.output_dir.join(commit_id);

    if !std::fs::remove_file(commit_dir.join("lcov-stale")).is_ok() {
        return Some(());
    }

    let lockfile = "/home/testdashboard/linux-1-lock";
    let filelock =
        FileLock::lock(lockfile, true, FileOptions::new().create(true).write(true)).ok()?;

    let mut args = Vec::new();

    let new_lcov: Vec<_> = std::fs::read_dir(&commit_dir)
        .ok()?
        .filter_map(|d| d.ok())
        .filter_map(|d| d.file_name().into_string().ok())
        .filter(|d| d.starts_with("lcov.partial."))
        .collect();

    for d in &new_lcov {
        args.push("--add-tracefile".to_string());
        args.push(d.clone());
    }

    if commit_dir.join("lcov.info").exists() {
        args.push("--add-tracefile".to_string());
        args.push("lcov.info".to_string());
    }

    let status = std::process::Command::new("lcov")
        .current_dir(&commit_dir)
        .arg("--quiet")
        .arg("--output-file")
        .arg("lcov.info.new")
        .args(args)
        .status()
        .expect(&format!("failed to execute lcov"));
    if !status.success() {
        eprintln!("lcov error: {}", status);
        return Some(());
    }

    std::fs::rename(
        commit_dir.join("lcov.info.new"),
        commit_dir.join("lcov.info"),
    )
    .ok()?;

    for d in &new_lcov {
        std::fs::remove_file(commit_dir.join(d)).ok();
    }

    let status = std::process::Command::new("git")
        .current_dir("/home/testdashboard/linux-1")
        .arg("checkout")
        .arg("-f")
        .arg(commit_id)
        .status()
        .expect(&format!("failed to execute genhtml"));
    if !status.success() {
        eprintln!("git checkout error: {}", status);
        return Some(());
    }

    let status = std::process::Command::new("genhtml")
        .current_dir("/home/testdashboard/linux-1")
        .arg("--output-directory")
        .arg(commit_dir.join("lcov"))
        .arg(commit_dir.join("lcov.info"))
        .status()
        .expect(&format!("failed to execute genhtml"));
    if !status.success() {
        eprintln!("genhtml error: {}", status);
        return Some(());
    }

    drop(filelock);
    Some(())
}

pub fn subtest_full_name(test: &str, subtest: &str) -> String {
    let test = test.to_owned();
    let test = test.replace(".ktest", "");
    let test = test + "." + subtest;
    let test = test.replace("/", ".");
    test
}

/// Sanitize a kernel-store id (e.g. "debian/forky") for use as a path
/// component. Mirrors what test names get: `/` → `_` (using `_` rather
/// than `.` so it stays visually distinct from `<test>.<subtest>`).
pub fn sanitize_kernel(kernel: &str) -> String {
    kernel.replace('/', "_")
}

/// The dotted test path with an optional `@<sanitized-kernel>`
/// qualifier. A building block for `result_basename`; the kernel goes
/// before the subtest so supervisor's `<basename>.<subtest>` layout
/// names the per-subtest dir consistently.
pub fn test_name_with_kernel(test: &str, kernel: &str) -> String {
    let test = test.to_owned();
    let test = test.replace(".ktest", "");
    let test = test.replace("/", ".");
    if kernel.is_empty() {
        test
    } else {
        format!("{}@{}", test, sanitize_kernel(kernel))
    }
}

/// The result basename: the test name qualified by kernel *and* env, so
/// runs differing only in kernel or env get distinct result dirs.
/// Passed to supervisor (`-b`) and used as the `subtest_result_key`
/// prefix. `env` is the encoded form (`K1=V1,K2=V2`), appended
/// `@`-qualified. Empty kernel and empty env each reproduce the legacy
/// layout bit-identically, so existing on-disk results are unaffected.
pub fn result_basename(test: &str, kernel: &str, env: &str) -> String {
    let base = test_name_with_kernel(test, kernel);
    if env.is_empty() {
        base
    } else {
        format!("{}@{}", base, env)
    }
}

/// The result-key for per-subtest result dirs + lockfiles:
/// `<test>[@<kernel>][@<env>].<subtest>`. Equal to subtest_full_name()
/// when kernel and env are both empty (preserves existing on-disk
/// results).
pub fn subtest_result_key(test: &str, subtest: &str, kernel: &str, env: &str) -> String {
    // `/` in the subtest is flattened to `.`, matching the on-disk
    // result-dir name. commit_update_results() keys the capnp by dir
    // name, so this key and that name must agree exactly — otherwise
    // desired_jobs() never finds the result and re-runs the job forever.
    format!("{}.{}", result_basename(test, kernel, env), subtest.replace('/', "."))
}

/// Wire format for the env column in `jobs.<user>` and the TEST_JOB
/// line: `K1=V1,K2=V2` (empty BTreeMap → empty string; the writer
/// renders empty as the `-` sentinel). Keys/values must not contain
/// space, `=`, `,`, or `/` — the encoded string is embedded in
/// result-dir names (`result_basename`), so it must stay a safe single
/// path component.
pub fn encode_env(env: &std::collections::BTreeMap<String, String>) -> anyhow::Result<String> {
    use anyhow::anyhow;
    let bad =
        |s: &str| s.contains(' ') || s.contains('=') || s.contains(',') || s.contains('/');
    let mut parts = Vec::with_capacity(env.len());
    for (k, v) in env {
        if k.is_empty() || bad(k) {
            return Err(anyhow!("env key {:?} contains space, =, ,, or /", k));
        }
        if bad(v) {
            return Err(anyhow!("env value for {:?} contains space, =, ,, or /", k));
        }
        parts.push(format!("{}={}", k, v));
    }
    Ok(parts.join(","))
}

#[cfg(test)]
mod encode_env_tests {
    use super::encode_env;
    use std::collections::BTreeMap;

    fn m(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
        pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }

    #[test]
    fn empty_is_empty_string() {
        assert_eq!(encode_env(&BTreeMap::new()).unwrap(), "");
    }

    #[test]
    fn sorted_join() {
        // BTreeMap iterates sorted, so output is deterministic.
        let e = m(&[("FOO", "1"), ("BAR", "x")]);
        assert_eq!(encode_env(&e).unwrap(), "BAR=x,FOO=1");
    }

    #[test]
    fn rejects_special_chars() {
        assert!(encode_env(&m(&[("A B", "1")])).is_err());
        assert!(encode_env(&m(&[("A=B", "1")])).is_err());
        assert!(encode_env(&m(&[("A,B", "1")])).is_err());
        assert!(encode_env(&m(&[("A", "x y")])).is_err());
        assert!(encode_env(&m(&[("A", "x=y")])).is_err());
        assert!(encode_env(&m(&[("A", "x,y")])).is_err());
        assert!(encode_env(&m(&[("A/B", "1")])).is_err());
        assert!(encode_env(&m(&[("A", "x/y")])).is_err());
    }
}

#[cfg(test)]
mod kernel_key_tests {
    use super::*;

    #[test]
    fn empty_kernel_preserves_legacy_format() {
        // Bit-identical with subtest_full_name() — old on-disk results
        // keep working unchanged.
        assert_eq!(
            subtest_result_key("fs/bcachefs/single_device.ktest", "first_thing", "", ""),
            "fs.bcachefs.single_device.first_thing"
        );
        assert_eq!(
            subtest_result_key("boot.ktest", "boot", "", ""),
            "boot.boot"
        );
        // `/` in the subtest flattens to `.`, same as subtest_full_name().
        assert_eq!(
            subtest_result_key("fs/bcachefs/fstests.ktest", "generic/001", "", ""),
            "fs.bcachefs.fstests.generic.001"
        );
    }

    #[test]
    fn kernel_inserts_between_test_and_subtest() {
        // `/` in kernel sanitized to `_` so the path component is safe;
        // `@` separates from the test prefix; supervisor's
        // `<basename>.<subtest>` layout still slots in cleanly.
        assert_eq!(
            subtest_result_key("fs/bcachefs/single_device.ktest", "first_thing", "debian/forky", ""),
            "fs.bcachefs.single_device@debian_forky.first_thing"
        );
        assert_eq!(
            subtest_result_key("boot.ktest", "boot", "upstream/stable-kasan", ""),
            "boot@upstream_stable-kasan.boot"
        );
    }

    #[test]
    fn env_appends_after_kernel() {
        // env-variant runs get a distinct key so they don't collide
        // with the base run in the results dir.
        assert_eq!(
            subtest_result_key("fs/bcachefs/ec.ktest", "ec", "", "ktest_x=1"),
            "fs.bcachefs.ec@ktest_x=1.ec"
        );
        assert_eq!(
            subtest_result_key(
                "fs/bcachefs/ec.ktest", "ec", "upstream/stable-default", "ktest_x=1"
            ),
            "fs.bcachefs.ec@upstream_stable-default@ktest_x=1.ec"
        );
        // empty env stays bit-identical to the pre-env key.
        assert_eq!(
            subtest_result_key("boot.ktest", "boot", "", ""),
            "boot.boot"
        );
    }
}

#[derive(Debug)]
pub struct TestStats {
    pub nr: u64,
    pub passed: u64,
    pub failed: u64,
    pub duration: u64,
}

use durations_capnp::durations;
pub fn test_stats(durations: Option<&[u8]>, test: &str, subtest: &str,
                  kernel: &str, env: &str) -> Option<TestStats> {
    if let Some(d) = durations {
        let mut d = d;

        let options = capnp::message::ReaderOptions {
            nesting_limit: 64,
            traversal_limit_in_words: Some(1024 * 1024 * 64), //  64 MiB limit
        };

        let d_reader = serialize::read_message_from_flat_slice(&mut d, options).ok();
        let d = d_reader
            .as_ref()
            .map(|x| x.get_root::<durations::Reader>().ok())
            .flatten();
        if d.is_none() {
            return None;
        }

        let d = d.unwrap().get_entries();
        if let Err(e) = d.as_ref() {
            eprintln!("error getting test duration entries: {}", e);
            return None;
        }
        let d = d.unwrap();

        // Durations are stored under the on-disk result-dir key, which
        // carries @kernel[@env] — match that, not subtest_full_name(),
        // or every lookup misses once kernels/env are non-empty.
        let full_test = subtest_result_key(test, subtest, kernel, env);
        let full_test = full_test.as_str();

        let mut l = 0;
        let mut r = d.len();

        while l < r {
            let m = l + (r - l) / 2;

            let d_m = d.get(m);
            let d_m_test = d_m.get_test();

            // why does this happen? */
            if d_m_test.is_err() {
                eprintln!(
                    "error binary searching for test stats: error {:?} at idx {}/{}",
                    d_m_test,
                    m,
                    d.len()
                );
                return None;
            }

            let d_m_test = d_m_test.unwrap().to_str().unwrap();

            use std::cmp::Ordering::*;
            match full_test.cmp(d_m_test) {
                Less => r = m,
                Greater => l = m + 1,
                Equal => {
                    return Some(TestStats {
                        nr: d_m.get_nr(),
                        passed: d_m.get_passed(),
                        failed: d_m.get_failed(),
                        duration: d_m.get_duration(),
                    })
                }
            }
        }
    }

    None
}

// Shared query functions (used by both CGI and CLI)

use regex::Regex;

pub fn filter_results(r: TestResultsMap, tests_matching: &Regex) -> TestResultsMap {
    r.iter()
        .filter(|i| tests_matching.is_match(&i.0))
        .map(|(k, v)| (k.clone(), *v))
        .collect()
}

pub struct CommitResults {
    pub id: String,
    pub message: String,
    pub tests: TestResultsMap,
}

pub fn branch_get_results(
    repo: &git2::Repository,
    ktest: &Ktestrc,
    user: Option<&str>,
    branch: Option<&str>,
    commit: Option<&str>,
    tests_matching: &Regex,
) -> Result<Vec<CommitResults>, String> {
    let branch_or_commit = if let Some(commit) = commit {
        commit.to_string()
    } else {
        format!("{}/{}", user.unwrap(), branch.unwrap())
    };

    let mut walk = repo.revwalk().unwrap();

    let reference = git_get_commit(repo, branch_or_commit.clone());
    if reference.is_err() {
        return Err("commit not found".to_string());
    }
    let reference = reference.unwrap();

    if let Err(e) = walk.push(reference.id()) {
        return Err(format!("Error walking {}: {}", branch_or_commit, e));
    }

    // Phase 1: collect commit IDs from git (cheap, no I/O beyond git).
    // Match gc-results' liveness depth so the viewer can reach everything
    // that's still on disk.
    let depth: usize = ktest.keep_results_commits.unwrap_or(500) as usize;
    let commits: Vec<(String, String)> = walk
        .filter_map(|i| i.ok())
        .filter_map(|i| repo.find_commit(i).ok())
        .take(depth)
        .map(|c| (c.id().to_string(), c.message().unwrap_or("").to_string()))
        .collect();

    // Phase 2: prefetch all capnp files in parallel (HTTP/2 multiplexed)
    if let Some(ref base_url) = ktest.ci_url {
        let ids: Vec<String> = commits.iter().map(|(id, _)| id.clone()).collect();
        prefetch_capnp(base_url, &ktest.output_dir, &ids);
    }

    // Phase 3: build results from cache (now all filesystem reads)
    let mut nr_empty = 0;
    let mut nr_commits = 0;
    let mut ret: Vec<CommitResults> = Vec::new();

    for (id, message) in commits {
        let tests = commitdir_get_results(ktest, &id).unwrap_or(BTreeMap::new());
        let tests = filter_results(tests, tests_matching);

        let r = CommitResults { id, message, tests };

        if !r.tests.is_empty() {
            nr_empty = 0;
        } else {
            nr_empty += 1;
            if nr_empty > 100 {
                break;
            }
        }

        ret.push(r);

        nr_commits += 1;
        if nr_commits > depth {
            break;
        }
    }

    while !ret.is_empty() && ret[ret.len() - 1].tests.is_empty() {
        ret.pop();
    }

    Ok(ret)
}

pub fn format_duration(secs: u64) -> String {
    if secs < 60 {
        format!("{}s", secs)
    } else if secs < 3600 {
        format!("{}m", secs / 60)
    } else if secs < 86400 {
        format!("{:.1}h", secs as f64 / 3600.0)
    } else {
        format!("{:.1}d", secs as f64 / 86400.0)
    }
}

pub fn last_good_line(results: &[CommitResults], test: &str) -> String {
    for (idx, result) in results.iter().map(|i| i.tests.get(test)).enumerate() {
        if let Some(result) = result {
            if result.status == TestStatus::Passed {
                return format!("{}", idx);
            }

            if result.status != TestStatus::Failed {
                return format!(">= {}", idx);
            }
        } else {
            return format!(">= {}", idx);
        }
    }

    format!(">= {}", results.len())
}

// Branch log generation and parsing

use branchlog_capnp::branch_log;

/// One commit's rolled-up results in a branch listing. Also the wire
/// type for the dashboard's `format=json` branch view (the contract
/// ci-status's server mode consumes) — serde names match ci-status's
/// pre-existing --json output.
#[derive(Debug, serde_derive::Serialize, Deserialize)]
pub struct BranchEntry {
    #[serde(rename = "commit")]
    pub commit_id: String,
    pub message: String,
    pub passed: u32,
    pub failed: u32,
    pub notrun: u32,
    pub failed_to_run: u32,
    pub inprogress: u32,
    pub unknown: u32,
    pub duration: u64,
}

/// Roll commit results up into branch-log entries; commits with no test
/// results are dropped. Shared by the cgi's JSON view and ci-status.
pub fn branch_entries(results: Vec<CommitResults>) -> Vec<BranchEntry> {
    results
        .into_iter()
        .filter(|r| !r.tests.is_empty())
        .map(|r| BranchEntry {
            duration: r.tests.values().map(|t| t.duration).sum(),
            passed: count_status(&r.tests, TestStatus::Passed),
            failed: count_status(&r.tests, TestStatus::Failed),
            notrun: count_status(&r.tests, TestStatus::Notrun),
            failed_to_run: count_status(&r.tests, TestStatus::FailedToRun),
            inprogress: count_status(&r.tests, TestStatus::Inprogress),
            unknown: count_status(&r.tests, TestStatus::Unknown),
            commit_id: r.id,
            message: r.message,
        })
        .collect()
}

/// The lines of @results' tests' logs - as the CI stored them in output_dir -
/// that match @pattern, commit by commit in @results' order: failed tests'
/// logs only, unless @all. Shared by the cgi's grep view and ci-status.
pub fn grep_logs(ktest: &Ktestrc, results: &[CommitResults], pattern: &Regex, all: bool)
    -> Vec<api::LogMatch>
{
    let logs: Vec<(&str, &str)> = results.iter()
        .flat_map(|r| r.tests.iter()
            .filter(|(_, t)| t.status == TestStatus::Failed || (all && t.status == TestStatus::Passed))
            .map(|(name, _)| (r.id.as_str(), name.as_str())))
        .collect();

    let grep_one = |(commit, test): &(&str, &str)| -> Vec<api::LogMatch> {
        let path = ktest.output_dir.join(commit).join(test).join("log.br");
        let Ok(f) = File::open(&path) else { return Vec::new() };
        let mut log = Vec::new();
        if brotli::Decompressor::new(f, 4096).read_to_end(&mut log).is_err() {
            return Vec::new();
        }
        String::from_utf8_lossy(&log).lines()
            .filter(|l| pattern.is_match(l))
            .map(|l| api::LogMatch { commit: commit.to_string(), test: test.to_string(), line: l.to_string() })
            .collect()
    };

    // decompressing is the cost: a few threads, results kept in order
    let next = std::sync::atomic::AtomicUsize::new(0);
    let found: Vec<Mutex<Vec<api::LogMatch>>> = logs.iter().map(|_| Mutex::new(Vec::new())).collect();
    std::thread::scope(|s| {
        for _ in 0..8 {
            s.spawn(|| loop {
                let i = next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                let Some(l) = logs.get(i) else { break };
                *found[i].lock().unwrap() = grep_one(l);
            });
        }
    });
    found.into_iter().flat_map(|m| m.into_inner().unwrap()).collect()
}

pub fn count_status(tests: &TestResultsMap, status: TestStatus) -> u32 {
    tests.iter().filter(|x| x.1.status == status).count() as u32
}

pub fn generate_branch_log(
    repo: &git2::Repository,
    ktest: &Ktestrc,
    user: &str,
    branch: &str,
) -> anyhow::Result<Vec<BranchEntry>> {
    let all = Regex::new("").unwrap();
    let results = branch_get_results(repo, ktest, Some(user), Some(branch), None, &all)
        .map_err(|e| anyhow::anyhow!(e))?;

    Ok(results
        .into_iter()
        .filter(|r| !r.tests.is_empty())
        .map(|r| {
            let duration: u64 = r.tests.iter().map(|x| x.1.duration).sum();
            BranchEntry {
                commit_id: r.id,
                message: r.message,
                passed: count_status(&r.tests, TestStatus::Passed),
                failed: count_status(&r.tests, TestStatus::Failed),
                notrun: count_status(&r.tests, TestStatus::Notrun),
                failed_to_run: count_status(&r.tests, TestStatus::FailedToRun),
                inprogress: count_status(&r.tests, TestStatus::Inprogress),
                unknown: count_status(&r.tests, TestStatus::Unknown),
                duration,
            }
        })
        .collect())
}

pub fn write_branch_log(
    output_dir: &Path,
    user: &str,
    branch: &str,
    entries: &[BranchEntry],
) -> anyhow::Result<()> {
    let mut message = capnp::message::Builder::new_default();
    let log = message.init_root::<branch_log::Builder>();
    let mut list = log.init_entries(entries.len().try_into().unwrap());

    for (idx, entry) in entries.iter().enumerate() {
        let mut dst = list.reborrow().get(idx.try_into().unwrap());
        dst.set_commit_id(&entry.commit_id);
        dst.set_message(&entry.message);
        dst.set_passed(entry.passed);
        dst.set_failed(entry.failed);
        dst.set_notrun(entry.notrun);
        dst.set_failed_to_run(entry.failed_to_run);
        dst.set_inprogress(entry.inprogress);
        dst.set_unknown(entry.unknown);
        dst.set_duration(entry.duration);
    }

    let fname = output_dir.join(format!("branch.{}.{}.capnp", user, branch));
    let fname_new = output_dir.join(format!("branch.{}.{}.capnp.new", user, branch));

    let mut out = File::create(&fname_new).map(std::io::BufWriter::new)?;
    serialize::write_message(&mut out, &message)?;
    out.into_inner()?;
    std::fs::rename(fname_new, fname)?;

    Ok(())
}

pub fn branchlog_parse(f: &[u8]) -> anyhow::Result<Vec<BranchEntry>> {
    let message_reader =
        serialize::read_message_from_flat_slice(&mut &f[..], capnp::message::ReaderOptions::new())?;
    let entries = message_reader
        .get_root::<branch_log::Reader>()?
        .get_entries()?;

    let result = entries
        .iter()
        .map(|e| BranchEntry {
            commit_id: e.get_commit_id().unwrap().to_string().unwrap(),
            message: e.get_message().unwrap().to_string().unwrap(),
            passed: e.get_passed(),
            failed: e.get_failed(),
            notrun: e.get_notrun(),
            failed_to_run: e.get_failed_to_run(),
            inprogress: e.get_inprogress(),
            unknown: e.get_unknown(),
            duration: e.get_duration(),
        })
        .collect();

    Ok(result)
}

pub fn branchlog_get(ktest: &Ktestrc, user: &str, branch: &str) -> anyhow::Result<Vec<BranchEntry>> {
    let f = std::fs::read(ktest.output_dir.join(format!("branch.{}.{}.capnp", user, branch)))?;
    branchlog_parse(&f)
}
