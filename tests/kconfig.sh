#!/usr/bin/env bash

have_kvmguest=0
have_virtio=0
have_suspend=0

case $ktest_arch in
    x86)
	require-kernel-config SMP
	require-kernel-config IO_DELAY_0XED
	require-kernel-config 64BIT=n
	# glibc's futex_wake() calls __NR_futex, which on i386 is
	# sys_futex_time32; we build from allnoconfig, so without this systemd
	# gets ENOSYS on its first futex and calls that fatal.
	require-kernel-config COMPAT_32BIT_TIME
	# Without PAE, pci_bus_addr_t is 4 bytes and the kernel drops any BAR
	# the firmware put above 4GB - which is where modern virtio BARs go.
	# X86_HAVE_PAE needs a family 6 CPU; start_vm caps the guest's physical
	# address width to match, so the hole lands inside PAE's 36 bits.
	require-kernel-config M686
	require-kernel-config X86_PAE
	# ...and without HIGHMEM the guest only gets lowmem, so config-mem 4G
	# came out as 825M of usable RAM and a kernel build thrashed.
	require-kernel-config HIGHMEM4G
	require-kernel-config ACPI	# way slower without it, do not know why
	require-kernel-config HOTPLUG_PCI_ACPI	# acpiphp: hotpluggable disk slots
	require-kernel-config HARDLOCKUP_DETECTOR
	require-kernel-config RTC_DRV_CMOS

	have_kvmguest=1
	have_virtio=1
	have_suspend=1

	require-kernel-append console=hvc0
	;;
    x86_64)
	require-kernel-config SMP
	require-kernel-config IO_DELAY_0XED
	#require-kernel-config IA32_EMULATION
	require-kernel-config 64BIT
	require-kernel-config ACPI	# way slower without it, do not know why
	require-kernel-config HOTPLUG_PCI_ACPI	# acpiphp: hotpluggable disk slots
	require-kernel-config UNWINDER_ORC
	require-kernel-config HARDLOCKUP_DETECTOR
	require-kernel-config RTC_DRV_CMOS

	# for some reason, NR_CPUS=8 as syzbot sets breaks kgdb:
	require-kernel-config NR_CPUS=64

	have_kvmguest=1
	have_virtio=1
	have_suspend=1

	require-kernel-append console=hvc0
	;;
    aarch64)
	# not CPU_LITTLE_ENDIAN: 7.4 dropped arm64 big-endian, and both symbols
	require-kernel-config CPU_BIG_ENDIAN=n
	require-kernel-config PCI_HOST_GENERIC
	require-kernel-config RTC_DRV_PL031
	# shpchp: the hotpluggable disk slots. The scratch disks sit behind a
	# pcie-pci-bridge (lib/libktest.sh), a standard hotplug controller;
	# x86 drives it with acpiphp, which is x86 ACPI.
	require-kernel-config HOTPLUG_PCI_SHPC

	have_virtio=1

	require-kernel-append console=hvc0
	;;
    powerpc)
	require-kernel-config ADVANCED_OPTIONS

	have_kvmguest=1
	have_virtio=1
	have_suspend=1

	require-kernel-append console=hvc0
	;;
    mips)
	require-kernel-config MIPS_MALTA
	require-kernel-config CPU_MIPS${BITS}_R2
	require-kernel-config CPU_BIG_ENDIAN=y
	require-kernel-config CPU_LITTLE_ENDIAN=n
	require-kernel-config 32BIT

	have_virtio=1
	ktest_storage_bus=piix4-ide

	require-kernel-append console=hvc0
	;;
    *)
	echo "Kernel architecture not supported by kconfig.sh"
	exit 1
	;;
esac

# Normal kernel functionality:
#require-kernel-config PREEMPT
#require-kernel-config NO_HZ
#require-kernel-config HZ_100

require-kernel-config LOCALVERSION_AUTO

require-kernel-config HIGH_RES_TIMERS

require-kernel-config SYSVIPC
require-kernel-config CGROUPS
require-kernel-config SWAP		# systemd segfaults if you don't have swap support...
require-kernel-config MODULES,MODULE_UNLOAD
require-kernel-config DEVTMPFS
require-kernel-config DEVTMPFS_MOUNT
require-kernel-config BINFMT_ELF
require-kernel-config BINFMT_SCRIPT

require-kernel-config COMPACTION	# host fs passthrough doesn't do well without it

# bcachefs encryption uses the kernel keyring; also stops linux/keys.h's
# !CONFIG_KEYS macro stubs from colliding with bkey_ops.key_validate
# when the bcachefs DKMS module is built against the running kernel.
require-kernel-config KEYS

# LSMs, for security_labels.ktest: bcachefs has to label new inodes from
# security_inode_init_security() in the creation transaction
# (bch2_inode_init_security -> __bch2_xattr_set), and that path is only
# reachable with an LSM that actually writes an xattr at create time.
#
# Which LSM is active is a boot-time choice (security=), not a build-time
# one - the tests pass it via require-kernel-append. CONFIG_LSM is a string
# option and can't go through require-kernel-config: kernel_opt uses
# `scripts/config --set-val`, which writes strings unquoted, and
# olddefconfig then resets it. So build both in and select at boot.
#
# Note the asymmetry: Smack labels every new inode with the creating task's
# label with no policy loaded at all, so it exercises the create path in a
# bare test VM. SELinux does not label without a loaded policy, so it's here
# for code coverage and distro-alike runs rather than for the bare case.
require-kernel-config SECURITY
require-kernel-config SECURITY_NETWORK	# SECURITY_SELINUX depends on it
require-kernel-config AUDIT		# ditto
require-kernel-config SECURITY_SMACK	# → NETLABEL
require-kernel-config SECURITY_SELINUX	# → NETLABEL, NETWORK_SECMARK
require-kernel-config SECURITY_SELINUX_BOOTPARAM  # selinux=0/1 without a rebuild

# securityfs, for /sys/kernel/security/lsm: the list of LSMs that actually
# came up, which is otherwise not observable from userspace. Without it the
# only evidence an LSM is running is whatever private interface it happens to
# expose (Smack has /sys/fs/smackfs, others have nothing), so a test asking
# "is an LSM active?" has to guess per-LSM. Cheap, and it makes a failed boot
# selection diagnosable instead of looking like a missing config.
require-kernel-config SECURITYFS

# bcachefs DKMS deps. When bcachefs is in-tree these are auto-selected
# from fs/bcachefs/Kconfig; for DKMS the host kernel has to provide them
# so the module's symbol references resolve at insmod time.
#
# Most are library options with no Kconfig prompt — they're enabled only
# via `select` from elsewhere, so require-kernel-config can't set them
# directly (olddefconfig strips them). Require user-facing options that
# fire the right selects instead:
require-kernel-config CRYPTO		# parent menuconfig — required for CRYPTO_LZ4/LZ4HC
require-kernel-config BLK_DEV
require-kernel-config MD		# parent menuconfig — required for BCACHE
require-kernel-config BCACHE		# → CRC64
require-kernel-config BTRFS_FS		# → CRC32, CRYPTO_LIB_SHA256, ZLIB_*, ZSTD_*, RAID6_PQ, XOR_BLOCKS, XXHASH
require-kernel-config CRYPTO_LZ4	# → LZ4_COMPRESS, LZ4_DECOMPRESS
require-kernel-config CRYPTO_LZ4HC	# → LZ4HC_COMPRESS
require-kernel-config WIREGUARD		# → CRYPTO_LIB_CHACHA + CRYPTO_LIB_POLY1305 (via CHACHA20POLY1305)
require-kernel-config EXPORTFS
require-kernel-config SYMBOLIC_ERRNAME
require-kernel-config FS_POSIX_ACL	# BCACHEFS_FS selects it
require-kernel-config QUOTA		# → QUOTACTL (BCACHEFS_QUOTA selects it)
require-kernel-config UNICODE

# migrate tests in image.ktest:
require-kernel-config BLK_DEV_WRITE_MOUNTED

# replication.ktest:
require-kernel-config BLK_DEV_DM
require-kernel-config DM_FLAKEY
require-kernel-config DM_DELAY		# the scrub tests' slow devices; also btree-bitmap-gc-crash.ktest

require-kernel-config PROC_KCORE	# XXX Needed?

require-kernel-config TTY
require-kernel-config VT

# KVM guest support:
if [[ $have_kvmguest = 1 ]]; then
    require-kernel-config HYPERVISOR_GUEST
    require-kernel-config PARAVIRT
    require-kernel-config KVM_GUEST
fi

if [[ $have_virtio = 1 ]]; then
    require-kernel-config VIRTIO_MENU
    require-kernel-config VIRTIO_MMIO
    require-kernel-config VIRTIO_PCI
    require-kernel-config HW_RANDOM_VIRTIO
    require-kernel-config VIRTIO_CONSOLE
    require-kernel-config VIRTIO_NET
    require-kernel-config NET_9P_VIRTIO
    require-kernel-config CONFIG_CRYPTO_DEV_VIRTIO
    require-kernel-config SCSI_VIRTIO
    require-kernel-config VIRTIO_BLK
fi

if [[ $have_suspend = 1 ]]; then
    require-kernel-config PM
    require-kernel-config SUSPEND
    require-kernel-config PM_SLEEP
    require-kernel-config PM_DEBUG
    require-kernel-append no_console_suspend
fi

case $ktest_storage_bus in
    virtio-scsi-pci)
	;;
    virtio-blk)
	;;
    ahci)
	require-kernel-config ATA
	require-kernel-config SATA_AHCI
	;;
    piix4-ide)
	require-kernel-config ATA
	require-kernel-config ATA_SFF
	require-kernel-config ATA_PIIX
	;;
    lsi)
	require-kernel-config SCSI_MPT3SAS
	;;
    *)
	echo "No storage bus selected"
	exit 1
	;;
esac

# PCI:
require-kernel-config PCI
# Without MSI-X, virtio-pci falls back to legacy shared INTx: a single
# IO-APIC line per device, no per-virtqueue vectors, no coalescing. Under
# I/O-heavy loads (e.g. a build over the virtiofs host mount) that one line storms
# at tens of thousands of interrupts/sec, pegging qemu's main thread and
# stalling the guest. MSI-X gives each virtqueue its own coalesced vector.
require-kernel-config PCI_MSI
# Every disk but the root one is attached behind a PCIe-to-PCI bridge so a
# test can unplug it - see libktest.sh qemu_disk(). acpiphp is what registers
# those slots, measured on q35; SHPC is not involved.
require-kernel-config HOTPLUG_PCI

# Rng:
require-kernel-config HW_RANDOM

# Clock:
require-kernel-config RTC_CLASS
require-kernel-config RTC_HCTOSYS

# Console:
require-kernel-config SERIAL_8250	# XXX can probably drop
require-kernel-config SERIAL_8250_CONSOLE

# Block devices:
require-kernel-config SCSI
require-kernel-config SCSI_LOWLEVEL	# what's this for?
require-kernel-config BLK_DEV_SD	# disk support
require-kernel-config SCSI_DEBUG=m	# fake disks w/ a real model/serial in sysfs (device attr tests)

# Block layer writeback throttling:
require-kernel-config BLK_WBT
require-kernel-config BLK_WBT_MQ

# Networking
require-kernel-config NET
require-kernel-config PACKET
require-kernel-config UNIX
require-kernel-config INET
require-kernel-config IP_MULTICAST
require-kernel-config NETDEVICES

# Filesystems:
require-kernel-config TMPFS
require-kernel-config TMPFS_POSIX_ACL
require-kernel-config TMPFS_XATTR
require-kernel-config TMPFS_QUOTA
require-kernel-config INOTIFY_USER
require-kernel-config CONFIGFS_FS	# systemd
require-kernel-config HUGETLBFS		# xfstests
require-kernel-config TRANSPARENT_HUGEPAGE

# Root filesystem:
require-kernel-config EXT4_FS
require-kernel-config EXT4_FS_POSIX_ACL
# fstests generic/270 requires capabilities on root fs
require-kernel-config EXT4_FS_SECURITY

# xfs: image.ktest builds/migrates bcachefs images from xfs; perf tests
# use xfs as a comparison filesystem.
require-kernel-config XFS_FS

# Host filesystem passthrough is virtiofs (FUSE over vhost-user/virtio); see
# lib/libktest.sh and lib/fstab. The 9p configs are kept for now as a
# transitional fallback and can be dropped once virtiofs is proven fleet-wide.
require-kernel-config FUSE_FS
require-kernel-config VIRTIO_FS
require-kernel-config NET_9P
require-kernel-config NETWORK_FILESYSTEMS
require-kernel-config 9P_FS

# NFS client + server: nfs.ktest exports a bcachefs fs over NFS and
# mounts it back; single_device.ktest also exercises NFSD. From-store
# kernels are built once from this config, so a test's own
# require-kernel-config can't retrofit them — both ends live here.
require-kernel-config NFS_FS
require-kernel-config NFS_V4
require-kernel-config NFSD
require-kernel-config NFSD_V4

require-kernel-config OVERLAY_FS

# Crash dumps
#if $ktest_crashdump; then
#    require-kernel-config KEXEC
#    require-kernel-config CRASH_DUMP
#    require-kernel-config RELOCATABLE
#fi

# KGDB:
require-kernel-config KGDB
require-kernel-config KGDB_SERIAL_CONSOLE
require-kernel-config RANDOMIZE_BASE=n
require-kernel-config RANDOMIZE_MEMORY=n

# Profiling:
require-kernel-config PROFILING
require-kernel-config JUMP_LABEL
require-kernel-config SHRINKER_DEBUG

# MEM_ALLOC_PROFILING (/proc/allocinfo, per-callsite alloc accounting) is part
# of the profiling set we enable — but on >= 7.0 kernels it's on by default
# (CONFIG_MEM_ALLOC_PROFILING_ENABLED_BY_DEFAULT) and instruments every
# allocation; that overhead skews the perf tests. And it was buggy in 7.0-7.2.
# ktest builds from allnoconfig, so just not requiring it leaves it off there.
# On from 7.3 again: without it check_bcachefs_leaks() has no /proc/allocinfo
# to read, and passes whatever leaked.
if ! version-ge "${ktest_kernel_version:-}" 7.0 ||
     version-ge "${ktest_kernel_version:-}" 7.3; then
    require-kernel-config MEM_ALLOC_PROFILING
fi

# iotop:
require-kernel-config TASK_DELAY_ACCT
require-kernel-config TASKSTATS
require-kernel-config TASK_XACCT
require-kernel-config TASK_IO_ACCOUNTING

# Tracing
require-kernel-config PERF_EVENTS
require-kernel-config FTRACE
require-kernel-config FTRACE_SYSCALLS
require-kernel-config FUNCTION_TRACER
require-kernel-config STACK_TRACER
#require-kernel-config ENABLE_DEFAULT_TRACERS

require-kernel-config PANIC_ON_OOPS
require-kernel-config SOFTLOCKUP_DETECTOR
require-kernel-config DETECT_HUNG_TASK
require-kernel-config CONFIG_DEFAULT_HUNG_TASK_TIMEOUT=10
#require-kernel-config DEFAULT_HUNG_TASK_TIMEOUT=30
require-kernel-config WQ_WATCHDOG

require-kernel-config DEBUG_FS
require-kernel-config MAGIC_SYSRQ
require-kernel-config DEBUG_INFO
require-kernel-config DEBUG_INFO_DWARF4
require-kernel-config GDB_SCRIPTS
require-kernel-config DEBUG_KERNEL
#require-kernel-config DEBUG_RODATA
#require-kernel-config DEBUG_SET_MODULE_RONX

require-kernel-config DEBUG_LIST
require-kernel-config STACKPROTECTOR
require-kernel-config STACKPROTECTOR_STRONG
require-kernel-config FORTIFY_SOURCE

require-kernel-config DEBUG_STACK_USAGE
require-kernel-config SCHED_STACK_END_CHECK

# More expensive
#require-kernel-config DYNAMIC_DEBUG

# Expensive
#require-kernel-config DEBUG_ATOMIC_SLEEP
#require-kernel-config DEBUG_MUTEXES
#require-kernel-config DEBUG_PREEMPT

#require-kernel-config DEBUG_SLAB
#require-kernel-config DEBUG_SPINLOCK

#require-kernel-config LOCKDEP_SUPPORT
#require-kernel-config PROVE_LOCKING

#require-kernel-config PROVE_RCU
#require-kernel-config RCU_CPU_STALL_VERBOSE

# expensive, doesn't catch that much
# require-kernel-config DEBUG_PAGEALLOC

require-kernel-config PANIC_TIMEOUT=0

# Syzbot:
require-kernel-config BLK_DEV_LOOP

# Zoned devices, and zloop to make them: bcachefs's zoned.ktest
require-kernel-config BLK_DEV_ZONED
require-kernel-config BLK_DEV_ZONED_LOOP
require-kernel-config FAULT_INJECTION
require-kernel-config FAILSLAB
require-kernel-config FAIL_PAGE_ALLOC
require-kernel-config FAULT_INJECTION_USERCOPY
require-kernel-config FAIL_MAKE_REQUEST
require-kernel-config FAIL_IO_TIMEOUT
require-kernel-config FAIL_FUTEX
require-kernel-config FAULT_INJECTION_DEBUG_FS
require-kernel-config FAULT_INJECTION_CONFIGFS

# Nix:
require-kernel-config SECCOMP
require-kernel-config SECCOMP_FILTER

# The kernel's own Rust is what bcachefs builds against from 7.0; before, its
# vendored stack, which takes a kernel built with any rustc - and a 6.x
# kernel's rust/ may not build with ours at all (6.16's target spec, with
# rustc 1.96). And 32-bit x86 has no Rust.
if [[ $ktest_arch != x86 ]] && version-ge "${ktest_kernel_version:-}" 7.0; then
    require-kernel-config RUST
fi

# A framebuffer, so plymouth loads a graphical splash plugin.
#
# Not for the graphics: it decides which plymouth *renders with*, and the two
# render very differently. With no DRM and no fbdev, plymouth falls back to the
# text plugin, whose message erase is one hardcoded line
# (view_show_message: clear_line, one cursor position) - so mount.bcachefs's
# multi-line status block scrolls forever instead of redrawing. The graphical
# plugins put the message in a label that knows its own width and height and
# redraw exactly that area, which is what the block was written for and what
# anyone with a GPU actually boots.
#
# So without this, the only splash we can look at is the one almost nobody sees.
#
# DRM_BOCHS is qemu's stdvga, which is what KTEST_GUI asks for (-vga std in
# lib/libktest.sh); DRM_VIRTIO_GPU so -device virtio-gpu also works if we
# switch. The rest of the chain comes for free: DRM_BOCHS selects
# DRM_CLIENT_SELECTION which DRM_FBDEV_EMULATION depends on, and
# drivers/gpu/drm/Kconfig has `select FB_CORE if DRM_FBDEV_EMULATION`, which is
# what lets FRAMEBUFFER_CONSOLE turn on.
require-kernel-config DRM
require-kernel-config DRM_BOCHS
require-kernel-config DRM_VIRTIO_GPU
require-kernel-config DRM_FBDEV_EMULATION
require-kernel-config FRAMEBUFFER_CONSOLE
