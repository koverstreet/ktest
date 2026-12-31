#!/bin/usr/env bash

. "$ktest_dir/lib/util.sh"
. "$ktest_dir/lib/parse-test.sh"

ktest_root_image=""	# virtual machine root filesystem
                        #       set with: -i <path>
                        #       defaults: /var/lib/ktest/root
                        #       auto-override: $HOME/.ktest/root
ktest_kernel_source="."	# dir of kernel source
			#       build-test-kernel: -k <dir>, defaults to cwd
ktest_kernel_build=
ktest_out="./ktest-out"	# dir for test output (logs, code coverage, etc.)

ktest_priority=0	# hint for how long test should run
ktest_interactive=false	# if set to true, timeout is ignored completely
                        #       sets with: -I
ktest_incremental=false	# incremental module build, as -I's, but the run
                        # ends as a non-interactive one does
                        #       sets with: -B
ktest_exit_on_success=0	# if true, exit on success, not failure or timeout
ktest_failfast=false
ktest_loop=false
ktest_verbose=false	# if false, append quiet to kernel commad line
ktest_crashdump=false
ktest_kgdb=false
ktest_ssh_port=0
ktest_networking=user
ktest_dio=off
ktest_nice=0
ktest_no_kbuild=false
ktest_no_vm=false

# config files:
[[ -f $ktest_dir/ktestrc ]]	&& . "$ktest_dir/ktestrc"
[[ -f /etc/ktestrc ]]		&& . /etc/ktestrc
[[ -f $HOME/.ktestrc ]]		&& . "$HOME/.ktestrc"

# defaults:
[[ -f $HOME/.ktestrc ]]		&& . "$HOME/.ktestrc"

# args:

ktest_args="a:k:o:p:T:IBSFLvxn:N:"
parse_ktest_arg()
{
    local arg=$1

    case $arg in
	a)
	    ktest_arch=$OPTARG
	    ;;
	k)
	    ktest_kernel_name=$OPTARG
	    ;;
	o)
	    ktest_out=$OPTARG
	    ;;
	p)
	    ktest_priority=$OPTARG
	    ;;
	T)
	    # Caller-managed VM working dir (scratch devices, sockets,
	    # env files). Lets the daemon clean up reliably when bash's
	    # EXIT trap doesn't fire (e.g. SIGKILL). Absolutize so the
	    # ln -s "$ktest_tmp" "$ktest_out/vm" symlink resolves the
	    # same way no matter where the caller's CWD is.
	    mkdir -p "$OPTARG"
	    ktest_tmp=$(cd "$OPTARG" && pwd)
	    ;;
	I)
	    ktest_interactive=true
	    ;;
	B)
	    ktest_incremental=true
	    ;;
	S)
	    ktest_exit_on_success=1
	    ;;
	F)
	    ktest_failfast=true
	    ;;
	L)
	    ktest_loop=true
	    ;;
	v)
	    ktest_verbose=true
	    ;;
	x)
	    set -x
	    ;;
	n)
	    ktest_networking=$OPTARG
	    ;;
	N)
	    ktest_nice=$OPTARG
	    ;;
    esac
}

parse_args_post()
{
    parse_arch "$ktest_arch"

    mkdir -p "$ktest_out"
    ktest_out=$(readlink -f "$ktest_out")
    if [[ -n ${ktest_kernel_name:-} ]]; then
	ktest_kernel_binary=$(resolve_kernel_name "$ktest_kernel_name") || exit 1
    fi

    if $ktest_interactive; then
	ktest_kgdb=true
    else
	ktest_crashdump=true
    fi

    if [[ $ktest_nice != 0 ]]; then
	renice  --priority $ktest_nice $$ >/dev/null
    fi
}

ktest_usage_opts()
{
    echo "      -a <arch>       architecture"
    echo "      -k <name|path>  pre-built kernel to boot, by name or path"
    echo "                       name: <distro>/<release>[/<arch>] resolved under"
    echo "                       \$HOME/.ktest/kernels or /var/lib/ktest/kernels"
    echo "                       path: a directory containing vmlinuz (+ optional initramfs)"
    echo "      -o <dir>        output directory; defaults to ./ktest-out"
    echo "      -T <dir>        VM working dir (scratch devices, sockets);"
    echo "                       caller-managed if set, mktemp'd otherwise"
    echo "      -n (user|vde)   Networking type to use"
    echo "      -x              bash debug statements"
    echo "      -h              display this help and exit"
}

# Resolve `<distro>/<release>` or `<distro>/<release>/<arch>` into a kernel-pkg
# directory under $HOME/.ktest/kernels (preferred) or /var/lib/ktest/kernels
# (system-wide). A literal path (starting with / or .) is passed through.
resolve_kernel_name()
{
    local name="$1"

    case "$name" in
	/*|.*)
	    echo "$name"
	    return 0
	    ;;
    esac

    local kernels_root="" candidate
    for candidate in "$HOME/.ktest/kernels" "/var/lib/ktest/kernels"; do
	if [[ -d $candidate ]]; then
	    kernels_root="$candidate"
	    break
	fi
    done

    if [[ -z $kernels_root ]]; then
	echo "no kernel store at \$HOME/.ktest/kernels or /var/lib/ktest/kernels;" >&2
	echo "run distro-kernel-fetch to populate one" >&2
	return 1
    fi

    local distro release arch
    IFS=/ read -r distro release arch <<< "$name"

    if [[ -z $release ]]; then
	echo "kernel name '$name' must be <distro>/<release>[/<arch>]" >&2
	return 1
    fi

    if [[ -z $arch ]]; then
	# Default to this host's arch. ktest_arch / DEBIAN_ARCH are
	# both set by common.sh (via parse_arch). Debian-family distros
	# use Debian-style arch names in their package metadata, and
	# distro-kernel-fetch preserves those in the on-disk layout;
	# everyone else uses Linux-userspace names (ktest_arch).
	case "$distro" in
	    debian|ubuntu)  arch="$DEBIAN_ARCH" ;;
	    *)              arch="$ktest_arch" ;;
	esac
    fi

    local source_dir="$kernels_root/$distro/$release/$arch"
    if [[ ! -d $source_dir ]]; then
	echo "no kernel-pkg at $source_dir" >&2
	echo "available:" >&2
	find "$kernels_root" -maxdepth 3 -mindepth 3 -type d 2>/dev/null \
	    | sed "s|^$kernels_root/||" | sort | sed 's|^|  |' >&2
	return 1
    fi

    local versions=() v
    for v in "$source_dir"/*/; do
	[[ -d $v ]] && versions+=("${v%/}")
    done

    if (( ${#versions[@]} == 0 )); then
	echo "no kernel versions under $source_dir" >&2
	return 1
    fi

    # Multiple versions on disk is fine — pick the highest by version
    # sort. Stale entries from a previous build target are left in
    # place (so older kernels remain available for explicit selection)
    # but the implicit resolve always returns the newest.
    printf '%s\n' "${versions[@]}" | sort -V | tail -1
}

ktest_usage_run_opts()
{
    echo "      -p <num>        hint for test duration (higher is longer, default is 0)"
    echo "      -I              interactive mode - don't shut down VM automatically"
    echo "      -B              incremental module build, as -I's; the VM shuts down as usual"
    echo "      -S              exit on test success"
    echo "      -F              failfast - stop after first test failure"
    echo "      -L              run all tests in infinite loop until failure"
    echo "      -v              verbose mode"
    echo "      -N <val>        Nice value for kernel build and VM"
}

ktest_usage_cmds()
{
    echo "  boot                Boot a VM without running anything"
    echo "  run <test>          Run a kernel test"
    echo "  ssh                 Login as root"
    echo "  gdb                 Connect to qemu's gdb interface"
    echo "  kgdb                Connect to kgdb"
    echo "  mon                 Connect to qemu monitor"
    echo "  sysrq <key>         Send magic sysrq key via monitor"
    echo "  screendump [file]   Capture the VM's screen (works headless)"
}

ktest_usage_post()
{
    echo "For kgdb to be enabled, either -I or -S must be specified"
}

# Re-exec the whole run under the supervisor, which reads our output a line at
# a time, enforces the watchdog the guest sets with set_watchdog (WATCHDOG
# lines) and records per-subtest status/log/duration under $ktest_out/out.
#
# Called from an entry point's run command rather than from start_vm, because
# what wants supervising is the whole job, not qemu. build-test-kernel compiles
# the kernel before it ever reaches start_vm, and the CI's supervisor around
# build-test-kernel is the only thing bounding that build - ci-daemon has no
# job timeout of its own. A supervisor started inside start_vm could not see
# it, and would merely nest a second one inside the CI's.
#
# Placement is pinned on both sides: after option parsing, because -o sets
# $ktest_out and that is where the supervisor writes; and after
# parse_test_deps, because $ktest_timeout does not exist until the test's deps
# have been eval'd.
#
# KTEST_SUPERVISOR is set by a supervisor for its child, so a job the CI has
# already wrapped does not get a second one nested inside it.
ktest_supervise_self()
{
    [[ -n ${KTEST_SUPERVISOR:-} ]] && return 0

    local supervisor="$ktest_dir/lib/supervisor"

    # Every run, not only when it's missing: make is a no-op when the binary
    # is current, and a binary older than supervisor.c is a fix not running
    make -s -C "$ktest_dir/lib" supervisor ||
	echo "rebuilding $supervisor failed; it may be out of date" >&2
    if [[ ! -x $supervisor ]]; then
	echo "$supervisor missing and could not be built" >&2
	echo "TEST FAILED"
	exit 1
    fi

    local base=$(basename -s .ktest "$ktest_test")
    local cmd=("$supervisor"
	       -b "$base"
	       -o "$ktest_out/out"
	       -f "$base.$(hostname).$(date -Iseconds).log")

    # No -T and no -S/-F when interactive: the timeout is not advisory, the
    # alarm handler SIGTERMs and then SIGKILLs whether or not -F is set, so -T
    # would shoot a debugging session in the head at $ktest_timeout. That is
    # what ktest_interactive's "timeout is ignored completely" means.
    if ! $ktest_interactive; then
	cmd+=(-T "$ktest_timeout")

	if [[ $ktest_exit_on_success = 1 ]]; then
	    cmd+=(-S)
	else
	    cmd+=(-S -F)
	fi
    fi

    exec "${cmd[@]}" -- "$0" "${ktest_argv[@]}"
}

# subcommands:

ktest_run()
{
    if [[ $# = 0 ]]; then
	echo "$0: missing test"
	usage
	exit 1
    fi

    ktest_test=$1
    shift
    ktest_testargs="$@"

    parse_test_deps "$ktest_test"

    start_vm
}

ktest_boot()
{
    ktest_interactive=true
    ktest_kgdb=true

    ktest_run "$ktest_dir/boot.ktest" "$@"
}

ktest_ssh()
{
    local ssh_cmd=(ssh -t -F /dev/null					\
	    -o CheckHostIP=no						\
	    -o StrictHostKeyChecking=no					\
	    -o UserKnownHostsFile=/dev/null				\
	    -o NoHostAuthenticationForLocalhost=yes			\
	    -o ServerAliveInterval=2					\
	    -o ControlMaster=no						\
	    -o IdentitiesOnly=yes					\
	)

    if [[ -f $ktest_out/vm/ssh_port ]]; then
	ktest_ssh_port=$(<$ktest_out/vm/ssh_port)
	ssh_cmd+=(-p $ktest_ssh_port)
    elif [[ -d $ktest_out/vm/net ]]; then
	sock=$ktest_out/vm/net
	ip="10.0.2.2"

	checkdep /usr/include/lwipv6.h liblwipv6-dev
	make -C "$ktest_dir/lib" lwip-connect

	ssh_cmd+=(-o ProxyCommand="$ktest_dir/lib/lwip-connect $sock $ip 22")
    else
	echo "No networking found"
	exit 1
    fi

    exec "${ssh_cmd[@]}" root@localhost "$@"
}

# Resolve the kernel for the gdb/kgdb commands. -k sets it explicitly; with
# no -k, fall back to the kernel the running VM booted with — start_vm records
# it as $ktest_out/kernel, so `gdb`/`kgdb` work against a live VM started by
# either ktest or build-test-kernel.
resolve_kernel_binary()
{
    if [[ -n $ktest_kernel_binary ]]; then
	return
    fi
    if [[ -e $ktest_out/kernel ]]; then
	ktest_kernel_binary=$(readlink -f "$ktest_out/kernel")
    else
	echo "no -k given and no running VM to infer the kernel from"
	exit 1
    fi
}

ktest_gdb()
{
    resolve_kernel_binary

    exec gdb -ex "set remote interrupt-on-connect"			\
	     -ex "target remote | socat UNIX-CONNECT:$ktest_out/vm/gdb -"\
	     "$ktest_kernel_binary/vmlinux"
}

ktest_kgdb()
{
    resolve_kernel_binary

    local gdb_args=(-ex "set remote interrupt-on-connect")
    gdb_args+=(-iex "set auto-load safe-path /")

    # Auto-load kernel gdb helpers (lx-symbols et al) if the kernel was
    # built with CONFIG_GDB_SCRIPTS=y.
    if [[ -f $ktest_kernel_binary/vmlinux-gdb.py ]]; then
	gdb_args+=(-ex "source $ktest_kernel_binary/vmlinux-gdb.py")
    fi

    gdb_args+=(-ex "target remote | socat UNIX-CONNECT:$ktest_out/vm/kgdb -")

    # Load module symbols. lx-symbols walks /sys/module in the running
    # kernel and add-symbol-file's each loaded module from the given
    # search paths. In-tree modules live under the kernel-store entry;
    # DKMS modules (built inside the VM at test time) land in
    # $ktest_out via the test's --installtree redirection.
    local search_paths=()
    [[ -d $ktest_kernel_binary/lib/modules ]] && search_paths+=("$ktest_kernel_binary/lib/modules")
    search_paths+=("$ktest_out")
    gdb_args+=(-ex "lx-symbols ${search_paths[*]}")

    ktest_sysrq g

    exec gdb "${gdb_args[@]}" "$ktest_kernel_binary/vmlinux"
}

ktest_mon()
{
    exec socat UNIX-CONNECT:"$ktest_out/vm/on" STDIO
    exec nc "$ktest_out/vm/mon"
}

ktest_sysrq()
{
    local key=$1

    echo sendkey alt-sysrq-$key | socat - "UNIX-CONNECT:$ktest_out/vm/mon"
}

# What is on the VM's screen, as an image, from here.
#
# qemu renders the display whether or not anyone is looking at it, so this works
# on a headless run - which is what makes "does the boot splash look right" a
# question with an answer, rather than one that needs a person in front of a gtk
# window at the right moment. The monitor writes PPM; converted to PNG when
# something here can, because very little else reads PPM.
ktest_screendump()
{
    local out=${1:-$ktest_out/screen.png}
    local ppm=${out%.png}.ppm

    echo "screendump $ppm" | socat - "UNIX-CONNECT:$ktest_out/vm/mon" > /dev/null

    if [[ $out != "$ppm" ]] && command -v ffmpeg > /dev/null; then
	ffmpeg -y -loglevel error -i "$ppm" "$out" && rm -f "$ppm"
    else
	out=$ppm
    fi

    echo "$out"
}

save_env()
{
    set |grep -v "^PATH=" > "$ktest_out/vm/env_tmp"
    readonly_variables="$(readonly | cut -d= -f1 | cut -d' ' -f3)"
    for variable in ${readonly_variables}
    do
	grep -v "${variable}" "$ktest_out/vm/env_tmp" > "$ktest_out/vm/env"
	cp "$ktest_out/vm/env" "$ktest_out/vm/env_tmp"
    done
    sed -i "s/^ ;$//g" "$ktest_out/vm/env"
    rm -rf "$ktest_out/vm/env_tmp"
}

get_unused_port()
{
    # This probably shouldn't be needed, but I was unable to determine which
    # part of the pipeline was returning an error:
    set +o pipefail
    comm -23 --nocheck-order \
	<(seq 10000 65535) \
	<(ss -tan | awk '{print $4}' | cut -d':' -f2 | grep '[0-9]\{1,5\}' | sort -n | uniq) \
	| shuf | head -n1
}

start_vm()
{
    if [[ $(id -u) = 0 ]]; then
	echo "$0: refusing to start qemu as root" >&2
	exit 1
    fi

    log_verbose "ktest_arch=$ktest_arch"

    checkdep socat
    checkdep $QEMU_BIN $QEMU_PACKAGE
    # Debian and Arch install virtiofsd off $PATH, in /usr/libexec and /usr/lib.
    local virtiofsd_path=$PATH:/usr/libexec:/usr/lib virtiofsd
    PATH=$virtiofsd_path checkdep virtiofsd
    virtiofsd=$(PATH=$virtiofsd_path command -v virtiofsd)
    check_root_image_exists

    if [[ -z $ktest_kernel_binary ]]; then
	echo "Required parameter -k missing: kernel"
	exit 1
    fi

    if [[ ! -f $ktest_root_image ]]; then
	echo "VM root filesystem not found, use vm_create_image to create one"
	exit 1
    fi

    # upper case vars aren't exported to vm:
    local home=$HOME

    get_tmpdir

    rm -f "$ktest_out/core.*"
    rm -f "$ktest_out/vmcore"
    rm -f "$ktest_out/vm"
    ln -s "$ktest_tmp" "$ktest_out/vm"

    # Record the kernel this VM booted with, so `ktest kgdb`/`gdb` (and the
    # same commands under build-test-kernel) can find it without -k.
    ln -sfn "$(readlink -f "$ktest_kernel_binary")" "$ktest_out/kernel"

    local kernelargs=()

    # Always virtio-blk, whatever bus the scratch devices asked for: see
    # qemu_disk(). virtio-blk names come from PCI enumeration, which is
    # deterministic, so the root disk is /dev/vda every time.
    ktest_root_dev="/dev/vda"

    kernelargs+=(root=$ktest_root_dev rw log_buf_len=8M)
    kernelargs+=(mitigations=off)
    kernelargs+=("ktest.dir=$ktest_dir")
    kernelargs+=(ktest.env=$(readlink -f "$ktest_out/vm/env"))

    # Distro kernels register hvc0 (virtio_console) as a module rather than
    # =y, so the kernel has no console at early boot unless we point it at
    # the right one explicitly. Built-from-source ktest kernels have it =y
    # and pick it automatically, so we only inject this for -k <name> mode.
    #
    # They also have CONFIG_PRINTK_TIME=y: the test markers go through
    # /dev/kmsg, so they'd come out as "[   25.18] ========= TEST ..." and
    # the supervisor, which matches them at the start of the line, would
    # never see a test start or finish.
    if [[ -n ${ktest_kernel_name:-} ]]; then
	kernelargs+=(console=hvc0 printk.time=0)
    fi
    $ktest_kgdb		&& kernelargs+=(kgdboc=ttyS0,115200 nokaslr)
    $ktest_verbose	|| kernelargs+=(quiet systemd.show_status=0 systemd.log-target=null)
    $ktest_crashdump	&& kernelargs+=(crashkernel=128M)

    kernelargs+=("${ktest_kernel_append[@]}")

    # KTEST_GUI=1 to look at something a person is meant to look at - the
    # plymouth splash. Ad-hoc, not a feature: the alternative is doing it by
    # hand on a laptop with real reboots.
    #
    # The console does not ride -nographic here - it is the explicit virtconsole
    # on stdio below - so this only turns the display on. -vga std rather than
    # virtio-gpu because bochs-drm gives both a framebuffer and a real vt, which
    # is what plymouth draws on.
    local qemu_cmd=("$QEMU_BIN" -nodefaults)
    if [[ -n ${KTEST_GUI:-} ]]; then
	echo "KTEST_GUI set: qemu gets a display (-display gtk -vga std)"
	qemu_cmd+=(-display gtk -vga std)
    else
	# Said out loud because forgetting the variable and the variable not
	# working look identical from outside - both are "no window".
	echo "KTEST_GUI unset: qemu is headless (-nographic)"
	qemu_cmd+=(-nographic)
    fi

    case $ktest_arch in
	x86|x86_64)
	    qemu_cmd+=(-machine type=q35,accel=kvm,nvdimm=on)

	    # The firmware sizes the 64 bit PCI hole from the CPU's physical
	    # address width - 48 bits with -cpu host, which puts modern virtio
	    # BARs at 14TB. A 32 bit guest can't reach that, and virtio-fs has
	    # no legacy interface to fall back to, so /host doesn't mount and
	    # the VM drops to an emergency shell. Cap the guest at PAE's 36
	    # bits (see X86_PAE in kconfig.sh); the empty hole is what makes
	    # that fit, since a 32G hole above the 56G RAM window would not.
	    if [[ $ktest_arch = x86 ]]; then
		qemu_cmd+=(-cpu host,host-phys-bits=off,phys-bits=36
			   -global q35-pcihost.pci-hole64-size=0)
	    else
		qemu_cmd+=(-cpu host)
	    fi
	    ;;
	aarch64)
	    qemu_cmd+=(-cpu host -machine type=virt,gic-version=max,accel=kvm)
	    ;;
	mips)
	    qemu_cmd+=(-cpu 24Kf -machine malta)
	    ktest_cpus=1
	    ;;
	mips64)
	    qemu_cmd+=(-cpu MIPS64R2-generic -machine malta)
	    ;;
    esac

    local maxmem=$(awk '/MemTotal/ {printf "%dG\n", $2/1024/1024}' /proc/meminfo 2>/dev/null) || maxmem="1T"

    qemu_cmd+=(								\
	-m		"$ktest_mem,slots=8,maxmem=$maxmem"		\
	-device pcie-root-port,id=pci.1,bus=pcie.0,slot=1,chassis=1	\
	-device pcie-pci-bridge,id=pci.2,bus=pci.1			\
	-smp		"$ktest_cpus"					\
	-kernel		"$ktest_kernel_binary/vmlinuz"			\
	-append		"$(join_by " " ${kernelargs[@]})"		\
	-device		virtio-serial					\
	-chardev	stdio,id=console				\
	-device		virtconsole,chardev=console			\
	-serial		"unix:$ktest_out/vm/kgdb,server,nowait"		\
	-monitor	"unix:$ktest_out/vm/mon,server,nowait"		\
	-gdb		"unix:$ktest_out/vm/gdb,server,nowait"		\
	-device		virtio-rng-pci					\
    )

    # Host filesystem passthrough: virtiofsd (a userspace daemon) exports the
    # host's / over a vhost-user socket; the guest mounts it as virtiofs at
    # /host (see lib/fstab). vhost-user requires the guest's RAM to live in
    # shared memory so the daemon can map the virtqueues, hence the memfd
    # backend + single NUMA node. virtiofsd is started just before qemu below.
    qemu_cmd+=(								\
	-object		memory-backend-memfd,id=mem,size=${ktest_mem}M,share=on	\
	-numa		node,memdev=mem					\
	-chardev	socket,id=virtiofs,path=$ktest_out/vm/virtiofsd.sock	\
	-device		vhost-user-fs-pci,chardev=virtiofs,tag=host	\
    )

    # virtiofs does not cross submounts, so anything on its own filesystem is
    # an empty directory under /host. On a nix host /nix/store is exactly that
    # — a separate mount — which makes every store path invisible to the guest.
    # Export it separately when it exists, and mount it in the guest at the
    # same absolute path: store paths are self-referential, so a store tree
    # relocated under /host would have every internal reference dangle.
    if [[ -d /nix/store ]]; then
	qemu_cmd+=(							\
	    -chardev	socket,id=virtiofs-nix,path=$ktest_out/vm/virtiofsd-nix.sock \
	    -device	vhost-user-fs-pci,chardev=virtiofs-nix,tag=nix	\
	)
    fi

    if [[ -f $ktest_kernel_binary/initramfs ]]; then
	qemu_cmd+=(-initrd 	"$ktest_kernel_binary/initramfs")
    fi

    case $ktest_networking in
	user)
	    ktest_ssh_port=$(get_unused_port)
	    echo $ktest_ssh_port > "$ktest_out/vm/ssh_port"

	    qemu_cmd+=( \
		-nic    user,model=virtio,hostfwd=tcp:127.0.0.1:$ktest_ssh_port-:22	\
	    )
	    ;;
	vde)
	    local net="$ktest_out/vm/net"

	    checkdep vde_switch	vde2

	    [[ ! -p "$ktest_out/vm/vde_input" ]] && mkfifo "$ktest_out/vm/vde_input"
	    tail -f "$ktest_out/vm/vde_input" |vde_switch -sock "$net" >& /dev/null &

	    while [[ ! -e "$net" ]]; do
		sleep 0.1
	    done
	    slirpvde --sock "$net" --dhcp=10.0.2.2 --host 10.0.2.1/24 >& /dev/null &
	    qemu_cmd+=( \
		-net		nic,model=virtio,macaddr=de:ad:be:ef:00:00	\
		-net		vde,sock="$ktest_out/vm/net"			\
	    )
	    ;;
	*)
	    echo "Invalid networking type $ktest_networking"
	    exit 1
    esac

    case $ktest_storage_bus in
	virtio-blk)
	    ;;
	*)
	    qemu_cmd+=(-device $ktest_storage_bus,id=hba)
	    ;;
    esac

    local disknr=0

    # The -drive and -device arguments for each disk, in disk number order.
    # save_env hands these to the guest, so a test that hot-unplugs a disk
    # can put the same one back without keeping copies of the specs that then
    # have to stay in step with this function.
    #
    # Both are needed, because device_del takes the drive with it: the qdev
    # property release runs blockdev_auto_del(), so putting a disk back means
    # drive_add and then device_add. See prelude.sh scratch_dev_plug().
    #
    # Strings and not arrays: save_env goes out through the environment,
    # which bash arrays can't cross (see prelude.sh). Newline-separated
    # because a drive spec has a file path in it, which can contain spaces.
    ktest_qemu_devices=""
    ktest_qemu_drives=""

    qemu_disk()
    {
	local dev
	local drive="if=none,format=raw,id=disk$disknr,$1"

	# The root disk is virtio-blk on every bus, and root= names /dev/vda.
	#
	# Not a preference: sd letters are handed out in probe-completion
	# order, not target order, and every scsi-hd here shares one HBA. With
	# a 16G root image and one 4G scratch device, /dev/sda was the SCRATCH
	# disk on 5 of 20 boots (measured, qemu 11.0.1) - and those boots die
	# with "Unable to mount root fs on /dev/sda", because it is blank.
	#
	# That is the "virtio-scsi randomly returns zeroes reading the root
	# superblock" fault this tree has worked around for years by defaulting
	# to virtio-blk. The read was always correct; the name was wrong.
	#
	# Root is never unplugged, so it gains nothing from the hotpluggable
	# bus, and virtio-blk names follow PCI enumeration, which is stable.
	local bus=$ktest_storage_bus
	(( disknr == 0 )) && bus=root

	case $bus in
	    root)
		dev=virtio-blk-pci,drive=disk0,id=dev0
		;;
	    ahci|piix4-ide)
		# One port per disk, and the root disk isn't on this
		# controller any more - so count from the first non-root disk,
		# or an AHCI's six ports would only hold five.
		dev=ide-hd,bus=hba.$((disknr - 1)),drive=disk$disknr,id=dev$disknr
		;;
	    virtio-blk)
		# Everything past the root disk goes behind a PCIe-to-PCI
		# bridge, because qemu refuses to hotplug on the root complex
		# ("Bus 'pcie.0' does not support hotplugging") and a test that
		# takes a disk away needs somewhere it can be taken from. The
		# guest side is acpiphp, which registers the bridge's slots.
		#
		# A PCI bus holds 31 devices, so allocate another bridge (and
		# a root port to hang it off) every 31 disks. That replaces
		# the old disknr<20 split, which put the overflow on a single
		# fixed bridge and left the rest unpluggable.
		local br=$(( (disknr - 1) / 31 ))

		if (( (disknr - 1) % 31 == 0 )); then
		    qemu_cmd+=(-device pcie-root-port,id=rp.blk$br,bus=pcie.0,slot=$((8 + br)),chassis=$((8 + br)))
		    qemu_cmd+=(-device pcie-pci-bridge,id=pci.blk$br,bus=rp.blk$br)
		fi

		# Place it explicitly, and count from 1: a pcie-pci-bridge is a
		# standard hotplug controller, and SHPC reserves slot 0. Left to
		# qemu the first disk on each bridge auto-assigns to devfn 0 and
		# the VM refuses to start - "Unsupported PCI slot 0 for standard
		# hotplug controller. Valid slots are between 1 and 31."
		#
		# In hex, because qemu parses addr with sscanf("%x"): addr=10
		# would silently be slot 16, and by disk 22 the slot numbers run
		# off the end of the bus and it stops booting again.
		local slot=$(printf '0x%x' $(( (disknr - 1) % 31 + 1 )))

		dev=virtio-blk-pci,drive=disk$disknr,bus=pci.blk$br,addr=$slot,id=dev$disknr
		;;
	    *)
		dev=scsi-hd,bus=hba.0,drive=disk$disknr,id=dev$disknr
		;;
	esac

	qemu_cmd+=(-drive "$drive")
	qemu_cmd+=(-device "$dev")

	ktest_qemu_drives+="${ktest_qemu_drives:+$'\n'}$drive"
	ktest_qemu_devices+="${ktest_qemu_devices:+$'\n'}$dev"

	disknr=$((disknr + 1))
    }

    qemu_pmem()
    {
	local dev=nvdimm,memdev=mem$disknr,id=nv$disknr,label-size=2M

	qemu_cmd+=(-object memory-backend-file,id=mem$disknr,share,"$1",align=128M)
	qemu_cmd+=(-device "$dev")

	# no -drive, but the empty field keeps both lists indexed by disk number
	ktest_qemu_drives+="${ktest_qemu_drives:+$'\n'}"
	ktest_qemu_devices+="${ktest_qemu_devices:+$'\n'}$dev"

	disknr=$((disknr + 1))
    }

    qemu_disk file="$ktest_root_image",snapshot=on

    for file in "${ktest_images[@]}"; do
	qemu_disk file="$file",snapshot=on,cache.no-flush=on,cache.direct=$ktest_dio
    done

    for file in "${ktest_rw_images[@]}"; do
	qemu_disk file="$file",cache.no-flush=on,cache.direct=$ktest_dio
    done

    # Disk number of the first scratch device, for the guest: it knows
    # scratch devices by index, qemu knows them by position in the order
    # above, and this is the offset between the two. See prelude.sh
    # scratch_dev_unplug().
    ktest_scratch_dev_base=$disknr

    # Scratch files are reused across runs and truncate -s preserves
    # existing content: stale signatures from a previous test (mdraid,
    # LVM) get auto-assembled by the guest's udev at boot, which takes an
    # exclusive claim on the device - the next test's O_EXCL open then
    # fails with EBUSY. Truncate to zero first so every run gets an
    # empty sparse file.
    for size in "${ktest_scratch_dev_sizes[@]}"; do
	local file="$ktest_out/vm/dev-$disknr"

	truncate -s 0 "$file"
	truncate -s "$size" "$file"

	qemu_disk file="$file",cache=unsafe
    done

    for size in "${ktest_scratch_slowdevs[@]}"; do
	local file="$ktest_out/vm/dev-$disknr"

	truncate -s 0 "$file"
	truncate -s "$size" "$file"

	# slow device, 300 kiops and 100MB/s
	qemu_disk file="$file",iops=300,bps=$((100*1024**2))
    done

    for size in "${ktest_pmem_devs[@]}"; do
	local file="$ktest_out/vm/dev-$disknr"

	truncate -s 0 "$file"
	fallocate -l "$size" "$file"
	qemu_pmem mem-path="$file",size=$size
    done

    [ "$(ulimit)" == "unlimited" ] || ulimit -n 65535
    qemu_cmd+=("${ktest_qemu_append[@]}")
    qemu_cmd=("${ktest_qemu_prepend[@]}" "${qemu_cmd[@]}")

    set +o errexit
    save_env

    # Start virtiofsd and wait for it to listen before qemu connects. We kill
    # it explicitly after qemu exits (fast path); as a backstop it's a
    # background job, so ktest_exit's `kill -9 $(jobs -rp)` reaps it on any
    # trapped exit (signal/error). Only an untrappable SIGKILL/OOM of this
    # shell leaks it — the same window the foreground qemu child also leaks in.
    #
    # qemu runs unprivileged (start_vm refuses root), so virtiofsd does too:
    # --sandbox none needs no namespace or root, and translating guest root to
    # the invoking user means guest-root file ops on /host need no CAP_CHOWN.
    # This mirrors 9p security_model=none, which also ran as the unprivileged
    # user. The only cost is no file handles (more fds — ulimit is raised below).
    local virtiofsd_pids=()

    # $1: socket basename, $2: directory to export
    start_virtiofsd()
    {
	local sock="$ktest_out/vm/$1" dir=$2 pid

	rm -f "$sock"
	"$virtiofsd"	--socket-path="$sock"				\
			--shared-dir "$dir" --sandbox none		\
			--translate-uid map:0:$(id -u):1		\
			--translate-gid map:0:$(id -g):1		\
			>& "$sock.log" &
	pid=$!
	while [[ ! -S "$sock" ]]; do
	    if ! kill -0 $pid 2>/dev/null; then
		echo "virtiofsd for $dir failed to start:" >&2
		cat "$sock.log" >&2
		exit 1
	    fi
	    sleep 0.1
	done
	virtiofsd_pids+=($pid)
    }

    start_virtiofsd virtiofsd.sock /
    # Paired with the -device above; both are conditional on the same test.
    [[ -d /nix/store ]] && start_virtiofsd virtiofsd-nix.sock /nix/store

    # Volunteer the VM as the OOM killer's first choice. A test VM is the most
    # disposable thing on a build machine - killing one costs a retry, whereas
    # the alternatives cost a broken CI job or a broken host. On farm1
    # 2026-07-30 a burst of 12G VMs drove the box into global OOM and the
    # kernel took a package build's cc1, plus a login session's systemd and
    # (sd-pam), while the VMs themselves sat at oom_score_adj 0 - the session
    # plumbing was more killable than the thing eating the memory.
    #
    # Raising oom_score_adj needs no privilege (only lowering does), so this
    # works unprivileged; the subshell keeps it off ktest's own process, and
    # exec means qemu keeps the same pid so the caller still sees its status.
    # What we actually asked for. A guest that dies before userspace - no root
    # device, a bus that wasn't created - is diagnosed from the command line
    # and nothing else, and the tmpdir holding it is gone by the time anyone
    # reads the log.
    log_verbose "qemu: ${qemu_cmd[*]}"

    ( echo 800 > /proc/self/oom_score_adj 2>/dev/null; exec "${qemu_cmd[@]}" )

    kill "${virtiofsd_pids[@]}" 2>/dev/null
}

map_clang_version() {
    case "$ktest_compiler" in
        clang) echo "1" ;;
        clang-[0-9]*) echo "-${ktest_compiler#clang-}" ;;
        *) echo "" ;;
    esac
}

do_make()
{
    if [[ -n $CROSS_COMPILE ]]; then
	export ARCH="$KERNEL_ARCH"
	export CROSS_COMPILE="$ARCH_TRIPLE-"
    fi

    make --jobs="$ktest_njobs"			\
	--directory="$ktest_kernel_source"    	\
	CC="$ktest_compiler"			\
	LLVM="$(map_clang_version)"		\
	O="$ktest_kernel_build"			\
	INSTALL_MOD_PATH="$ktest_kernel_binary"	\
	"${ktest_kernel_make_append[@]}"	\
	"${MAKEARGS[@]}"			\
	"$@"
}

new_config()
{
    local kconfig="$ktest_kernel_build/.config"
    local config_tool="$ktest_kernel_source/scripts/config"

    if [[ ! -f $kconfig ]]; then
	do_make allnoconfig

	# Really undefine everything:
	sed -i -e 's/\(CONFIG_.*\)=.*/# \1 is not set/' "$kconfig"
    fi
}

kernel_opt()
{
    local cmd=$1
    local opt=$2
    local kconfig="$ktest_kernel_build/.config"
    local config_tool="$ktest_kernel_source/scripts/config"
    local val=y
    local ret=0

    if [[ $opt =~ = ]]; then
	local val=${opt#*=}
	opt="${opt%=*}"
    fi

    case $cmd in
	set)
	    "$config_tool" --file "$kconfig" --set-val "$opt" "$val"
	    ;;
	check)
	    local c=$("$config_tool" --file "$kconfig" -s "$opt")

	    [[ $c = undef ]] && c=n

	    if [[ $c != $val ]]; then
		echo "Kernel config option $opt is $c; should be $val"

		# If the current kernel doesn't have the option available,
		# don't fail
		if [[ $(cd $ktest_kernel_source; git grep "CONFIG_$opt") ]]; then
		    ret=1
		fi
	    fi
	    ;;
    esac

    if [[ $ret != 0 ]]; then
	return $ret
    fi
}

configure_kernel()
{
    local kconfig="$ktest_kernel_build/.config"

    if [[ -f "$kconfig" ]]; then
	cp "$kconfig" "$kconfig".bak
    fi

    if [[ -z $ktest_kconfig_base ]]; then
	if $ktest_precise; then
	    rm -f "$kconfig"
	fi

	new_config
    elif [[ -f $ktest_kconfig_base ]]; then
	cp "$ktest_kconfig_base" "$kconfig"
    else
	# Make target (e.g. allmodconfig, defconfig)
	do_make "$ktest_kconfig_base"
    fi

    log_verbose "kernel_config_require: ${ktest_kernel_config_require[@]}  ${ktest_kernel_config_require_soft[@]}"

    MAKEARGS+=("LOCALVERSION=-ktest")

    for opt in "${ktest_kernel_config_require[@]}"; do
	[[ -n $opt ]] && kernel_opt set "$opt"
    done

    for opt in "${ktest_kernel_config_require_soft[@]}"; do
	[[ -n $opt ]] && kernel_opt set "$opt"
    done

    do_make olddefconfig

    for opt in "${ktest_kernel_config_require[@]}"; do
	[[ -n $opt ]] && kernel_opt check "$opt"
    done

    # Preserve timestamp if config didn't change:
    if [[ -f "$kconfig".bak ]] && diff -q "$kconfig" "$kconfig".bak; then
	mv "$kconfig".bak "$kconfig"
    fi
}

build_kernel()
{
    rm -rf "$ktest_kernel_binary"
    mkdir -p "$ktest_kernel_binary"

    if ! $ktest_skip_kernel_config; then
	configure_kernel
    fi

    if [[ -n "${ktest_kbuild_target:-}" ]]; then
	do_make -k $ktest_kbuild_target
    else
	case $KERNEL_ARCH in
	    mips)
		do_make -k vmlinuz
		;;
	    *)
		do_make -k
		;;
	esac

	local BOOT=$ktest_kernel_build/arch/$KERNEL_ARCH/boot

	case $ktest_arch in
	    x86*)
		install -m0644 "$BOOT/bzImage"	"$ktest_kernel_binary/vmlinuz"
		;;
	    aarch64)
		install -m0644 "$BOOT/Image"	"$ktest_kernel_binary/vmlinuz"
		;;
	    mips)
		install -m0644 "$BOOT/vmlinux.strip"	"$ktest_kernel_binary/vmlinuz"
		;;
	    default)
		echo "Don't know how to install kernel"
		exit 1
		;;
	esac

	install -m0644 "$ktest_kernel_build/vmlinux" "$ktest_kernel_binary/vmlinux"
	install -m0644 "$ktest_kernel_build/.config" "$ktest_kernel_binary/config"

	# gdb helpers (lx-symbols, lx-version, etc.) — generated when
	# CONFIG_GDB_SCRIPTS=y. Saving alongside vmlinux lets ktest_kgdb
	# auto-source it and load module symbols.
	if [[ -f $ktest_kernel_build/vmlinux-gdb.py ]]; then
	    install -m0644 "$ktest_kernel_build/vmlinux-gdb.py" \
		    "$ktest_kernel_binary/vmlinux-gdb.py"
	fi

	# if there weren't actually any modules selected, make modules_install gets
	# confused:
	touch "$ktest_kernel_build/modules.order"
	touch "$ktest_kernel_build/modules.builtin"

	do_make modules_install

	local kernel_version=$(cat "$ktest_kernel_build/include/config/kernel.release")
	$DEPMOD -b "$ktest_kernel_binary/" -v $kernel_version
    fi
}
