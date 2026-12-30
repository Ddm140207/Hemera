#define _GNU_SOURCE

#include "sandbox_policy.h"

#include <errno.h>
#include <limits.h>
#include <sched.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#include <sys/prctl.h>
#include <sys/resource.h>
#include <sys/syscall.h>

#include <linux/audit.h>
#include <linux/capability.h>
#include <linux/filter.h>
#include <linux/seccomp.h>

#ifndef SECCOMP_RET_KILL_PROCESS
#define SECCOMP_RET_KILL_PROCESS 0x80000000U
#endif

#define HEMERA_DEFAULT_MAX_PIDS 4096L
#define HEMERA_NOFILE_LIMIT     1024UL
#define HEMERA_RLIMIT_MB        (1024ULL * 1024ULL)

#if !defined(__x86_64__)
#error "sandbox_policy.c implements the x86_64 seccomp-bpf policy only"
#endif

/* ------------------------------------------------------------------------- */
/* Resource limits                                                           */
/* ------------------------------------------------------------------------- */

static int get_limit_or_diag(const char *name, int resource, struct rlimit *out)
{
    if (getrlimit(resource, out) != 0) {
        int saved = errno;
        fprintf(stderr, "hemesandbox: getrlimit(%s) failed: %s\n",
                name, strerror(saved));
        errno = saved;
        return -1;
    }
    return 0;
}

static int set_limit_or_diag(const char *name, int resource,
                             rlim_t soft, rlim_t hard)
{
    struct rlimit rl;
    rl.rlim_cur = soft;
    rl.rlim_max = hard;
    if (setrlimit(resource, &rl) != 0) {
        int saved = errno;
        fprintf(stderr,
                "hemesandbox: setrlimit(%s, soft=%llu, hard=%llu) failed: %s\n",
                name, (unsigned long long)soft, (unsigned long long)hard,
                strerror(saved));
        errno = saved;
        return -1;
    }
    return 0;
}

int sandbox_apply_limits(const struct sandbox_limits *lim)
{
    struct sandbox_limits defaults = { 0, 0, 0 };
    struct rlimit cur;
    rlim_t val;

    if (lim == NULL)
        lim = &defaults;

    /* Core dumps are never useful for a sandboxed worker and may leak data. */
    if (set_limit_or_diag("RLIMIT_CORE", RLIMIT_CORE, 0, 0) != 0)
        return -1;

    /* Cap the fd table at 1024 without ever exceeding the inherited hard limit.
     * We set both soft and hard to the clamped value; lowering the hard limit
     * is always permitted and stops the worker from raising it back later. */
    if (get_limit_or_diag("RLIMIT_NOFILE", RLIMIT_NOFILE, &cur) != 0)
        return -1;
    val = (rlim_t)HEMERA_NOFILE_LIMIT;
    if (cur.rlim_max != RLIM_INFINITY && val > cur.rlim_max)
        val = cur.rlim_max;
    if (set_limit_or_diag("RLIMIT_NOFILE", RLIMIT_NOFILE, val, val) != 0)
        return -1;

    /* Bound the process/thread count.  The requested value is clamped to the
     * inherited hard limit, so this also works for an unprivileged caller:
     * lowering hard/soft limits needs no capability, and within a user
     * namespace uid 0 can likewise set values within the inherited hard cap. */
    {
        long requested = lim->max_pids;
        if (requested <= 0)
            requested = HEMERA_DEFAULT_MAX_PIDS;
        if (get_limit_or_diag("RLIMIT_NPROC", RLIMIT_NPROC, &cur) != 0)
            return -1;
        val = (rlim_t)requested;
        if (cur.rlim_max != RLIM_INFINITY && val > cur.rlim_max)
            val = cur.rlim_max;
        if (set_limit_or_diag("RLIMIT_NPROC", RLIMIT_NPROC, val, val) != 0)
            return -1;
    }

    /* Limit virtual address space only when explicitly requested. */
    if (lim->max_as_mb > 0) {
        uint64_t mb = (uint64_t)lim->max_as_mb;
        uint64_t bytes;
        uint64_t max_finite = (uint64_t)RLIM_INFINITY - 1ULL;

        if (mb > max_finite / HEMERA_RLIMIT_MB) {
            fprintf(stderr,
                    "hemesandbox: RLIMIT_AS request %ld MiB overflows rlim_t\n",
                    lim->max_as_mb);
            errno = EOVERFLOW;
            return -1;
        }
        bytes = mb * HEMERA_RLIMIT_MB;
        if (get_limit_or_diag("RLIMIT_AS", RLIMIT_AS, &cur) != 0)
            return -1;
        val = (rlim_t)bytes;
        if (cur.rlim_max != RLIM_INFINITY && val > cur.rlim_max)
            val = cur.rlim_max;
        if (set_limit_or_diag("RLIMIT_AS", RLIMIT_AS, val, val) != 0)
            return -1;
    }

    /* Limit CPU time only when explicitly requested. */
    if (lim->cpu_secs > 0) {
        if (get_limit_or_diag("RLIMIT_CPU", RLIMIT_CPU, &cur) != 0)
            return -1;
        val = (rlim_t)lim->cpu_secs;
        if (cur.rlim_max != RLIM_INFINITY && val > cur.rlim_max)
            val = cur.rlim_max;
        if (set_limit_or_diag("RLIMIT_CPU", RLIMIT_CPU, val, val) != 0)
            return -1;
    }

    return 0;
}

/* ------------------------------------------------------------------------- */
/* Capabilities and no_new_privs                                             */
/* ------------------------------------------------------------------------- */

static int capget_words(struct __user_cap_data_struct data[2])
{
    struct __user_cap_header_struct hdr;
    memset(&hdr, 0, sizeof(hdr));
    memset(data, 0, 2 * sizeof(data[0]));
    hdr.version = _LINUX_CAPABILITY_VERSION_3;
    hdr.pid = 0;
    return (int)syscall(SYS_capget, &hdr, data);
}

int sandbox_drop_caps(void)
{
    struct __user_cap_data_struct data[2];
    struct __user_cap_header_struct hdr;
    int cap;
    int bset_eperm = 0;
    int bset_first_eperm = -1;

    /* 1. Remove every possible capability from the bounding set.  This stops
     *    file capabilities from being honoured across execve().
     *    - EINVAL: capability number exceeds this kernel's CAP_LAST_CAP.
     *    - EPERM: the process lacks CAP_SETPCAP in the current user namespace
     *      (e.g. an unprivileged process outside a user namespace).  Every
     *      slot fails with EPERM in that case; log it once and continue, as
     *      the module is also callable from a no-sandbox unprivileged process.
     *      Inside a user namespace where we are uid 0 the drops succeed. */
    for (cap = 0; cap <= 63; cap++) {
        if (prctl(PR_CAPBSET_DROP, (unsigned long)cap, 0UL, 0UL, 0UL) == 0)
            continue;
        if (errno == EINVAL)
            continue;
        if (errno == EPERM) {
            if (bset_first_eperm < 0)
                bset_first_eperm = cap;
            bset_eperm++;
            continue;
        }
        {
            int saved = errno;
            fprintf(stderr,
                    "hemesandbox: prctl(PR_CAPBSET_DROP, %d) failed: %s\n",
                    cap, strerror(saved));
            errno = saved;
            return -1;
        }
    }
    if (bset_eperm > 0) {
        fprintf(stderr,
                "hemesandbox: warning: PR_CAPBSET_DROP unavailable for %d "
                "capability slot(s) (EPERM from cap %d); bounding set not "
                "reduced (unprivileged caller?)\n",
                bset_eperm, bset_first_eperm);
    }

    /* 2. Clear the ambient capability set.  Kernels before 4.3 return EINVAL
     *    for PR_CAP_AMBIENT, which simply means there is nothing to clear. */
    if (prctl(PR_CAP_AMBIENT, PR_CAP_AMBIENT_CLEAR_ALL, 0UL, 0UL, 0UL) != 0) {
        if (errno == EINVAL) {
            /* Unsupported prctl: no ambient set exists on this kernel. */
        } else if (errno == EPERM) {
            fprintf(stderr,
                    "hemesandbox: warning: prctl(PR_CAP_AMBIENT_CLEAR_ALL) "
                    "failed: %s\n", strerror(errno));
        } else {
            int saved = errno;
            fprintf(stderr,
                    "hemesandbox: prctl(PR_CAP_AMBIENT_CLEAR_ALL) failed: %s\n",
                    strerror(saved));
            errno = saved;
            return -1;
        }
    }

    /* 3. Zero inheritable, permitted and effective capability sets.  Clearing
     *    permitted also implicitly lowers the ambient set on kernels that have
     *    it.  capset() with an all-zero target needs no capability. */
    memset(&hdr, 0, sizeof(hdr));
    memset(data, 0, sizeof(data));
    hdr.version = _LINUX_CAPABILITY_VERSION_3;
    hdr.pid = 0;
    if (syscall(SYS_capset, &hdr, data) != 0) {
        int saved = errno;
        if (saved == EPERM) {
            struct __user_cap_data_struct now[2];
            uint64_t eff = 0;
            if (capget_words(now) == 0) {
                eff = ((uint64_t)now[1].effective << 32) | now[0].effective;
                if (eff == 0) {
                    /* Already unprivileged: nothing effective can remain. */
                    goto caps_cleared;
                }
            }
            fprintf(stderr,
                    "hemesandbox: capset(clear all) failed: %s "
                    "(effective=0x%llx)\n",
                    strerror(saved), (unsigned long long)eff);
        } else {
            fprintf(stderr, "hemesandbox: capset(clear all) failed: %s\n",
                    strerror(saved));
        }
        errno = saved;
        return -1;
    }
caps_cleared:

    /* 4. Lock in the capability drop: no execve() may grant new privileges. */
    if (prctl(PR_SET_NO_NEW_PRIVS, 1UL, 0UL, 0UL, 0UL) != 0) {
        int saved = errno;
        if (saved == EINVAL) {
            fprintf(stderr,
                    "hemesandbox: warning: PR_SET_NO_NEW_PRIVS unsupported "
                    "(EINVAL)\n");
        } else {
            fprintf(stderr,
                    "hemesandbox: prctl(PR_SET_NO_NEW_PRIVS) failed: %s\n",
                    strerror(saved));
            errno = saved;
            return -1;
        }
    }

    return 0;
}

/* ------------------------------------------------------------------------- */
/* seccomp-bpf basic allowlist                                               */
/* ------------------------------------------------------------------------- */

/* All namespace-creating clone() flags from the policy: CLONE_NEWNS (0x20000),
 * CLONE_NEWCGROUP (0x2000000), CLONE_NEWUTS (0x4000000), CLONE_NEWIPC
 * (0x8000000), CLONE_NEWUSER (0x10000000), CLONE_NEWPID (0x20000000),
 * CLONE_NEWNET (0x40000000) == 0x7e020000. */
#define HEMERA_CLONE_NS_FLAGS \
    ((unsigned int)(CLONE_NEWNS | CLONE_NEWCGROUP | CLONE_NEWUTS | \
                    CLONE_NEWIPC | CLONE_NEWUSER | CLONE_NEWPID | \
                    CLONE_NEWNET))

/* Basic allowlist.  Every entry is a non-privileged operation needed by the
 * normal execution of an ELF binary (glibc), /bin/sh, Python 3.12 and the
 * Blood-compiled bench1 binary; anything not listed is killed with
 * SECCOMP_RET_KILL_PROCESS.  Deliberately excluded: mount/umount2/pivot_root/
 * chroot, unshare/setns, keyctl/add_key/request_key, bpf, perf_event_open,
 * ptrace/process_vm_*, reboot, kexec_*, init_module/finit_module/
 * delete_module, swapon/swapoff, sethostname/setdomainname, acct, quotactl,
 * open_by_handle_at/name_to_handle_at, userfaultfd, io_uring_*, setuid/setgid/
 * setresuid/setresgid/setgroups/setfsuid/setfsgid, setcap/capset, execveat,
 * personality, and legacy privileged syscalls. */
static const int hemera_basic_allowlist[] = {
    /* File descriptors and basic I/O. */
    __NR_read, __NR_write, __NR_readv, __NR_writev,
    __NR_pread64, __NR_pwrite64, __NR_close, __NR_lseek,
    __NR_dup, __NR_dup2, __NR_dup3,
    __NR_pipe, __NR_pipe2,
    __NR_fcntl, __NR_ioctl,
    __NR_fsync, __NR_fdatasync,
    __NR_ftruncate, __NR_truncate,
    __NR_fadvise64,          /* coreutils cat / Python file I/O advice hint */
    __NR_sendfile,           /* coreutils cat fast-copy paths when stdout is a file */
    __NR_copy_file_range,    /* coreutils cat fast-copy path (regular -> regular) */
    __NR_splice, __NR_tee, __NR_vmsplice, /* pipe/file fast-copy primitives */
    __NR_readahead,          /* non-privileged readahead hint */
    __NR_close_range,        /* Python 3.12 subprocess closes inherited fds */

    /* File system access (no mounting, no namespace or handle syscalls). */
    __NR_openat, __NR_openat2,
    __NR_stat, __NR_lstat, __NR_fstat, __NR_newfstatat, __NR_statx,
    __NR_statfs, __NR_fstatfs,
    __NR_access, __NR_faccessat, __NR_faccessat2,
    __NR_getdents64,
    __NR_getcwd, __NR_chdir, __NR_fchdir,
    __NR_readlink, __NR_readlinkat,
    __NR_rename, __NR_renameat, __NR_renameat2,
    __NR_unlink, __NR_unlinkat,
    __NR_mkdir, __NR_mkdirat, __NR_rmdir,
    __NR_umask,

    /* Memory management. */
    __NR_mmap, __NR_mprotect, __NR_munmap, __NR_brk,
    __NR_mremap, __NR_madvise,

    /* Signals and signal masks.  rt_sigsuspend is used by dash when waiting
     * for background jobs; it only blocks until an allowed signal arrives. */
    __NR_rt_sigaction, __NR_rt_sigprocmask, __NR_rt_sigreturn,
    __NR_rt_sigsuspend,
    __NR_sigaltstack,
    __NR_kill, __NR_tgkill, __NR_tkill,

    /* Process creation / termination / waiting.
     * clone and clone3 are handled by dedicated branches in the filter:
     * clone3 returns ENOSYS (so glibc falls back to clone) and clone rejects
     * namespace flags.  vfork is used by Python's subprocess module through
     * _posixsubprocess/posix_spawn.
     * prctl is NOT in this table: it has a dedicated branch that permits only
     * a small set of safe options (see hemera_prctl_safe_options) and returns
     * EPERM for everything else, notably PR_SET_PDEATHSIG and
     * PR_SET_SECCOMP. */
    __NR_execve,
    __NR_exit, __NR_exit_group,
    __NR_wait4, __NR_waitid,
    __NR_vfork,

    /* Threads, scheduling, limits and process properties. */
    __NR_futex,
    __NR_set_tid_address, __NR_set_robust_list,
    __NR_getpid, __NR_gettid, __NR_getppid,
    __NR_getuid, __NR_geteuid, __NR_getgid, __NR_getegid,
    __NR_arch_prctl,
    __NR_uname,
    __NR_sysinfo, __NR_getrusage, __NR_times,
    __NR_getrlimit, __NR_setrlimit, __NR_prlimit64,
    __NR_sched_getaffinity, __NR_sched_yield,
    __NR_getpriority, __NR_setpriority,

    /* Clocks, timers, sleeping and randomness. */
    __NR_clock_gettime, __NR_clock_getres, __NR_clock_nanosleep,
    __NR_gettimeofday, __NR_time, __NR_nanosleep,
    __NR_getrandom,
    __NR_rseq,

    /* Event multiplexing and IPC primitives. */
    __NR_epoll_create1, __NR_epoll_ctl, __NR_epoll_wait,
    __NR_epoll_pwait, __NR_epoll_pwait2,
    __NR_poll, __NR_ppoll, __NR_select, __NR_pselect6,
    __NR_eventfd2,

    /* Sockets are allowed because the network namespace is loopback-only;
     * these calls cannot reach outside the sandbox's net namespace. */
    __NR_socket, __NR_socketpair, __NR_bind, __NR_listen,
    __NR_accept, __NR_accept4, __NR_connect,
    __NR_sendto, __NR_recvfrom, __NR_sendmsg, __NR_recvmsg,
    __NR_shutdown,
    __NR_getsockopt, __NR_setsockopt,
    __NR_getsockname, __NR_getpeername,

    /* Anonymous in-memory file (no privilege; usable for shm/memfd). */
    __NR_memfd_create,
};

/*
 * Safe prctl(2) options allowed by the basic filter.
 *
 * prctl() is deliberately not allowed wholesale: PR_SET_PDEATHSIG would let an
 * adapter clear the parent-death guarantee (H-05), PR_SET_SECCOMP could alter
 * seccomp state, and PR_SET_MM/PR_SET_TSC/PR_SET_CHILD_SUBREAPER/etc. are
 * process-control operations the sandbox does not need.  Everything not in
 * this list (or the read-only PR_CAP_AMBIENT_IS_SET query handled separately
 * below) returns EPERM.
 *
 * - PR_GET_DUMPABLE / PR_SET_DUMPABLE: glibc/Runtime use; ptrace and core
 *   dumps remain blocked by RLIMIT_CORE=0 and the syscall allowlist.
 * - PR_SET_NAME / PR_GET_NAME: thread naming (pthread_setname_np, Python).
 * - PR_GET_SECCOMP / PR_GET_NO_NEW_PRIVS: read-only sandbox inspection.
 * - PR_CAPBSET_READ: read-only bounding-set query; libcap's constructor
 *   (/lib/x86_64-linux-gnu/libcap.so.2) calls it on Python's uncaught
 *   exception path.  It can never add capabilities.
 * - PR_SET_NO_NEW_PRIVS: one-way hardening; the kernel refuses to clear it.
 * - PR_SET_VMA: anonymous VMA naming used by glibc/allocators; restricted by
 *   the kernel to PR_SET_VMA_ANON_NAME on anonymous mappings.
 */
static const unsigned int hemera_prctl_safe_options[] = {
    PR_GET_DUMPABLE,
    PR_SET_DUMPABLE,
    PR_SET_NAME,
    PR_GET_NAME,
    PR_GET_SECCOMP,
    PR_CAPBSET_READ,
    PR_SET_NO_NEW_PRIVS,
    PR_GET_NO_NEW_PRIVS,
    PR_SET_VMA,
};

#define HEMERA_FILTER_MAX_INSNS 1024U

struct hemera_filter_builder {
    struct sock_filter insn[HEMERA_FILTER_MAX_INSNS];
    size_t count;
    int overflow;
};

static void fb_emit(struct hemera_filter_builder *fb, unsigned short code,
                    unsigned char jt, unsigned char jf, unsigned int k)
{
    if (fb->count >= HEMERA_FILTER_MAX_INSNS) {
        fb->overflow = 1;
        return;
    }
    fb->insn[fb->count].code = code;
    fb->insn[fb->count].jt = jt;
    fb->insn[fb->count].jf = jf;
    fb->insn[fb->count].k = k;
    fb->count++;
}

static int fb_patch_jump(struct hemera_filter_builder *fb, size_t index,
                         long jt, long jf)
{
    if (fb->overflow || index >= fb->count || jt < 0 || jt > 255 ||
        jf < 0 || jf > 255)
        return -1;
    fb->insn[index].jt = (unsigned char)jt;
    fb->insn[index].jf = (unsigned char)jf;
    return 0;
}

static int build_basic_filter(struct hemera_filter_builder *fb)
{
    size_t i;
    size_t arch_jump, clone3_jump, clone_jump, ns_jump;
    size_t prctl_jump, prctl_ambient_jump;

    memset(fb, 0, sizeof(*fb));

    /* Reject any non-x86_64 ABI (e.g. x32 or i386 compat). */
    fb_emit(fb, BPF_LD | BPF_W | BPF_ABS, 0, 0,
            (unsigned int)offsetof(struct seccomp_data, arch));
    arch_jump = fb->count;
    fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 0, AUDIT_ARCH_X86_64);
    fb_emit(fb, BPF_RET | BPF_K, 0, 0, SECCOMP_RET_KILL_PROCESS);
    if (fb_patch_jump(fb, arch_jump, 1, 0) != 0)
        return -1;

    fb_emit(fb, BPF_LD | BPF_W | BPF_ABS, 0, 0,
            (unsigned int)offsetof(struct seccomp_data, nr));

    /* clone3() has a pointer argument seccomp cannot inspect and is not needed
     * on Linux 6.6; return ENOSYS so glibc falls back to clone(). */
    clone3_jump = fb->count;
    fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 0,
            (unsigned int)__NR_clone3);
    fb_emit(fb, BPF_RET | BPF_K, 0, 0,
            SECCOMP_RET_ERRNO | ((unsigned int)ENOSYS & SECCOMP_RET_DATA));
    if (fb_patch_jump(fb, clone3_jump, 0, 1) != 0)
        return -1;

    /* clone(): reject namespace-creating flags, allow everything else.  The
     * flags are the low 32 bits of args[0]; seccomp data loads the low word on
     * little-endian x86_64. */
    clone_jump = fb->count;
    fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 0,
            (unsigned int)__NR_clone);
    fb_emit(fb, BPF_LD | BPF_W | BPF_ABS, 0, 0,
            (unsigned int)offsetof(struct seccomp_data, args[0]));
    fb_emit(fb, BPF_ALU | BPF_AND | BPF_K, 0, 0, HEMERA_CLONE_NS_FLAGS);
    ns_jump = fb->count;
    fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 0, 0);
    fb_emit(fb, BPF_RET | BPF_K, 0, 0,
            SECCOMP_RET_ERRNO | ((unsigned int)EPERM & SECCOMP_RET_DATA));
    fb_emit(fb, BPF_RET | BPF_K, 0, 0, SECCOMP_RET_ALLOW);
    /* Non-clone: skip LD, AND, JEQ and both RET (5 instructions). */
    if (fb_patch_jump(fb, clone_jump, 0, 5) != 0)
        return -1;
    /* Zero masked flags: skip RET ERRNO to the RET ALLOW. */
    if (fb_patch_jump(fb, ns_jump, 1, 0) != 0)
        return -1;

    /*
     * prctl(): inspect args[0] (the option) and allow only the safe options
     * listed in hemera_prctl_safe_options, plus PR_CAP_AMBIENT with the
     * read-only PR_CAP_AMBIENT_IS_SET query.  Every other prctl option --
     * notably PR_SET_PDEATHSIG (1) and PR_SET_SECCOMP (22) -- returns EPERM.
     * This keeps the adapter from clearing its parent-death signal (H-05).
     *
     * Layout (A = index of the PR_CAP_AMBIENT jump):
     *   A+0  JEQ PR_CAP_AMBIENT, jt=0, jf=4   ; not ambient -> A+5 EPERM
     *   A+1  LD args[1]                       ; ambient subcommand
     *   A+2  JEQ PR_CAP_AMBIENT_IS_SET, jt=0, jf=1
     *   A+3  RET ALLOW                        ; query only
     *   A+4  RET ERRNO(EPERM)                 ; RAISE/LOWER/CLEAR_ALL
     *   A+5  RET ERRNO(EPERM)                 ; any other prctl option
     * The leading JEQ __NR_prctl skips the whole block when nr != prctl.
     */
    prctl_jump = fb->count;
    fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 0,
            (unsigned int)__NR_prctl);
    fb_emit(fb, BPF_LD | BPF_W | BPF_ABS, 0, 0,
            (unsigned int)offsetof(struct seccomp_data, args[0]));

    for (i = 0; i < sizeof(hemera_prctl_safe_options) /
                    sizeof(hemera_prctl_safe_options[0]); i++) {
        fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 1,
                hemera_prctl_safe_options[i]);
        fb_emit(fb, BPF_RET | BPF_K, 0, 0, SECCOMP_RET_ALLOW);
    }

    prctl_ambient_jump = fb->count;
    fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 0,
            (unsigned int)PR_CAP_AMBIENT);
    fb_emit(fb, BPF_LD | BPF_W | BPF_ABS, 0, 0,
            (unsigned int)offsetof(struct seccomp_data, args[1]));
    fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 1,
            (unsigned int)PR_CAP_AMBIENT_IS_SET);
    fb_emit(fb, BPF_RET | BPF_K, 0, 0, SECCOMP_RET_ALLOW);
    fb_emit(fb, BPF_RET | BPF_K, 0, 0,
            SECCOMP_RET_ERRNO | ((unsigned int)EPERM & SECCOMP_RET_DATA));
    if (fb_patch_jump(fb, prctl_ambient_jump, 0, 4) != 0)
        return -1;

    fb_emit(fb, BPF_RET | BPF_K, 0, 0,
            SECCOMP_RET_ERRNO | ((unsigned int)EPERM & SECCOMP_RET_DATA));

    /* Non-prctl syscalls skip from the JEQ to the allowlist below. */
    if (fb_patch_jump(fb, prctl_jump, 0,
                      (long)(fb->count - (prctl_jump + 1))) != 0)
        return -1;

    for (i = 0; i < sizeof(hemera_basic_allowlist) /
                    sizeof(hemera_basic_allowlist[0]); i++) {
        fb_emit(fb, BPF_JMP | BPF_JEQ | BPF_K, 0, 1,
                (unsigned int)hemera_basic_allowlist[i]);
        fb_emit(fb, BPF_RET | BPF_K, 0, 0, SECCOMP_RET_ALLOW);
    }

    fb_emit(fb, BPF_RET | BPF_K, 0, 0, SECCOMP_RET_KILL_PROCESS);

    if (fb->overflow || fb->count > BPF_MAXINSNS ||
        fb->count > (size_t)USHRT_MAX)
        return -1;
    return 0;
}

int sandbox_install_seccomp_basic(void)
{
    struct hemera_filter_builder fb;
    struct sock_fprog prog;

    if (build_basic_filter(&fb) != 0) {
        fprintf(stderr, "hemesandbox: internal error building seccomp filter\n");
        errno = EINVAL;
        return -1;
    }

    /* no_new_privs is mandatory for unprivileged seccomp filter installation
     * and also guarantees execve() cannot add privileges. */
    if (prctl(PR_SET_NO_NEW_PRIVS, 1UL, 0UL, 0UL, 0UL) != 0) {
        int saved = errno;
        fprintf(stderr,
                "hemesandbox: prctl(PR_SET_NO_NEW_PRIVS) before seccomp "
                "failed: %s\n", strerror(saved));
        errno = saved;
        return -1;
    }

    prog.len = (unsigned short)fb.count;
    prog.filter = fb.insn;
    if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog, 0UL, 0UL) != 0) {
        int saved = errno;
        fprintf(stderr,
                "hemesandbox: prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER) "
                "failed: %s\n", strerror(saved));
        errno = saved;
        return -1;
    }

    return 0;
}
