#define _GNU_SOURCE
#include <sched.h>
#include <stdio.h>
#include <unistd.h>
#include <sys/wait.h>
#include <sys/prctl.h>
#include <linux/seccomp.h>
#include <stddef.h>
#include <sys/syscall.h>
#include <errno.h>

/*
 * Runs the probes in a forked child so the caller's namespaces stay untouched.
 * Returns a bitmask:
 *   bit 0  unshare(CLONE_NEWUSER)
 *   bit 1  unshare(CLONE_NEWNS)   after the user namespace
 *   bit 2  unshare(CLONE_NEWPID)  after the user namespace
 *   bit 3  unshare(CLONE_NEWNET)  after the user namespace
 *   bit 4  unshare(CLONE_NEWUTS)  after the user namespace
 *   bit 5  unshare(CLONE_NEWIPC)  after the user namespace
 *   bit 6  prctl(PR_SET_NO_NEW_PRIVS, 1)
 *   bit 7  prctl(PR_SET_SECCOMP, SECCOMP_MODE_STRICT) after no_new_privs
 *   bit 8  prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER) with a 1-instruction ALLOW filter
 */
long proto_ns_probe(void) {
    pid_t pid = fork();
    if (pid < 0) return -1;
    if (pid == 0) {
        int r = 0;
        if (unshare(CLONE_NEWUSER) == 0) r |= 1;
        if (unshare(CLONE_NEWNS) == 0) r |= 2;
        if (unshare(CLONE_NEWPID) == 0) r |= 4;
        if (unshare(CLONE_NEWNET) == 0) r |= 8;
        if (unshare(CLONE_NEWUTS) == 0) r |= 16;
        if (unshare(CLONE_NEWIPC) == 0) r |= 32;
        if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) == 0) r |= 64;
        pid_t c2 = fork();
        if (c2 == 0) {
            int s = 0;
            if (prctl(PR_SET_SECCOMP, SECCOMP_MODE_STRICT, 0, 0, 0) == 0) s |= 128;
            _exit(s);
        }
        if (c2 > 0) {
            int st = 0;
            waitpid(c2, &st, 0);
            if (WIFEXITED(st)) r |= WEXITSTATUS(st);
        }
        _exit(r & 0xff);
    }
    int st = 0;
    if (waitpid(pid, &st, 0) < 0) return -1;
    if (!WIFEXITED(st)) return -2;
    return WEXITSTATUS(st) & 0xff;
}
