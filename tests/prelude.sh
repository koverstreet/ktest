#!/usr/bin/env bash
# Basic libs for ktest tests:

. $(dirname $(readlink -e "${BASH_SOURCE[0]}"))/../lib/common.sh

: "${ktest_deps_dir:=${HOME:-/root}/.ktest/deps}"

if [[ ! -v ktest_interactive ]]; then
    ktest_failfast=false
    ktest_interactive=false
    ktest_verbose=false
    ktest_priority=0
fi

# Scalar defaults: only set if not already provided (by the harness env
# or an eval'd `deps` output) — an inherited value should win. Guarded
# per-variable: the harness exports an arbitrary subset of ktest_* vars,
# so a single-variable proxy guard would skip the defaults for the rest.
: "${ktest_cpus:=$(nproc)}"
: "${ktest_mem:=}"
# Did the test ask for a specific architecture, via config-arch? Only then is
# ktest_arch ours to report in `deps` - see the emitter below.
: "${ktest_arch_set:=false}"
: "${ktest_timeout:=}"
: "${ktest_timeout_multiplier:=1}"
: "${ktest_mem_multiplier:=1}"

# virtio-scsi-pci seems to be buggy: reading the superblock on the root
# filesystem randomly returns zeroes. Still true as of 2026-08-19 - the guest
# panics with "unable to mount root fs on /dev/sda" a few percent of boots,
# more often under load, with the disk itself enumerated and attached. It was
# briefly the default here and had to be backed out.
#
# Tests that need to unplug a device set it for themselves: qemu won't hotplug
# on the root complex, which is where virtio-blk disks are attached. Paying
# for that per-test costs one flaky test; paying for it globally costs a
# random few percent of every boot in the suite.
#ktest_storage_bus=virtio-scsi-pci
: "${ktest_storage_bus:=virtio-blk}"

: "${ktest_compiler:=${CC:-gcc}}"
: "${ktest_allow_taint:=false}"

: "${ktest_tests_unknown:=false}"
: "${ktest_kconfig_base:=}"
: "${ktest_no_kbuild:=false}"
: "${ktest_no_vm:=false}"
: "${ktest_kbuild_target:=}"

: "${BUILD_ON_HOST:=}"

# Accumulator arrays/counter: always start fresh. The test body appends
# to these (config-scratch-devs, require-kernel-config, …); bash arrays
# can't be inherited through the environment anyway, so there's nothing
# a guard could correctly preserve. Must stay outside the ktest_cpus
# guard — an inherited ktest_cpus there would skip them and leave
# config-* appending to unset vars.
ktest_kernel_append=()
ktest_kernel_make_append=()
ktest_images=()
ktest_rw_images=()
ktest_scratch_dev=()
ktest_scratch_dev_sizes=()
ktest_scratch_dev_count=0
ktest_make_install=()
ktest_kernel_config_require=()
ktest_kernel_config_require_soft=()
ktest_qemu_append=()

case $ktest_storage_bus in
    virtio-blk)
        ktest_dev_prefix="vd"
        ;;
    *)
        ktest_dev_prefix="sd"
        ;;
esac

require-git()
{
    local req="$1"
    local dir=$(basename $req)
    dir=${dir%%.git}

    # Second-arg relative paths (e.g. "../xfstests") collapse to their
    # basename — the deps dir is flat, with no hierarchy to step through.
    if [[ $# -ge 2 ]]; then
	dir=$(basename "$2")
    fi

    dir=$ktest_deps_dir/$dir

    if [[ ! -d $dir ]]; then
	mkdir -p "$ktest_deps_dir"
	git clone $req $dir
    fi
}

do-build-deb()
{
    local path=$(readlink -e "$1")
    local name=$(basename $path)

    get_tmpdir

    make -C "$path"

    cp -drl $path $ktest_tmp
    pushd "$ktest_tmp/$name" > /dev/null

    # make -nc actually work:
    rm -f debian/*.debhelper.log

    debuild --no-lintian -b -i -I -us -uc -nc
    popd > /dev/null
}

# $1 is a source repository, which will be built (with make) and then turned
# into a dpkg
require-build-deb()
{
    local req=$1

    if ! [[ -d $req ]]; then
	echo "build-deb dependency $req not found"
	exit 1
    fi

    checkdep debuild devscripts

    run_quiet "building $(basename $req)" do-build-deb $req
}

require-make()
{
    local req=$(dirname $(readlink -e ${BASH_SOURCE[1]}))/$1

    # Beside the test, or where require-git clones it:
    [[ -d $req ]] || req=$ktest_deps_dir/$1

    if [[ ! -d $req ]]; then
	echo "require-make: $1 not found beside $(basename ${BASH_SOURCE[1]}) or in $ktest_deps_dir"
	exit 1
    fi

    ktest_make_install+=("$req")

    if [[ -n $BUILD_ON_HOST ]]; then
	run_quiet "building $1" make -C "$req"
    fi
}

require-kernel-config()
{
    local OLDIFS=$IFS
    IFS=','

    for i in $1; do
	ktest_kernel_config_require+=("$i")
    done

    IFS=$OLDIFS
}

require-kernel-config-soft()
{
    ktest_kernel_config_require_soft+=("$1")
}

# Drop every requirement for option $1 (FOO, FOO=y, FOO=n, ...), hard or soft:
# for an overlay - a variant's *-base.sh - turning off what kconfig.sh turns
# on. Both would otherwise be checked, and one always fails.
unrequire-kernel-config()
{
    local opt keep=()

    for opt in "${ktest_kernel_config_require[@]}"; do
	[[ ${opt%%=*} = "$1" ]] || keep+=("$opt")
    done
    ktest_kernel_config_require=("${keep[@]}")

    keep=()
    for opt in "${ktest_kernel_config_require_soft[@]}"; do
	[[ ${opt%%=*} = "$1" ]] || keep+=("$opt")
    done
    ktest_kernel_config_require_soft=("${keep[@]}")
}

# True if dotted-numeric version $1 >= $2 (sort -V ordering). An empty $1 — e.g.
# $ktest_kernel_version outside a kernel build — sorts below everything, so it
# compares as false.
version-ge()
{
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" = "$1" ]]
}

require-qemu-append()
{
    ktest_qemu_append+=("$@")
}

require-qemu-prepend()
{
    ktest_qemu_prepend+=("$@")
}

require-kernel-append()
{
    ktest_kernel_append+=("$1")
}

require-kernel-make-append()
{
    ktest_kernel_make_append+=("$1")
}

require-gcov()
{
    local dir=$(echo "${1%/}"|tr / _)

    require-kernel-make-append "GCOV_PROFILE_$dir=y"
    require-kernel-config GCOV_KERNEL
}

# The suffix the kernel gives the disk at <index>: 26-base counting with a nil
# entry from the second digit on, so 0 is "a", 25 is "z", 26 is "aa", 701 is
# "zz" and 702 is "aaa". virtio_blk's virtblk_name_format() and sd's
# sd_format_disk_name() are the same function, so this covers every bus.
#
# A hardcoded {b..z} covered 25 devices and then died on the 26th with
# "chars[$n]: unbound variable" - no message, just a bash error, on a test
# that had asked for one disk too many.
disk_name_suffix()
{
    local index=$1
    local letters=abcdefghijklmnopqrstuvwxyz
    local out=""

    while (( index >= 0 )); do
	out=${letters:$((index % 26)):1}$out
	index=$(( index / 26 - 1 ))
    done

    echo "$out"
}

config-scratch-devs()
{
    # The root disk is virtio-blk on every bus (see libktest.sh qemu_disk), so
    # it only takes up a name when the scratch devices are virtio-blk too: on
    # any other bus the first scratch device is sda, not sdb.
    local index=$ktest_scratch_dev_count

    [[ $ktest_storage_bus = virtio-blk ]] && index=$((index + 1))

    ktest_scratch_dev+=("/dev/$ktest_dev_prefix$(disk_name_suffix $index)")
    ktest_scratch_dev_count=$((ktest_scratch_dev_count + 1))

    ktest_scratch_dev_sizes+=("$1")
}

config-pmem-devs()
{
    ktest_pmem_devs+=("$1")
}

config-image()
{
    ktest_images+=("$1")
}

config-rw-image()
{
    ktest_rw_images+=("$1")
}

config-cpus()
{
    ktest_cpus=$1
}

config-mem()
{
    local bytes=$(echo $1|numfmt --from=iec)
    ktest_mem=$((bytes / 1048576))
}

config-mem-multiplier()
{
    ktest_mem_multiplier=$(($ktest_mem_multiplier * $1))
}

config-timeout()
{
    n=$1
    if [ "${EXTENDED_DEBUG:-0}" == 1 ]; then
	n=$((n * 2))
    fi
    ktest_timeout=$n
}

config-timeout-multiplier()
{
    ktest_timeout_multiplier=$(($ktest_timeout_multiplier * $1))
}

config-arch()
{
    ktest_arch=$1
    ktest_arch_set=true
}

config-compiler()
{
    ktest_compiler=$1
}

config-no-kbuild()
{
    ktest_no_kbuild=true
}

config-no-vm()
{
    ktest_no_vm=true
}

config-kconfig-base()
{
    ktest_kconfig_base=$1
}

config-kbuild-target()
{
    ktest_kbuild_target=$1
}

allow_taint()
{
    ktest_allow_taint=true
}

create_ktest_user()
{
    groupadd -g 1000 ktest_group	>& /dev/null || true
    useradd -u 1000 -g 1000 ktest_user	>& /dev/null || true
}

# set_as_user
#
# Sets $as_user to a command prefix that runs its arguments unprivileged, and
# $as_user_uid/$as_user_gid to the identity they'll run as.
#
# Tests that enforce a limit against a caller need this, because root is not an
# ordinary caller: it holds CAP_SYS_RESOURCE, which bcachefs' ignore_hardlimit()
# honours, so a quota set against root is never enforced against root. A test
# that sets a limit and then exceeds it as root is testing nothing.
#
# The uid is reported rather than assumed because the two implementations don't
# name the same thing - setpriv takes a number, runuser takes a name - and a
# caller that has to name the same identity somewhere else ("setquota -u") has
# to use whatever we actually ran as.
set_as_user()
{
    if command -v setpriv > /dev/null; then
	as_user_uid=65534
	as_user_gid=65534
	as_user="setpriv --reuid=$as_user_uid --regid=$as_user_gid --clear-groups"
    elif command -v runuser > /dev/null; then
	as_user_uid=$(id -u nobody)
	as_user_gid=$(id -g nobody)
	as_user="runuser -u nobody --"
    else
	echo "TEST FAILED: no setpriv or runuser to drop privileges with"
	exit 1
    fi
}

# Say something to the supervisor.
#
# It matches these at the start of a line (str_starts_with, lib/supervisor.c),
# so one has to begin one - hence the leading newline, unconditionally. A test
# that has left the console mid-line, which anything drawing a prompt or a
# progress display does, would otherwise have its next control message welded
# onto the end of that line and silently dropped: logged, matched by nothing,
# acted on by no one.
#
# Measured, and it cost an afternoon: a degraded-mount prompt ending in
# "[y / r=read-only / N] " swallowed a drive_add, and the device_add on the
# next line then failed looking for a drive that was never created. The failure
# named the wrong half, twice removed from the cause.
ktest_control()
{
    printf '\n%s\n' "$*"
}

set_watchdog()
{
    ktest_timeout=$1
    ktest_timeout=$((ktest_timeout * ktest_timeout_multiplier))

    ktest_control "WATCHDOG $ktest_timeout"
}

# qemu_monitor <command>...
#
# Run a qemu monitor command against the VM we are running inside. The monitor
# socket is on the host, so we ask the supervisor to do it, over the console,
# the same way set_watchdog asks for a timeout.
#
# Mostly for making devices come and go:
#
#	qemu_monitor device_del dev3
#	qemu_monitor device_add virtio-blk-pci,drive=disk3,id=dev3
#
# The device ids are dev$N, numbered in the order start_vm attaches them, and
# match the vm/dev-$N backing files.
#
# Fire and forget - there is no reply, by design. To know a command took
# effect, watch for it in the guest (/sys/block, or a udev event); that is a
# stronger check than the monitor's acknowledgement, and it is what a test
# actually cares about. Nothing arrives if the supervisor could not reach the
# socket, so a test must never treat "I asked" as "it happened".
#
# scratch_dev_unplug()/scratch_dev_plug() below are that done properly for
# scratch devices, and are what a test wants instead of this.
qemu_monitor()
{
    ktest_control "QEMU_MONITOR $*"
}

# What qemu currently calls a scratch device, and whether the guest has it.
#
# A plug cannot reuse the ids the previous one had (see scratch_dev_plug), so
# this is what says which ids the device answers to now. It lives in a file
# rather than a variable because run_tests() runs each subtest in a subshell:
# a variable set by a test that unplugs and replugs dies with that subtest,
# and the next one would go on to delete an id qemu no longer has.
#
# Format is "gone|present <device id> <generation>".
scratch_dev_state_file()	{ echo "$ktest_tmp/qemu-scratch-dev.$1"; }

scratch_dev_state()
{
    local f=$(scratch_dev_state_file $1)

    if [[ -e $f ]]; then
	cat "$f"
    else
	echo "present dev$((ktest_scratch_dev_base + $1)) 0"
    fi
}

# After a failed test, put back whatever it unplugged: a test that dies between
# the unplug and the plug would otherwise take every test after it down with
# it, and five failures that are one failure are worse than useless.
scratch_dev_replug_all()
{
    local f state id gen

    for f in "${ktest_tmp:-/nonexistent}"/qemu-scratch-dev.*; do
	[[ -e $f ]] || continue

	read -r state id gen < "$f"
	[[ $state = gone ]] || continue

	echo "restoring scratch device ${f##*.}, left unplugged by a failed test"
	scratch_dev_plug "${f##*.}"
    done
}

# Whether nothing holds @dev - no mount, no other exclusive open - asked the
# way the next test's mkfs will ask, by opening it O_EXCL. fuser can't say:
# it sees only processes, and a mounted filesystem holds its devices from
# inside the kernel.
dev_unclaimed()
{
    perl -MFcntl -e 'sysopen(my $f, $ARGV[0], O_RDONLY | O_EXCL) or exit 1' "$1"
}

# After a failed test, unmount what it left under /mnt until its scratch
# devices are free. Retried, not done once: a mount can stay busy for a moment
# after the last process using it is gone, with nothing for fuser to find.
scratch_devs_release()
{
    local i mnt dev held=()

    for ((i = 0; i < 30; i++)); do
	awk '$2 ~ /^\/mnt/ {print $2}' /proc/mounts | sort -r | while read -r mnt; do
	    fuser -k -M -m "$mnt" >/dev/null 2>&1 || true
	    umount "$mnt" 2>/dev/null || true
	done

	held=()
	for dev in "${ktest_scratch_dev[@]}"; do
	    if [[ -b $dev ]] && ! dev_unclaimed "$dev"; then
		held+=("$dev")
	    fi
	done

	if [[ ${#held[@]} = 0 ]]; then
	    return
	fi
	sleep 1
    done

    echo "scratch devices still in use after a failed test, after ${i}s: ${held[*]}"
    for dev in "${held[@]}"; do
	awk -v d="${dev##*/}" 'index($1, d)' /proc/mounts
	{ ls -A "/sys/class/block/${dev##*/}/holders" 2>/dev/null || true; } | sed "s|^|$dev held by |"
    done
    awk '$2 ~ /^\/mnt/ {print $2}' /proc/mounts | while read -r mnt; do
	fuser -v -M -m "$mnt" 2>&1 || true
    done
}

# scratch_dev_unplug <index>
# scratch_dev_plug   <index>
#
# Take a scratch device away from the guest and give it back: the block device
# disappears entirely, along with anything udev built on top of it, the way it
# does when a disk is pulled and later reseated.
#
# The two things needed to name a device to qemu both come from start_vm, so
# nothing here has to be kept in step with how disks are attached there:
# $ktest_scratch_dev_base is the disk number of scratch device 0, and field N
# of $ktest_qemu_devices is the -device argument that created disk N.
#
# Waiting for the guest to catch up is the whole point, not a nicety. qemu
# discards a monitor command naming a device that doesn't exist and tells
# nobody, and qemu_monitor has no reply to check, so without the wait a test
# that named the wrong device would pass exactly as happily as one that
# worked.
scratch_dev_unplug()
{
    local dev=${ktest_scratch_dev[$1]}

    # Guarded rather than defaulted: an unset base would resolve to disk 0,
    # which is the root disk. Spelled :- so the guard is what reports it,
    # rather than nounset firing first with a message about a variable name.
    if [[ -z ${ktest_scratch_dev_base:-} ]]; then
	echo "scratch_dev_unplug: ktest_scratch_dev_base unset, don't know which qemu disk $dev is"
	exit 1
    fi

    if [[ ! -b $dev ]]; then
	echo "scratch_dev_unplug: $dev is not there to unplug"
	exit 1
    fi

    # Whichever hotplug driver claimed the slots registers them under
    # /sys/bus/pci/slots - acpiphp for the pcie-pci-bridge the scratch disks
    # sit behind, pciehp for a bare root port. Nothing there means the kernel
    # has no PCI hotplug at all, so qemu's eject request has no one to answer
    # it: say that outright rather than spending 30s and then reporting a
    # device that didn't move.
    local slots=(/sys/bus/pci/slots/*)

    if [[ ! -e ${slots[0]} ]]; then
	echo "scratch_dev_unplug: no PCI hotplug slots registered - is CONFIG_HOTPLUG_PCI_ACPI (x86) or CONFIG_HOTPLUG_PCI_SHPC (arm64) set?"
	exit 1
    fi

    local state id gen

    read -r state id gen <<< "$(scratch_dev_state $1)"

    qemu_monitor device_del $id
    wait_for_dev "$dev" gone "device_del $id"

    echo "gone $id $gen" > "$(scratch_dev_state_file $1)"
}

scratch_dev_plug()
{
    local dev=${ktest_scratch_dev[$1]}
    local devices drives

    if [[ -z ${ktest_scratch_dev_base:-} ]]; then
	echo "scratch_dev_plug: ktest_scratch_dev_base unset, don't know which qemu disk $dev is"
	exit 1
    fi

    mapfile -t devices <<< "${ktest_qemu_devices:-}"
    mapfile -t drives  <<< "${ktest_qemu_drives:-}"

    local nr=$((ktest_scratch_dev_base + $1))
    local spec=${devices[$nr]:-}
    local drive=${drives[$nr]:-}

    if [[ -z $spec || -z $drive ]]; then
	echo "scratch_dev_plug: no qemu drive/device for disk $nr"
	exit 1
    fi

    # The unplug took the backend with it - qdev's property release runs
    # blockdev_auto_del() - so the drive has to be put back before the device
    # can reference it. What it must NOT be put back as is the id it had
    # before: after a device_del, qemu can be left holding the id without the
    # backend, and answers both halves of that state at once -
    #
    #	drive_add  0 ...,id=disk1,...	Duplicate ID 'disk1' for drive
    #	device_add ...,drive=disk1	Property 'virtio-blk-device.drive'
    #					can't find value 'disk1'
    #
    # - the name taken, and the thing it names gone. The -drive on the command
    # line registers a QemuOpts entry under that id which outlives the
    # BlockBackend it created.
    #
    # drive_del cannot clean it up: it finds the drive by name, and the name is
    # what has already gone ("Error: Device 'disk1' not found", measured
    # against qemu 11.0.1). So don't try to reclaim the id - take a fresh one
    # for both the backend and the device, and rewrite the specs to match.
    # Nothing outside these two functions refers to either id.
    local state old_id gen

    read -r state old_id gen <<< "$(scratch_dev_state $1)"
    gen=$((gen + 1))

    drive=${drive/id=disk$nr,/id=disk${nr}p$gen,}
    spec=${spec/drive=disk$nr,/drive=disk${nr}p$gen,}
    spec=${spec/id=dev$nr/id=dev${nr}p$gen}

    # Record the generation before asking, and the success after. Two separate
    # facts, and writing them together is how one failed test became three: a
    # plug that qemu did not carry out left "present" behind, so
    # scratch_dev_replug_all() skipped a device that was gone, and every test
    # after it failed on a disk nobody would put back.
    #
    # The generation has to be banked either way. A half-done plug - drive
    # created, device not - has consumed both ids, and the next attempt must
    # take fresh ones rather than collide with what is already there.
    echo "gone dev${nr}p$gen $gen" > "$(scratch_dev_state_file $1)"

    qemu_monitor drive_add 0 "$drive"
    qemu_monitor device_add "$spec"

    wait_for_dev "$dev" present "device_add $spec"

    echo "present dev${nr}p$gen $gen" > "$(scratch_dev_state_file $1)"
}

# wait_for_dev <dev> gone|present <what we asked qemu for>
#
# The third argument is only for the failure message: what we asked for is the
# interesting thing by then, and the caller no longer has it in the log.
wait_for_dev()
{
    local dev=$1
    local want=$2
    local asked=$3
    local have
    local i

    for ((i = 0; i < 300; i++)); do
	have=gone
	if [[ -b $dev ]]; then
	    have=present
	fi

	if [[ $have = $want ]]; then
	    return 0
	fi

	sleep 0.1
    done

    echo "$dev not $want 30s after asking qemu for '$asked'"
    cat /proc/partitions
    exit 1
}

# assert_output_lacks PATTERN CMD...
# assert_output_has   PATTERN CMD...
#
# Assert on a command's output, having first established there IS output to
# assert on.
#
# The idiom these replace is
#
#	! some_command | grep -q PATTERN
#
# which is a silent pass waiting to happen. If some_command segfaults, exits
# nonzero, or has its output format changed out from under the test, grep
# matches nothing, the negation turns that into success, and the assertion has
# quietly stopped asserting.
#
# And pipefail IS set (lib/common.sh), which makes it worse: grep -q exits at
# its first match, some_command takes SIGPIPE writing the rest, and the
# pipeline fails on a real match - intermittently, since it depends on whether
# some_command was still writing. ec_encrypted_degraded_read's "no stripes"
# was this, on 16 stripes that existed. Outside these helpers, send grep's
# output to /dev/null rather than using -q, so it reads all its input.
#
# An assertion whose command died is not a passing assertion - it's a test that
# can no longer tell you what it claims to. Fail, and print what was captured.

# What the command actually said, for the assertions below. Labelled and
# indented because it lands in a log between kernel messages and ktest's own
# errors: unmarked, the one thing that says why the assertion failed reads as
# ambient noise, and the reader is left with what we expected and no sight of
# what we got.
print_output()
{
    echo "output was:"
    sed 's/^/\t/' <<<"$1"
}

assert_output_lacks()
{
    local pattern=$1 out rc=0
    shift

    # "|| rc=$?", not a bare assignment followed by rc=$?: run_test runs these
    # under `set -e`, where a bare `out=$(cmd)` with a failing cmd exits the
    # shell on the spot - before the check below, making the whole diagnostic
    # unreachable and reporting the raw prelude line instead. A compound
    # command is exempt from errexit, so this keeps the status to test.
    out=$("$@" 2>&1) || rc=$?
    if [[ $rc != 0 ]]; then
	echo "FAILED: '$*' exited $rc, so '$pattern must be absent' was never tested"
	print_output "$out"
	exit 1
    fi

    if grep -q -- "$pattern" <<<"$out"; then
	echo "FAILED: '$pattern' present in output of '$*'"
	print_output "$out"
	exit 1
    fi
}

assert_output_has()
{
    local pattern=$1 out rc=0
    shift

    # See assert_output_lacks() on "|| rc=$?" and errexit.
    out=$("$@" 2>&1) || rc=$?
    if [[ $rc != 0 ]]; then
	echo "FAILED: '$*' exited $rc, so '$pattern must be present' was never tested"
	print_output "$out"
	exit 1
    fi

    if ! grep -q -- "$pattern" <<<"$out"; then
	echo "FAILED: '$pattern' missing from output of '$*'"
	print_output "$out"
	exit 1
    fi
}

# assert_fails CMD...
#
# Assert the command failed. Use this instead of
#
#	! some_command
#
# which does nothing at all: bash's `set -e` explicitly exempts any command
# whose return value is inverted with '!', so a negated assertion cannot fail a
# test no matter what the command does. It reads like an assertion, it is in the
# test for the same reason an assertion would be, and it has never once fired.
#
#	set -e
#	! true				# keeps going
#	! echo x | grep -q x		# grep matches - and keeps going
#
# Prefer assert_fails_with when you can name something the failure should say;
# "it failed" and "it failed for the reason we meant" are different assertions,
# and a command can usually fail for reasons that have nothing to do with what
# the test is about.
# Unlike the three above this doesn't capture: only the exit status is being
# asserted on, so the command's output can go straight to the log where it's
# useful, and the command runs in this shell rather than a subshell - which
# matters when it's a function (run_fio) rather than a binary.
assert_fails()
{
    local rc=0

    # See assert_fails_with() on "|| rc=$?" and errexit.
    "$@" || rc=$?
    if [[ $rc == 0 ]]; then
	echo "FAILED: '$*' succeeded; expected it to fail"
	exit 1
    fi
}

# assert_fails_with PATTERN CMD...
#
# The error-path counterpart of the two above: assert the command failed AND
# said the right thing about it.
#
# Both halves matter, and the exit status is the half that's easy to lose. For
# a refusal - "fsck declined to touch a mounted filesystem" - success and
# failure can produce similar-looking output, and a test that only grepped
# would pass whether we refused or went ahead and rewrote a live filesystem.
# Check the status first, and print what was captured when it's wrong.
assert_fails_with()
{
    local pattern=$1 out rc=0
    shift

    # "|| rc=$?" is load-bearing here, not defensive: run_test runs under
    # `set -e`, and this helper exists to run commands that fail, so a bare
    # assignment would exit the shell on every single call.
    out=$("$@" 2>&1) || rc=$?
    if [[ $rc == 0 ]]; then
	echo "FAILED: '$*' succeeded; expected failure matching '$pattern'"
	print_output "$out"
	exit 1
    fi

    if ! grep -q -- "$pattern" <<<"$out"; then
	echo "FAILED: '$*' exited $rc, but '$pattern' missing from output"
	print_output "$out"
	exit 1
    fi
}

# Scan what the kernel logged during this test - everything after the marker
# run_tests() wrote to kmsg before calling us.
#
# If the marker isn't there, the ring buffer overflowed and evicted it. It is
# FIFO, so everything older than the marker went first: whatever is left is all
# this test's own output, and we scan the lot. The previous version required a
# marker and printed nothing without one, so an overflowing test was checked
# against an empty input and passed - the noisiest tests, the ones most likely
# to have tripped something, were exactly the ones that stopped being checked.
#
# Scanning everything is still best-effort, since a BUG early enough in the test
# would have been evicted too, so say so rather than let a quiet pass stand in
# for a clean one.
check_dmesg()
{
    ! dmesg |
	awk '
	    { line[NR] = $0 }
	    /========= TEST/ { last = NR }
	    END {
		if (!last)
		    print "ktest: dmesg ring buffer overflowed - the TEST marker is gone, so anything logged earlier in this test is lost and this check is best-effort" > "/dev/stderr"
		for (i = last + 1; i <= NR; i++)
		    print line[i]
	    }' |
	grep -E -q -e "kernel BUG at" \
	    -e "WARNING:" \
	    -e "\bBUG:" \
	    -e "Oops:" \
	    -e "possible recursive locking detected" \
	    -e "Internal error" \
	    -e "(INFO|ERR): suspicious RCU usage" \
	    -e "INFO: possible circular locking dependency detected" \
	    -e "general protection fault:" \
	    -e "BUG .* remaining" \
	    -e "UBSAN:"
}

# dmesg_mark <name>, dmesg_since <name>
#
# For a test that looks at what the kernel logged after some point: dmesg_mark
# writes a marker to the kernel log, dmesg_since prints what followed its last
# occurrence. Tests must not dmesg -C for this: the harness owns the buffer, and
# check_dmesg finds the start of the test by the TEST marker a clear deletes.
dmesg_mark()
{
    echo "ktest mark: $1" | to_kmsg
}

dmesg_since()
{
    dmesg |
	awk -v m="ktest mark: $1" '
	    { line[NR] = $0 }
	    index($0, m) { last = NR }
	    END {
		if (!last)
		    print "ktest: dmesg mark \"" m "\" is gone - ring buffer overflowed? printing everything" > "/dev/stderr"
		for (i = last + 1; i <= NR; i++)
		    print line[i]
	    }'
}

ktest_in_vm()
{
    [[ -e /dev/kmsg ]] && [[ -w /dev/kmsg ]]
}

to_kmsg()
{
    if ktest_in_vm; then
	cat > /dev/kmsg
    else
	cat
    fi
}

# ktest_skip <reason>
#
# Declare the current subtest not applicable here, and stop it: the runner
# reports NOTRUN rather than FAILED, and the run as a whole still succeeds.
#
# For a precondition the test cannot satisfy and that says nothing about the
# code under test - a kernel built without the feature, hardware that isn't
# there. NOT for "the thing I was testing didn't work". Dressing a failure as
# a skip is how a suite goes quietly green while the thing it guards rots, so
# the bar is: would a developer seeing this need to do something? Then it's a
# failure.
#
# The reason travels on the NOTRUN line, so it reaches the per-subtest status
# file that the dashboard shows - a skip whose reason you have to go digging
# in a log for is most of the way to no signal at all.
#
# Via a file because run_tests runs each subtest in a subshell, and an exit
# status can't carry a reason - or be told apart from a test that happened to
# exit with the same number.
ktest_skip()
{
    get_tmpdir

    echo "SKIPPING: $*"
    echo "$*" > "$ktest_tmp/ktest_skip"
    exit 1
}

run_test()
{
    local test_file=$(basename -s .ktest $0)
    local test_name=$1
    local test_fn=test_$test_name
    local out_base=${ktest_out:-/ktest-out}
    # where the supervisor writes this subtest's status and log: the CI names
    # it with the kernel and env too, and pulls only that
    local test_output=$out_base/out/${ktest_result_base:-$test_file}.${test_name//\//.}

    if [[ $(type -t $test_fn) != function ]]; then
	echo "test $test_name does not exist"
	exit 1
    fi

    mkdir -p $test_output
    export ktest_test_output=$test_output

    if ktest_in_vm; then
	echo "|/bin/cp --sparse=always /dev/stdin $test_output/core.%e.PID%p.SIG%s.TIME%t" > /proc/sys/kernel/core_pattern
    fi

    $test_fn

    if ktest_in_vm; then
	check_dmesg
	dmesg -C
    fi
}

# Only reaches jobs still parented under $1 - a job whose intermediate shell has
# exited was reparented away and is invisible here. Hence the fallback, not the
# mechanism.
kill_descendants()
{
    local p

    for p in $(pgrep -P "$1" 2>/dev/null || true); do
	kill_descendants "$p"
	kill -TERM "$p" 2>/dev/null || true
    done
}

# A command run when the subtest exits, however it exits: cleanup that an early
# exit, or a failed command under set -e, would otherwise skip - and that later
# subtests would fail on. Run last first, before the subtest's jobs are killed:
# cleanup may be what lets them finish.
ktest_defer()
{
    ktest_deferred+=("$*")
}

run_deferred()
{
    local i
    for ((i = ${#ktest_deferred[@]} - 1; i >= 0; i--)); do
	eval "${ktest_deferred[i]}" || true
    done
}

# Run one subtest so that nothing it started outlives it.
#
# A subtest runs in a subshell, so what it backgrounds - the antagonists,
# run_fio_randrw - is a child of THAT, not of the runner, and run_tests'
# `pkill -P $$` never reached them. They accumulated: three concurrent
# antagonist_sync loops by the sixth subtest of a single_device run. Later
# subtests then ran under more background load than earlier ones, so timings
# were confounded by position in the list.
#
# Reparenting erases the parent pointer, which is the only place "belongs to
# this subtest" was recorded - so no walk of the process tree is reliable.
# Cgroup membership is inherited at fork and survives the parent exiting, which
# is the property we need. The runner never joins, so cgroup.kill can't reach
# it. Needs v2 and >= 5.14; older kernels get the descendant walk, which covers
# every background job currently in the tree.
run_test_isolated()
{
    local name=$1
    local cg=/sys/fs/cgroup/ktest.$$.$name
    local ret=0

    mkdir "$cg" 2>/dev/null || cg=""

    # Which mechanism we got - the two are otherwise indistinguishable in the
    # log, so a failed mkdir would read as working isolation.
    if [[ -z ${ktest_isolation_reported:-} ]]; then
	ktest_isolation_reported=1
	if [[ -n $cg ]]; then
	    echo "test isolation: cgroup"
	else
	    echo "test isolation: descendant kill (no cgroup v2) - jobs that"
	    echo "outlive their parent shell will not be reaped"
	fi
    fi

    # Both armed: the trap is free, and covers us if joining the cgroup failed.
    (
	set -e
	if [[ -n $cg ]]; then
	    echo $BASHPID > "$cg/cgroup.procs" 2>/dev/null || true
	fi
	ktest_deferred=()
	trap 'run_deferred; kill_descendants $BASHPID' EXIT
	run_test "$name"
    )
    ret=$?

    if [[ -n $cg ]]; then
	echo 1 > "$cg/cgroup.kill" 2>/dev/null || true

	# cgroup.kill is asynchronous - rmdir gives EBUSY until it drains.
	local i
	for ((i = 0; i < 50; i++)); do
	    rmdir "$cg" 2>/dev/null && break
	    sleep 0.1
	done
    fi

    return $ret
}

# Hooks a test lib adds, run after each test with its name: what a mode
# reports per test - the stack tracer's worst stack, say.
[[ -v ktest_after_test_hooks ]] || ktest_after_test_hooks=()

run_tests()
{
    local tests_passed=()
    local tests_failed=()
    local tests_skipped=()

    # so ktest_skip's marker lands somewhere this shell can find it, and not
    # in a tmpdir the subshell made for itself
    get_tmpdir

    echo
    echo "Running tests $@"
    echo

    for i in $@; do
	echo "========= TEST   $i" | to_kmsg

	rm -f "$ktest_tmp/ktest_skip"

	local start=$(date '+%s')
	local ret=0
	run_test_isolated $i
	ret=$?
	local finish=$(date '+%s')

	pkill -P $$ >/dev/null || true

	local h
	for h in "${ktest_after_test_hooks[@]}"; do
	    "$h" "$i" || true
	done

	echo

	if [[ $ret = 0 ]]; then
	    echo "========= PASSED $i in $(($finish - $start))s" | to_kmsg
	    tests_passed+=($i)
	elif [[ -e $ktest_tmp/ktest_skip ]]; then
	    echo "========= NOTRUN $i in $(($finish - $start))s: $(cat $ktest_tmp/ktest_skip)" | to_kmsg
	    tests_skipped+=($i)
	else
	    echo "========= FAILED $i in $(($finish - $start))s" | to_kmsg
	    tests_failed+=($i)

	    # Try to clean up after a failed test so we can run the rest of
	    # the tests - unless failfast is enabled, or there was only one
	    # test to run:

	    $ktest_failfast  && break
	    [[ $# = 1 ]] && break

	    scratch_devs_release
	    scratch_dev_replug_all
	fi
    done

    echo
    echo "Passed: ${tests_passed[@]}"
    echo "Failed: ${tests_failed[@]}"
    if [[ ${#tests_skipped[@]} != 0 ]]; then
	echo "Skipped: ${tests_skipped[@]}"
    fi

    return ${#tests_failed[@]}
}

list_tests()
{
    declare -F|sed -ne '/ test_/ s/.*test_// p'
}

# must have at least one init function to avoid errors below:
init_noop()
{
    true
}

run_init_hooks()
{
    for h in `declare -F|grep -Eo '\<init_.*'`; do
	echo "hook $h"
	$h || return
    done
}

main()
{
    if [[ $# = 0 ]]; then
	exit 0
    fi

    local arg=$1
    shift

    case $arg in
	deps)
	    # Only when the test actually asked for an architecture. ktest_arch
	    # is an input to us, not something we decide: the harness doesn't
	    # export it, so we default it from uname -m like any other invocation
	    # and would otherwise echo that default back - which the caller evals
	    # over its own value, silently beating -a on the command line.
	    if $ktest_arch_set; then
		echo "ktest_arch=$ktest_arch"
	    fi
	    echo "ktest_compiler=$ktest_compiler"
	    echo "ktest_cpus=$ktest_cpus"
	    echo "ktest_mem=$((ktest_mem * ktest_mem_multiplier))"
	    echo "ktest_timeout=$((ktest_timeout * ktest_timeout_multiplier))"
	    echo "ktest_kernel_append=(${ktest_kernel_append[@]})"
	    echo "ktest_kernel_make_append=(${ktest_kernel_make_append[@]})"
	    echo "ktest_storage_bus=$ktest_storage_bus"
	    echo "ktest_images=(${ktest_images[@]})"
	    echo "ktest_rw_images=(${ktest_rw_images[@]})"
	    echo "ktest_scratch_dev_sizes=(${ktest_scratch_dev_sizes[@]})"
	    echo "ktest_make_install=(${ktest_make_install[@]})"
	    echo "ktest_kernel_config_require=(${ktest_kernel_config_require[@]})"
	    echo "ktest_kernel_config_require_soft=(${ktest_kernel_config_require_soft[@]})"
	    echo "ktest_qemu_append=(${ktest_qemu_append[@]})"
	    echo "ktest_qemu_prepend=(${ktest_qemu_prepend[@]})"
	    echo "ktest_allow_taint=$ktest_allow_taint"
	    echo "ktest_tests_unknown=$ktest_tests_unknown"
	    echo "ktest_kconfig_base=$ktest_kconfig_base"
	    echo "ktest_no_kbuild=$ktest_no_kbuild"
	    echo "ktest_no_vm=$ktest_no_vm"
	    echo "ktest_kbuild_target=$ktest_kbuild_target"
	    ;;
	init)
	    create_ktest_user
	    run_init_hooks
	    ;;
	list-tests)
	    list_tests
	    ;;
	run-tests)
	    run_tests "$@"
	    ;;
	*)
	    usage
	    exit 1
	    ;;
    esac
}
