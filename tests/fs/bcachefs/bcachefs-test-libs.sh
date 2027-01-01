#!/bin/bash
#
# Library with some functions for writing bcachefs tests using the
# ktest framework.
#

. $(dirname $(readlink -e "${BASH_SOURCE[0]}"))/../../test-libs.sh

# The VM builds the module itself on a DKMS cache miss, and rustc compiling
# bcachefs's Rust - one crate, one codegen unit - was OOM-killed at 3.8G in a
# 4G VM:
config-mem 8G

# nodebug test variant: the harness passes ktest_bcachefs_no_debug (it
# rides testrunner's ktest_* passthrough). Translate it once to the
# internal NO_BCACHEFS_DEBUG that the checks below — and bcachefs_antagonist
# — key on, so those don't all need renaming. Must precede the
# NO_BCACHEFS_DEBUG block.
if [[ -v ktest_bcachefs_no_debug ]]; then
    export NO_BCACHEFS_DEBUG=1
fi

if [[ ! -v NO_BCACHEFS_DEBUG ]]; then
    require-kernel-config BCACHEFS_DEBUG
    require-kernel-config BCACHEFS_LOCK_TIME_STATS
    require-kernel-config BCACHEFS_NO_LATENCY_ACCT=n
    # Plumb BCACHEFS_DEBUG into the DKMS module build: bcachefs's fs/Makefile
    # picks this up as a make var (inherited from env) and emits
    # -DCONFIG_BCACHEFS_DEBUG=1 for the module compile. The kernel config
    # requirements above only apply to in-tree builds; DKMS modules built
    # against upstream kernels (no bcachefs in-tree) need this separate
    # signal.
    export BCACHEFS_DEBUG=1
else
    require-kernel-config BCACHEFS_NO_LATENCY_ACCT=y
fi

if [[ -v ktest_bcachefs_inject_transaction_restarts ]]; then
    require-kernel-config BCACHEFS_INJECT_TRANSACTION_RESTARTS
    # ktest_bcachefs_inject_transaction_restarts is the harness transport
    # (it rides testrunner's ktest_* passthrough). bcachefs's fs/Makefile
    # reads the unprefixed BCACHEFS_INJECT_TRANSACTION_RESTARTS, so
    # re-export that for the DKMS build. Must precede require-git, which
    # triggers the build hook.
    export BCACHEFS_INJECT_TRANSACTION_RESTARTS=1
fi

# In-kernel unit tests (CONFIG_BCACHEFS_TESTS) — enabled for all bcachefs
# tests. require-kernel-config covers in-tree kernels; bcachefs's fs/Makefile
# reads the unprefixed BCACHEFS_TESTS for the DKMS build, so export that too.
# Must precede require-git, which triggers the build hook.
require-kernel-config BCACHEFS_TESTS
ktest_bcachefs_tests=1
export BCACHEFS_TESTS=1

require-git https://evilpiepirate.org/git/bcachefs-tools.git
# Cache key for the bcachefs DKMS module. The built .ko is fully
# determined by the kernel it compiles against (version + config), the
# bcachefs-tools revision, and the build flags — key on exactly that.
# An empty key (no git rev, a dirty tree, an unreadable kernel config)
# disables caching rather than risking a stale or wrong .ko.
dkms_cache_key() {
    local tools=$1
    local kver config rev

    kver=$(uname -r)
    config="/lib/modules/$kver/build/.config"
    if [[ ! -r $config ]]; then
        echo "dkms cache: disabled — kernel config unreadable ($config)" >&2
        return 0
    fi
    # The bcachefs-tools tree is bind-mounted from the host and owned by
    # a different uid than root in this VM — git rejects it as "dubious
    # ownership" and the checks below fatal out. Ephemeral build VM, so
    # opt out (safe.directory is honored only from global config, not -c).
    git config --system --add safe.directory '*' >&2

    if ! git -C "$tools" diff --quiet HEAD 2>/dev/null; then
        echo "dkms cache: disabled — $tools has uncommitted changes:" >&2
        git -C "$tools" status --short >&2
        return 0
    fi
    rev=$(git -C "$tools" rev-parse HEAD 2>/dev/null)
    if [[ -z $rev ]]; then
        echo "dkms cache: disabled — no git HEAD for $tools" >&2
        return 0
    fi

    # One hash over the scalar inputs (NUL-separated) followed by the
    # kernel config verbatim.
    {
        printf '%s\0' "$kver" "$rev" \
            "${BCACHEFS_DEBUG-}" "${BCACHEFS_TESTS-}" \
            "${BCACHEFS_INJECT_TRANSACTION_RESTARTS-}" \
            "${BCACHEFS_WERROR-}"
        cat "$config"
    } | sha256sum | cut -d' ' -f1
}

# Cache key for the bcachefs-tools build (the bcachefs binary — a slow
# Rust + C compile). Determined by the bcachefs-tools revision and the
# target arch; kernel-independent, unlike dkms_cache_key(). An empty key
# (dirty tree, no git HEAD) disables caching rather than risk a stale
# binary.
tools_cache_key() {
    local tools=$1
    local rev

    git config --system --add safe.directory '*' >&2

    if ! git -C "$tools" diff --quiet HEAD 2>/dev/null; then
        echo "tools cache: disabled — $tools has uncommitted changes" >&2
        return 0
    fi
    rev=$(git -C "$tools" rev-parse HEAD 2>/dev/null)
    if [[ -z $rev ]]; then
        echo "tools cache: disabled — no git HEAD for $tools" >&2
        return 0
    fi

    printf '%s\0' "$rev" "$(uname -m)" | sha256sum | cut -d' ' -f1
}

# A distro kernel's build tree can pin the compiler it was built with -
# Ubuntu's Makefile has `CC = $(CROSS_COMPILE)gcc-13` and `HOSTCC = gcc-13`,
# and its linux-headers package pulls that gcc in. Booted under this Debian
# root, the module is built with Debian's compiler by design (see
# distro-dkms-libs.sh), so stand in for a versioned gcc the image doesn't
# have, and say so.
distro_compiler_shims() {
    local kdir=/lib/modules/$(uname -r)/build cc

    for cc in $(sed -nE 's/^(HOST)?CC[[:space:]]*:?=.*\<(gcc-[0-9]+)\>.*/\2/p' \
		    "$kdir/Makefile" 2>/dev/null | sort -u); do
	command -v "$cc" > /dev/null && continue
	echo "init_build_bcachefs_tools: $kdir/Makefile wants $cc; building with $(gcc --version | head -1)"
	ln -sf "$(command -v gcc)" "/usr/local/bin/$cc"
    done
}

# Build + install bcachefs-tools and the bcachefs DKMS module. The module
# compile is by far the slowest part of test bringup, so it is cached
# host-side (keyed by dkms_cache_key) and shared across slots — the cache
# dir sits beside the per-slot workspaces. Write-once-per-key: concurrent
# misses for the same key both build and the first to rename in wins.
build_bcachefs_tools() {
    local jobs=$(( $(nproc) / 2 ))
    (( jobs < 1 )) && jobs=1
    local tools="$ktest_deps_dir/bcachefs-tools"

    # bcachefs-tools build cache: building the bcachefs binary is a slow
    # Rust + C compile. The build is done once into a DESTDIR and tarred
    # up; the tarball is cached host-side keyed by tools_cache_key, and
    # untarring it into / is the *only* install path — a cache hit and a
    # cache miss install identically. Mirrors the DKMS .ko cache below.
    local tkey=$(tools_cache_key "$tools")
    local tcachedir=$(dirname "$ktest_deps_dir")/tools-cache
    local cached="$tcachedir/$tkey.tar"
    local ttar

    if [[ -n $tkey && -f "$cached" ]]; then
        echo "init_build_bcachefs_tools: tools cache hit ($tkey)"
        ttar="$cached"
    else
        # Build into a DESTDIR and pack the install into a tarball.
        local dest
        dest=$(mktemp -d)
        if ! make -j$jobs -C "$tools" PREFIX=/usr DESTDIR="$dest" install; then
            echo "init_build_bcachefs_tools: tools build failed" >&2
            rm -rf "$dest"
            return 1
        fi
        # Sanity-check the install before tarring: an empty/partial DESTDIR
        # would otherwise be cached as a "successful" build and silently
        # poison every future cache hit on this key. With PREFIX=/usr,
        # bcachefs-tools installs to $dest/sbin/bcachefs (Makefile pins
        # ROOT_SBINDIR=/sbin when PREFIX=/usr).
        if [[ ! -f "$dest/sbin/bcachefs" ]]; then
            echo "init_build_bcachefs_tools: install produced no bcachefs binary at $dest/sbin/bcachefs" >&2
            rm -rf "$dest"
            return 1
        fi
        ttar="$dest.tar"
        tar -cf "$ttar" -C "$dest" .
        rm -rf "$dest"
        # Publish to the cache (atomic rename-in) if caching is enabled;
        # a concurrent miss that loses the race just discards its copy.
        if [[ -n $tkey ]]; then
            local ttmp
            mkdir -p "$tcachedir"
            if ttmp=$(mktemp "$tcachedir/.tmp.XXXXXX" 2>/dev/null) &&
               cp "$ttar" "$ttmp" &&
               mv "$ttmp" "$cached" 2>/dev/null; then
                echo "init_build_bcachefs_tools: tools cache store ($tkey)"
            else
                rm -f "$ttmp"
            fi
        fi
    fi

    # Untarring the tarball into / is the one and only install path.
    # --keep-directory-symlink: the VM root is usrmerged (/sbin is a
    # symlink to usr/sbin), and without it tar replaces that symlink with
    # a real directory — bcachefs then lands in a /sbin that is no longer
    # on $PATH. -p preserves the install modes.
    tar -xpf "$ttar" -C / --no-overwrite-dir --keep-directory-symlink
    if [[ $ttar != "$cached" ]]; then
        rm -f "$ttar"
    fi

    if ! [[ -e /sys/fs/bcachefs ]]; then
	if $ktest_interactive || ${ktest_incremental:-false}; then
		# Dev loop (-I or -B): fast incremental in-place build — no dkms, no cache.
		# The build tree persists under /ktest-out across the fresh-every-
		# run VM, so kbuild only recompiles what actually changed.
		if ! make -j$jobs -C "$tools" dkms-reload-interactive; then
			echo "init_build_bcachefs_tools: interactive module build failed" >&2
			return 1
		fi
		return
	fi

	distro_compiler_shims

	local kver=$(uname -r)
	local ko="/lib/modules/$kver/updates/dkms/bcachefs.ko"
	local key=$(dkms_cache_key "$tools")
	local cachedir=$(dirname "$ktest_deps_dir")/dkms-cache

	mkdir -p "$cachedir"
	local cache="$cachedir/$key"

	if [[ -n $key && -f "$cache/bcachefs.ko" ]]; then
	    echo "init_build_bcachefs_tools: dkms cache hit ($key)"
	    mkdir -p "$(dirname "$ko")"
	    cp "$cache/bcachefs.ko" "$ko"
	    depmod -a "$kver"
	    modprobe bcachefs
	    return
	fi

	# On DKMS build failure, surface the compiler output — otherwise the
	# test log just shows "Bad return status" with no reason.
	if ! make -j$jobs -C "$tools" PREFIX=/usr dkms-reload; then
	    echo "init_build_bcachefs_tools: DKMS build failed; dumping make.log" >&2
	    local log found=0
	    while IFS= read -r log; do
	        found=1
	        echo "===== $log =====" >&2
	        cat -- "$log" >&2
	    done < <(find -L /var/lib/dkms/bcachefs -name make.log -printf '%i\t%p\n' \
	                 2>/dev/null | sort -u -k1,1 | cut -f2-)
	    (( found )) || echo "init_build_bcachefs_tools: no make.log found" >&2
	    return 1
	fi

	# Populate the cache. Build into a temp dir and rename in: a concurrent
	# miss that lost the race just discards its copy (the .ko is already
	# installed locally either way).
	if [[ -n $key && -f $ko ]]; then
	    local tmp
	    mkdir -p "$cachedir"
	    if tmp=$(mktemp -d "$cachedir/.tmp.XXXXXX" 2>/dev/null); then
		if cp "$ko" "$tmp/bcachefs.ko" && mv -T "$tmp" "$cache" 2>/dev/null; then
		    echo "init_build_bcachefs_tools: dkms cache store ($key)"
		else
		    rm -rf "$tmp"
		fi
	    fi
	elif [[ -n $key ]]; then
	    echo "dkms cache: not stored — no module at $ko" >&2
	fi
    fi
}

init_build_bcachefs_tools()
{
    build_bcachefs_tools || return
    bcachefs_mem_baseline
}

require-kernel-config BCACHEFS_FS
require-kernel-config-soft BCACHEFS_ASYNC_OBJECT_LISTS
require-kernel-config UNICODE # casefolding

require-kernel-config TRANSPARENT_HUGEPAGE

if [[ $ktest_arch = x86_64 && ! ${ktest_kernel_config_require[*]} == *KMSAN* ]]; then
    require-kernel-config CRYPTO_CRC32C_INTEL
    require-kernel-config CRYPTO_POLY1305_X86_64
    require-kernel-config CRYPTO_CHACHA20_X86_64
fi

export BCACHEFS_KERNEL_ONLY=1

#Expensive:
#require-kernel-config CLOSURE_DEBUG

bcachefs_mem_in_use()
{
    # kfree_rcu() batches objects into a per-cpu sheaf and only issues the
    # call_rcu() once it's full, so on an idle system they sit there counted
    # as allocated - rcu_barrier() alone can't see them. Shrinking a cache
    # hands its partial sheaves to call_rcu(); then the barrier frees them.
    for f in /sys/kernel/slab/*/shrink; do
	echo 1 > $f
    done 2> /dev/null
    echo 1 > /sys/module/rcutree/parameters/do_rcu_barrier

    # Module lifetime per-cpu buffers, grown under load and kept, not fs
    # allocations: the cycle detector's waitlists (LockGraph's, by their
    # element type), and the module's rcu_pending pools' Seq vectors.

    # We get spurious leaks from readpage_bio_extend; the pagecache likes to
    # hold onto folios way longer than it should

    # What's grown past bcachefs_mem_baseline()'s: module lifetime allocations
    # - the rcu_free workqueue, made by every Workqueue::new()'s call site -
    # aren't leaks, and nothing but the baseline tells them apart
    #
    # allow[]: module lifetime growth at a call site others share, so it's
    # allowed by size, not by name. The global task list, TASKS: the first
    # task of no filesystem's - a ThreadWithFile's daemon - makes its first
    # leaf of slots, and its IDA's first node. A CPU that's run one keeps up to
    # 31 free slots, so there's a leaf of 64 for every two CPUs; past the first,
    # an interior node over them, and the IDA's second level - 65 words.
    local base=/tmp/bcachefs-allocinfo-baseline
    [[ -e $base ]] || base=/dev/null

    bcachefs_allocinfo|
	grep -v "MaybeUninit<&util::place::Placed<locking::six::SixLockWaiter"|
	grep -v "func:\[util::rcu_pending::Seq\]"|
	grep -v "func:readpage_bio_extend"|
	awk -v base="$base" -v cpus="$(nproc)" '
	     function site(l) { sub(/^ *[0-9]+ +[0-9]+ +/, "", l); sub(/ +$/, "", l); return l }
	     BEGIN {
		 allow["rust:0 [bcachefs] func:data_structures::genradix::Leaf<data_structures::fast_list::Item<util::task::Header>>"] = 512 * (1 + int((cpus + 1) / 2))
		 allow["rust:0 [bcachefs] func:data_structures::genradix::Interior<data_structures::fast_list::Item<util::task::Header>>"] = 512
		 allow["rust:0 [bcachefs] func:[usize]"] = 1024
	     }
	     FILENAME == base { was[site($0)] = $1; next }
	     $1 > was[site($0)] + allow[site($0)] { print; found = 1 }
	     END { exit !found }' "$base" -
}

# allocinfo's bcachefs lines: bytes, calls, the call site - the C's, by file
# and line, and the Rust's, by the type allocated: "rust:0 [bcachefs] func:..."
bcachefs_allocinfo()
{
    grep -F '[bcachefs]' /proc/allocinfo 2>/dev/null || true
}

# What bcachefs has allocated once its module is loaded, before any test runs
bcachefs_mem_baseline()
{
    bcachefs_allocinfo > /tmp/bcachefs-allocinfo-baseline
}

check_bcachefs_leaks()
{
    local iter=0
    while bcachefs_mem_in_use; do
	echo "mem in use: "

	if ((iter > 20)); then
	    bcachefs_mem_in_use
	    return 1
	fi
	((iter += 1))
	sleep 1
    done
}

# Every stripe on a filesystem with a background_target must carry a label
# that RESOLVES - the property being checked is "is this stripe constrained to
# a set of devices", not "is the label field non-zero".
#
# Both ways of failing that end at the same place, target_rw_devs():
#
#	struct bch_devs_mask devs = c->allocator.rw_devs[data_type];
#	const struct bch_devs_mask *t = bch2_target_to_mask(c, target);
#	if (t)
#		bitmap_and(devs.d, devs.d, t->d, BCH_SB_MEMBERS_MAX);
#	return devs;
#
# A NULL mask isn't an error there, it's "no filter" - so the stripe gets
# every rw device in the filesystem, and can be allocated onto and later
# widened onto anything. The two ways to get NULL print differently:
#
#   label=(none)		disk_label 0. bch2_disk_label_ec_devs() maps it
#				to target 0 and bch2_target_to_mask() returns
#				NULL for TARGET_NULL.
#   label=invalid label N	disk_label N+1, but group N is deleted or past
#				the end of the disk_groups table, so
#				bch2_target_to_mask()'s TARGET_GROUP arm
#				returns NULL too.
#
# Only the first is what copygc used to produce; the second is what a stripe
# looks like after its label's disk group is removed. Checking only for
# "(none)" passes the second silently, which is the whole failure mode being
# tested for, just arrived at differently.
#
# Either way it is stamped into the stripe key, so it stays unconstrained for
# the life of the stripe - there is no fixing it after the fact.
#
# Takes the devices of an unmounted filesystem.
check_bcachefs_stripe_labels()
{
    local out
    if ! out=$(bcachefs list -b stripes "$@" 2>&1); then
	echo "check_bcachefs_stripe_labels: listing the stripes btree failed:"
	echo "$out"
	return 1
    fi

    # grep -c prints 0 and exits 1 when it matches nothing, and these run
    # under set -e - so the healthy case (no unlabelled stripes) kills the
    # test rather than passing it. Take the count and swallow the status.
    local nr unresolved
    nr=$(grep -c 'label=' <<< "$out")			|| nr=0
    unresolved=$(grep -cE 'label=(\(none\)|invalid label)' <<< "$out") || unresolved=0

    # A denominator, because the unresolved count is 0 both when every stripe
    # is correctly labelled and when there are no stripes at all. Callers run
    # an erasure_code workload first, so zero stripes means the workload
    # didn't do what the test assumes - a failure of the test rather than a
    # pass of the filesystem.
    if [[ $nr = 0 ]]; then
	echo "check_bcachefs_stripe_labels: no stripes found - nothing was checked"
	return 1
    fi

    if [[ $unresolved != 0 ]]; then
	echo "check_bcachefs_stripe_labels: $unresolved of $nr stripes have a label"
	echo "  that doesn't resolve, so they're spread over every rw device rather"
	echo "  than the background target:"
	grep -E 'label=(\(none\)|invalid label)' <<< "$out" | head -20 || true
	return 1
    fi

    echo "check_bcachefs_stripe_labels: $nr stripes, all labelled and resolving"
}

# What the mounted filesystem has counted, for a test to assert on - never the
# text of a log message or trace, which nothing keeps stable: rename the text
# and a check that it's absent passes on nothing.
#
# These set a variable of the caller's, and when they can't read what they're
# asked for they end the test, with exit: a count that isn't there must never
# read as 0. Returning failure wouldn't do - from $(...), or a helper called
# as "foo || return 1" or "if foo", set -e doesn't see it, and the empty
# string reads as 0.

# bch_counter VAR NAME: VAR = counter NAME's count since mount, from
# /sys/fs/bcachefs/*/counters/NAME - a sectors counter in bytes, from sysfs's
# human readable form, so approximate past 1k. No such counter - not mounted,
# renamed, removed - ends the test.
bch_counter()
{
    local -n __bch_counter_var=$1
    local f=$(echo /sys/fs/bcachefs/*/counters/$2) v=

    [[ -r $f ]] && v=$(awk '/since mount/ {print $3}' "$f" | sed 's/k$/K/' | numfmt --from=iec)
    if [[ ! $v =~ ^[0-9]+$ ]]; then
	echo "FAILED: no counter $2 at $f - can't tell what it counted"
	exit 1
    fi
    __bch_counter_var=$v
}

# bch_sb_error_count VAR ID: VAR = how many times the mounted filesystem has
# counted superblock error ID - an fsck error's name, as show-super prints it
# - since it was made, not since mount: the counts are the superblock's. From
# /sys/fs/bcachefs/*/errors, which lists the ones that have happened.
#
# XXX: nothing enumerates the error ids, so a misspelled ID reads 0, the same
# as one that never happened. Copy it from the source.
bch_sb_error_count()
{
    local -n __bch_sb_error_var=$1
    local f=$(echo /sys/fs/bcachefs/*/errors)

    if [[ ! -r $f ]]; then
	echo "FAILED: no errors file at $f - can't tell what errors were counted"
	exit 1
    fi
    __bch_sb_error_var=$(awk -v id="$2" '$1 == id {n = $2} END {print n + 0}' "$f")
}

# Superblock error counters after a test mean something went wrong - except
# when losing or corrupting data was the point. Tests that deliberately
# trigger data errors declare the counters they expect as a regex
# alternation before their end checks, e.g.:
#     ktest_expect_sb_errors="data_read_csum_err_recovered|data_read_io_err"
# Anything not declared still fails the test.
check_bcachefs_errors()
{
    # The errors section is being replaced by errors_v2; check whichever
    # this version of the tools knows about, so the check doesn't turn
    # into a silent no-op when the section moves.
    local fields="errors,errors_v2"
    bcachefs show-super -f $fields $1 >& /dev/null || fields="errors"

    for i in $@; do
	if bcachefs show-super -f $fields $i|
	    sed -nE '/^errors(_v2)? /,${/^errors(_v2)? /!p;}'|
	    grep -E '[a-z]'|
	    grep -vE "^\s*(${ktest_expect_sb_errors:-no_errors_expected})\s"; then
	    return 1
	fi
    done
}

# Per-device IO error counters from the member section. Checksum errors are
# never expected in a healthy test VM - they mean we wrote bad data or read
# the wrong location, even when replication/EC reconstruct silently repairs
# the damage and the test otherwise passes. Tests that corrupt devices on
# purpose (scrub tests, read_corrupt_ratio injection) set
# ktest_expect_device_errors=1 before their end checks.
check_bcachefs_device_errors()
{
    [[ -v ktest_expect_device_errors ]] && return 0

    for i in $@; do
	if bcachefs show-super -f members_v2 $i|
	    grep -E '^\s*checksum errors:'|
	    grep -vE ':\s*0$'; then
	    echo "nonzero device checksum error counter on $i"
	    return 1
	fi
    done
}

expect_sysfs()
{
    prefix=$1
    name=$2
    value=$3

    for file in $(echo /sys/fs/bcachefs/*/${prefix}*/${name}); do
        if [ -e $file ]; then
            current="$(cat $file)"
            if [ "$current" != "$value" ]; then
                echo "Mismatch for $file: got $current, want $value"
                exit 1
            else
                echo "OK: $file $value"
            fi
        fi
    done
}

antagonist_shrink()
{
    while true; do
	find /sys/fs/bcachefs -name prune_cache|{
	    while read f; do
		echo 1000000 > $f > /dev/null 2>&1 || true
	    done
	}

	sleep 5
    done
}

expensive_debug_checks_set()
{
    files="expensive_debug_checks debug_check_btree_locking debug_check_iterators debug_check_bset_lookups debug_check_btree_accounting debug_check_bkey_unpack"
    echo $1 |tee $files >& /dev/null || true
}

antagonist_expensive_debug_checks()
{
    # This only exists if CONFIG_BCACHE_DEBUG is on
    cd /sys/module/bcachefs/parameters

    # The parameters are the module's: killed while they're on, they'd stay on
    # for every later test in the VM. The subtest's jobs are killed with TERM,
    # this loop's sleep first, so the trap runs last.
    trap 'expensive_debug_checks_set 0; exit' TERM

    while true; do
	expensive_debug_checks_set 1
	sleep 5
	expensive_debug_checks_set 0
	sleep 10
    done
}

antagonist_trigger_gc()
{
    while true; do
	sleep 10
	echo 1 | tee /sys/fs/bcachefs/*/internal/trigger_gc >& /dev/null || true
    done
}

antagonist_switch_str_hash()
{
    cd /sys/fs/bcachefs

    while true; do
	for i in crc32c crc64 siphash; do
	    echo $i | tee */options/str_hash >& /dev/null || true
	    sleep 2
	done
    done
}

antagonist_switch_crc()
{
    cd /sys/fs/bcachefs

    while true; do
	for i in crc32c crc64; do
	    echo $i | tee */options/data_checksum */options/metadata_checksum >& /dev/null || true
	    sleep 2
	done
    done
}

antagonist_cat_sysfs_debugfs()
{
    set +o errexit
    set +o pipefail

    while true; do
	cd /sys/fs/bcachefs
	cat `find -type f` &> /dev/null || true

	cd /sys/kernel/debug/bcachefs
	cat `ls */* 2>/dev/null` &> /dev/null || true

	sleep 5
    done
}

bcachefs_slowpath_event_filter()
{
    grep  -E '(fail|restart|blocked|full)'|
	grep -vE '(btree_path|mem_realloced|trans_restart_injected|io_move_write_fail|and_poison|write_buffer_flush|journal_res_get_blocked)'
}

bcachefs_slowpath_tracepoints()
{
    ls /sys/kernel/tracing/events/bcachefs|bcachefs_slowpath_event_filter
}

bcachefs_antagonist()
{
    # Enable tracepoints check_bcachefs_counters will want to see
    setup_tracing `bcachefs_slowpath_tracepoints`

    # Enable all bcachefs tracepoints - good for test coverage, but very heavy
    # setup_tracing bcachefs:*

    #echo 1 > /sys/module/bcachefs/parameters/expensive_debug_checks
    #echo 1 > /sys/module/bcachefs/parameters/debug_check_iterators
    #echo 1 > /sys/module/bcachefs/parameters/debug_check_btree_accounting
    #echo 1 > /sys/module/bcachefs/parameters/test_alloc_startup
    #echo 1 > /sys/module/bcachefs/parameters/test_restart_gc
    #echo 1 > /sys/module/bcachefs/parameters/test_reconstruct_alloc
    #echo 1 > /sys/module/bcachefs/parameters/verify_btree_ondisk
    #echo 1 > /sys/module/bcachefs/parameters/verify_all_btree_replicas
    #echo 1 > /sys/module/bcachefs/parameters/btree_gc_coalesce_disabled
    #echo 1 > /sys/module/bcachefs/parameters/key_merging_disabled
    #echo 1 > /sys/module/bcachefs/parameters/journal_seq_verify

    #enable_race_faults

    if [[ ! -v NO_BCACHEFS_DEBUG ]]; then
	antagonist_expensive_debug_checks &
	antagonist_shrink &
	antagonist_sync &
	antagonist_trigger_gc &
	antagonist_cat_sysfs_debugfs &
	#antagonist_switch_str_hash &
    fi
}

# Every slowpath counter show-super has for @dev - zeroes too, so that none
# read can be told from none that happened
get_slowpath_counters()
{
    local dev=$1

    bcachefs show-super --field-only counters "$dev"|
	bcachefs_slowpath_event_filter || true
}

_check_bcachefs_counters()
{
    local dev=$1
    local ratio=$2
    local nr_commits=$(bcachefs show-super --field-only counters "$dev"|awk '/\<transaction_commit\>/ {print $2}')
    local nr_data_update=$(bcachefs show-super --field-only counters "$dev"|awk '/\<data_update\>/ {print $2}')
    local ret=0

    # Both bail-outs below mean "couldn't read the data", not "the data was
    # fine" - and to anyone reading the log they are indistinguishable from a
    # clean pass unless they say so. A field rename or an output format change
    # in show-super would switch this check off across the whole suite in
    # silence, and the slowpath counters are what catch excess transaction
    # restarts and bucket alloc failures.
    if [[ -z $nr_commits ]]; then
	echo "$dev: no transaction_commit counter - slowpath counter check SKIPPED"
	return 0
    fi

    local slowpath=$(set +e; set +o pipefail; get_slowpath_counters $dev)

    if [[ -z $slowpath ]]; then
	echo "$dev: no slowpath counters read - counter check SKIPPED"
	return 0
    fi

    # Those that happened; all zero is a clean pass
    local counters=$(grep -v ' 0$' <<< "$slowpath" || true)

    while IFS= read -r line; do
	[[ -n $line ]] || continue
	linea=($line)

	local event="${linea[0]}"
	local nr="${linea[1]}"

	local max_fail=$((nr_commits / ratio))

	if echo $event| grep data_update >/dev/null; then
	    max_fail=$((nr_data_update / ratio))
	fi

	max_fail=$((max_fail + 100))

	if [[ $event = trans_restart_would_deadlock ]]; then
	    max_fail=$((max_fail * 5))
	fi

	if [[ $event = bucket_alloc_fail ]]; then
	    max_fail=$((max_fail * 5))
	fi

	if (( nr > max_fail )); then
	    echo "$dev: Too many $event: $nr (max: $max_fail)"
	    # Insert 0 byte seperators at the beginning of each trace event,
	    # then grep in null separator mode to print full output of
	    # multiline trace events:
	    sed -e '/ \[[0-9]\{3\}\]/ i\\x00' /sys/kernel/tracing/trace|grep -z "$event"|tail -n500 || true
	    ret=1
	fi
    done <<< "$counters"

    if [[ $ret = 1 ]]; then
	echo "Max failed events:   $max_fail"
	echo "Transaction commits: $nr_commits"
	echo "Data update sectors: $nr_data_update"
    fi

    # some fstests do strange things that will cause this to fail - we don't particularly care:
    bcachefs reset-counters $dev >& /dev/null || true
    return $ret
}

# check_bcachefs_counters [--ratio=N] <dev>...
#
# Each slowpath event may happen once per N transaction commits (data update
# sectors, for data update events), plus 100; N is 20 by default. A named
# option, not a positional one: every other argument is a device.
check_bcachefs_counters()
{
    local ratio=20

    if [[ ${1:-} = --ratio=* ]]; then
	ratio=${1#--ratio=}
	shift
    fi

    for dev in "$@"; do
	_check_bcachefs_counters "$dev" "$ratio"
    done
}

# bcachefs_test_end_checks [--ratio=N] <dev>...
#
# --ratio is check_bcachefs_counters'.
bcachefs_test_end_checks()
{
    local ratio=()

    if [[ ${1:-} = --ratio=* ]]; then
	ratio=("$1")
	shift
    fi

    check_bcachefs_leaks
    check_bcachefs_errors "$@"
    check_bcachefs_device_errors "$@"
    check_bcachefs_counters "${ratio[@]}" "$@"
}

# bcachefs_save_stats: what each mounted filesystem knows that its superblock
# doesn't keep, so it's gone at unmount - per transaction, the most paths and
# memory it took and the paths at its most, its durations and lock times; the
# time stats; the counters since mount. Saved in the subtest's output dir, the
# CI dashboard's "output directory", as stats/<n>/, n counting saves: debugfs's
# under the filesystem's debugfs name, sysfs's under its UUID.
bcachefs_save_stats()
{
    local out=${ktest_test_output:-/tmp}/stats d

    mkdir -p "$out"
    out=$out/$(ls "$out" | wc -l)

    for d in /sys/kernel/debug/bcachefs/*/; do
	[[ -r $d/btree_transaction_stats ]] || continue
	mkdir -p "$out/$(basename "$d")"
	cat "$d/btree_transaction_stats" > "$out/$(basename "$d")/btree_transaction_stats" || true
    done

    for d in /sys/fs/bcachefs/*/; do
	[[ -d $d/counters ]] || continue
	mkdir -p "$out/$(basename "$d")"
	cat "$d/internal/btree_trans_stats_json" > "$out/$(basename "$d")/btree_trans_stats.json" || true
	cp -r "$d/time_stats_json" "$d/counters" "$out/$(basename "$d")/" || true
    done
}

# bcachefs_umount_and_check [--ratio=N] <dev>...: a test's end - every
# bcachefs filesystem's stats saved and it unmounted, <dev>s fsck'd without
# repairing, then bcachefs_test_end_checks on the first: what they check is in
# the superblock, which every member has.
bcachefs_umount_and_check()
{
    local ratio=()

    if [[ ${1:-} = --ratio=* ]]; then
	ratio=("$1")
	shift
    fi

    bcachefs_save_stats
    umount -a -t bcachefs
    bcachefs fsck -ny "$@"
    bcachefs_test_end_checks "${ratio[@]}" "$1"
}

# Subvolumes deleted but not yet torn down: their key sits in state "unlinked"
# until the cleanup worker runs bch2_subvolume_set_deleted().
nr_unlinked_subvols()
{
    bcachefs list -b subvolumes /mnt | grep -cw unlinked || true
}

# wait_nr_unlinked_subvols <nr> <seconds>
#
# Polls once a second: each bcachefs list opens a (nostart) bch_fs to format
# keys, which logs.
wait_nr_unlinked_subvols()
{
    local nr

    for _ in $(seq 1 $2); do
	nr=$(nr_unlinked_subvols)
	[[ $nr == "$1" ]] && return 0
	sleep 1
    done

    echo "$nr subvolumes still unlinked after $2s, expected $1"
    bcachefs list -b subvolumes /mnt
    return 1
}

# bcachefs scrub's exit bits: 1 an error, then one per class of what it found
SCRUB_CORRECTED=2
SCRUB_LOST=4
SCRUB_UNVERIFIED=8
SCRUB_UNAVAILABLE=16
SCRUB_REPAIR_FAILED=32
SCRUB_UNCORRECTED=$((SCRUB_LOST | SCRUB_UNVERIFIED | SCRUB_UNAVAILABLE | SCRUB_REPAIR_FAILED))

# On-disk corruption injection: parse physical pointer locations out of
# bkey listings (bcachefs list / list_journal), then overwrite them on
# the raw device. Used by the scrub corruption tests.

# bcachefs_ptr_sectors <bucket_size_sectors> <dev_idx>
#
# Print the raw device sector of every pointer on member device
# <dev_idx>, parsed from a bkey listing on stdin. Pointers print as
# "ptr: <devname> <dev>:<bucket>:<offset> gen <g>"; key positions are
# also colon-separated numbers, so only accept tokens adjacent to a
# "ptr:" marker.
bcachefs_ptr_sectors()
{
    awk -v bsz="$1" -v dev="$2" '
	{
	    for (i = 1; i < NF; i++) {
		if ($i != "ptr:")
		    continue
		for (j = i + 1; j <= i + 2 && j <= NF; j++)
		    if ($j ~ /^[0-9]+:[0-9]+:[0-9]+$/) {
			split($j, p, ":")
			if (p[1] == dev)
			    print p[2] * bsz + p[3]
			break
		    }
	    }
	}'
}

# btree_leaf_mid_sectors <btree> <bucket_size_sectors> <dev_idx> <dev>...
#
# For each leaf of <btree> that's written 16 sectors or more, the sector half
# way into it, on member device <dev_idx>.
btree_leaf_mid_sectors()
{
    local btree=$1 bsz=$2 dev=$3
    shift 3
    bcachefs list -m nodes -b "$btree" -l 0 "$@" 2>/dev/null | awk -v bsz="$bsz" -v dev="$dev" '
	{ for (i = 1; i < NF; i++) if ($i == "written") w = $(i + 1) }
	/ ptr: / && w >= 16 {
	    for (i = 1; i <= NF; i++)
		if ($i ~ /^[0-9]+:[0-9]+:[0-9]+$/) {
		    split($i, p, ":")
		    if (p[1] == dev)
			print p[2] * bsz + p[3] + int(w / 2)
		}
	}'
}

# bcachefs_first_stripe_blocks <bucket_size_sectors>
#
# For the first stripe in `bcachefs list -b stripes` output on stdin,
# print "meta <nr_data> <nr_redundant>" followed by one
# "block <idx> <dev> <sector>" line per stripe block, in block order
# (data blocks first, then parity).
bcachefs_first_stripe_blocks()
{
    awk -v bsz="$1" '
	/blocks [0-9]+:[0-9]+/ {
	    if (found)
		exit
	    found = 1
	    match($0, /blocks [0-9]+:[0-9]+/)
	    split(substr($0, RSTART + 7, RLENGTH - 7), b, ":")
	    nr_data = b[1]
	    nr_red = b[2]
	    idx = 0
	    print "meta", nr_data, nr_red
	    next
	}
	found {
	    for (i = 1; i <= NF; i++)
		if ($i ~ /^[0-9]+:[0-9]+:[0-9]+$/) {
		    split($i, p, ":")
		    print "block", idx, p[1], p[2] * bsz + p[3]
		    idx++
		}
	    if (idx >= nr_data + nr_red)
		exit
	}'
}

# bcachefs_corrupt_sectors <dev>
#
# Overwrite 4k with random data at each sector read from stdin; prints
# the number of locations corrupted.
bcachefs_corrupt_sectors()
{
    local dev=$1 nr=0 sector
    while read -r sector; do
	dd if=/dev/urandom of="$dev" bs=512 seek="$sector" count=8 \
	    conv=notrunc status=none
	nr=$((nr + 1))
    done
    echo "corrupted $nr x 4k at pointer locations on $dev" >&2
    echo $nr
}

fill_device()
{
    local filename=$1

    fio						\
	--filename="$filename"			\
	--ioengine=sync				\
	--name=write				\
	--rw=write				\
	--bs=16M				\
	--fill_fs=1
    echo 3 > /proc/sys/vm/drop_caches
}

run_fio_base()
{
    fio --eta=always				\
	--exitall_on_error=1			\
	--randrepeat=0				\
	--ioengine=libaio			\
	--iodepth=64				\
	--iodepth_batch=16			\
	--direct=1				\
	--numjobs=1				\
	--verify_fatal=1			\
	--filename=/mnt/fiotest		    	\
	"$@"
}

run_fio()
{
    local loops=$(((ktest_priority + 1) * 4))

    fio --eta=always				\
	--exitall_on_error=1			\
	--ioengine=libaio			\
	--iodepth=64				\
	--iodepth_batch=16			\
	--direct=1				\
	--numjobs=1				\
	--verify=sha1				\
	--verify_fatal=1			\
	--buffer_compress_percentage=30		\
	--filename=/mnt/fiotest		    	\
	--filesize=3500M			\
	--loops=$loops				\
	"$@"
}

run_fio_randrw()
{
    set_watchdog 1200
    run_fio					\
	--name=randrw				\
	--rw=randrw				\
	--bsrange=4k-1M				\
	"$@"
}

run_basic_fio_test_counter_threshold()
{
    set_watchdog 1200
    local devs=()

    local ratio=$1
    shift

    for i in "$@"; do
	[[ ${i:0:1} != - ]] && devs+=($i)
    done

    bcachefs_antagonist

    run_quiet "" bcachefs format -f --discard --no_initialize --errors=ro "$@"

    mount -t bcachefs -o fsck "$(join_by : "${devs[@]}")" /mnt

    #enable_memory_faults
    run_fio_randrw
    #dd if=/dev/zero of=/mnt/foo bs=2M count=1024 oflag=direct
    #disable_memory_faults

    umount /mnt

    # test remount:
    #mount -t bcachefs -o fsck $(join_by : "${devs[@]}") /mnt
    #umount /mnt

    bcachefs fsck -ny "${devs[@]}"
    bcachefs_test_end_checks --ratio="$ratio" "${devs[0]}"
}

run_basic_fio_test()
{
    run_basic_fio_test_counter_threshold 10 "$@"
}

require-kernel-config DEBUG_FS
#require-kernel-config DYNAMIC_FAULT

run_fault_injection_test()
{
    local class="class $1"
    local fn=$2

    local control=/sys/kernel/debug/dynamic_fault/control
    local nr=$(grep "class:$1" $control|wc -l)

    for ((i=0; i<nr; i++)); do
	local fault="class $1 index $i"
	#echo -n "TESTING FAULT "; grep $class $control|sed -n $((i+1))p

	echo "TESTING FAULT $fault"

	set_faults "$fault enable"

	$fn "$fault"
	set_faults "$fault disable"
    done
}
