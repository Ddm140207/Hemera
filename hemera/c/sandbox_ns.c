#define _GNU_SOURCE

#include "sandbox_ns.h"

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/prctl.h>
#include <sys/types.h>
#include <unistd.h>

#define SANDBOX_HOSTNAME "hemera-cell"
#define SANDBOX_PID1_EXIT_PDEATHSIG_FAILED 126
#define SANDBOX_PID1_EXIT_PDEATHRACE 125

static void ns_error(const char *what)
{
    fprintf(stderr, "hemesandbox: %s failed: %s\n", what, strerror(errno));
}

static void ns_error_path(const char *op, const char *path)
{
    fprintf(stderr, "hemesandbox: %s %s failed: %s\n", op, path,
            strerror(errno));
}

/* Write the entire buffer, retrying on EINTR and short writes. */
static int write_all(int fd, const char *buf, size_t len)
{
    size_t off = 0;

    while (off < len) {
        ssize_t n = write(fd, buf + off, len - off);

        if (n < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (n == 0) {
            errno = EIO;
            return -1;
        }
        off += (size_t)n;
    }
    return 0;
}

/* Write a short single-line value to a procfs namespace map file. */
static int write_proc_map(const char *path, const char *value)
{
    size_t len = strlen(value);
    int fd;

    fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) {
        ns_error_path("open", path);
        return -1;
    }
    if (write_all(fd, value, len) != 0) {
        int saved_errno = errno;

        close(fd);
        errno = saved_errno;
        ns_error_path("write", path);
        return -1;
    }
    if (close(fd) != 0) {
        ns_error_path("close", path);
        return -1;
    }
    return 0;
}

/* Deny setgroups(2) in the new user namespace so an unprivileged process
 * is allowed to write gid_map. Kernels without the setgroups restriction
 * do not provide the file; treat ENOENT as success. */
static int deny_setgroups(void)
{
    static const char path[] = "/proc/self/setgroups";
    int fd;

    fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0) {
        if (errno == ENOENT)
            return 0;
        ns_error_path("open", path);
        return -1;
    }
    if (write_all(fd, "deny", sizeof("deny") - 1) != 0) {
        int saved_errno = errno;

        close(fd);
        errno = saved_errno;
        ns_error_path("write", path);
        return -1;
    }
    if (close(fd) != 0) {
        ns_error_path("close", path);
        return -1;
    }
    return 0;
}

int sandbox_enter_namespaces(void)
{
    static const char hostname[] = SANDBOX_HOSTNAME;
    uid_t real_uid, eff_uid;
    gid_t real_gid, eff_gid;
    char uid_map[64];
    char gid_map[64];

    /*
     * Record the caller's credentials before unshare(CLONE_NEWUSER):
     * immediately afterwards the outer uid/gid are unmapped in the new
     * namespace (they read back as overflowuid/overflowgid), and the
     * kernel only lets an unprivileged process map the euid/egid it had
     * when the namespace was created.
     */
    real_uid = getuid();
    eff_uid = geteuid();
    real_gid = getgid();
    eff_gid = getegid();
    (void)real_uid;
    (void)real_gid;

    if (snprintf(uid_map, sizeof(uid_map), "0 %lu 1\n",
                 (unsigned long)eff_uid) >= (int)sizeof(uid_map)) {
        errno = EOVERFLOW;
        ns_error("snprintf(uid_map)");
        return -1;
    }
    if (snprintf(gid_map, sizeof(gid_map), "0 %lu 1\n",
                 (unsigned long)eff_gid) >= (int)sizeof(gid_map)) {
        errno = EOVERFLOW;
        ns_error("snprintf(gid_map)");
        return -1;
    }

    /* 1. New user namespace: grants full capabilities in the new userns,
     *    which is what allows the remaining namespaces to be created
     *    without host privileges. */
    if (unshare(CLONE_NEWUSER) != 0) {
        ns_error("unshare(CLONE_NEWUSER)");
        return -1;
    }

    /* 2. Write the uid/gid maps. setgroups must be denied before gid_map
     *    when the writer lacks CAP_SETGID in the parent namespace. */
    if (deny_setgroups() != 0)
        return -1;
    if (write_proc_map("/proc/self/gid_map", gid_map) != 0)
        return -1;
    if (write_proc_map("/proc/self/uid_map", uid_map) != 0)
        return -1;

    /* 3. With "0 <outer> 1" the caller's kuid/kgid now map to 0 in the
     *    namespace, so uid/gid already read back as 0. Normalize anyway
     *    in case credentials were not already root in this namespace. */
    if (getgid() != 0 || getegid() != 0) {
        if (setgid(0) != 0) {
            ns_error("setgid(0)");
            return -1;
        }
    }
    if (getuid() != 0 || geteuid() != 0) {
        if (setuid(0) != 0) {
            ns_error("setuid(0)");
            return -1;
        }
    }

    /* 4. Remaining namespaces, now owned by the new user namespace.
     *    CLONE_NEWPID takes effect for the next forked child, which is
     *    why the PID 1 grandchild is forked by sandbox_fork_pid1(). */
    if (unshare(CLONE_NEWNS | CLONE_NEWPID | CLONE_NEWNET | CLONE_NEWUTS |
                CLONE_NEWIPC) != 0) {
        ns_error("unshare(CLONE_NEWNS|CLONE_NEWPID|CLONE_NEWNET|"
                 "CLONE_NEWUTS|CLONE_NEWIPC)");
        return -1;
    }

    /* 5. Stop mount events from propagating back to the host mount
     *    namespace. No pivot_root/chroot here: the filesystem view stays
     *    shared with the host for this version. */
    if (mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) {
        ns_error("mount(NULL, \"/\", NULL, MS_REC|MS_PRIVATE, NULL)");
        return -1;
    }

    /* 6. Isolate the UTS namespace hostname. */
    if (sethostname(hostname, sizeof(hostname) - 1) != 0) {
        ns_error("sethostname(\"" SANDBOX_HOSTNAME "\")");
        return -1;
    }

    return 0;
}

pid_t sandbox_fork_pid1(void)
{
    pid_t parent_pid;
    pid_t pid;
    int sync_pipe[2];

    /*
     * Parent-death race guard.
     *
     * After unshare(CLONE_NEWPID), the grandchild is PID 1 in the new PID
     * namespace while this process stays in the parent PID namespace. The
     * grandchild therefore cannot see us through getppid(): Linux returns
     * 0 whenever the parent lives in a different PID namespace, whether we
     * are alive or dead. So getppid() alone cannot close the window
     * between fork() and prctl(PR_SET_PDEATHSIG, SIGKILL).
     *
     * A pipe closes it instead. The grandchild closes its copy of the
     * write end, arms PR_SET_PDEATHSIG, then polls the read end for
     * POLLHUP: the write end is still open only while this process lives,
     * and the kernel closes it when this process exits. If the poll
     * reports hangup, this process died before PDEATHSIG was armed and
     * the grandchild exits 125 instead of lingering as an orphaned PID 1.
     *
     * The intermediate keeps sync_pipe[1] open on purpose until it exits
     * (or execs, since it is O_CLOEXEC); the grandchild never inherits it
     * past its own close().
     */
    parent_pid = getpid();
    if (pipe2(sync_pipe, O_CLOEXEC) != 0) {
        ns_error("pipe2(PID 1 parent-death guard)");
        return -1;
    }

    pid = fork();
    if (pid < 0) {
        int saved_errno = errno;

        close(sync_pipe[0]);
        close(sync_pipe[1]);
        errno = saved_errno;
        ns_error("fork(PID 1 grandchild)");
        return -1;
    }

    if (pid == 0) {
        struct pollfd pfd;
        int poll_ret;

        /* Drop our copy of the write end so hangup means "parent is gone". */
        close(sync_pipe[1]);

        if (prctl(PR_SET_PDEATHSIG, SIGKILL) != 0) {
            ns_error("prctl(PR_SET_PDEATHSIG, SIGKILL)");
            _exit(SANDBOX_PID1_EXIT_PDEATHSIG_FAILED);
        }

        pfd.fd = sync_pipe[0];
        pfd.events = POLLIN;
        pfd.revents = 0;
        do {
            poll_ret = poll(&pfd, 1, 0);
        } while (poll_ret < 0 && errno == EINTR);
        if (poll_ret < 0) {
            ns_error("poll(PID 1 parent-death guard)");
            _exit(SANDBOX_PID1_EXIT_PDEATHSIG_FAILED);
        }
        close(sync_pipe[0]);
        if (poll_ret > 0 && (pfd.revents & (POLLHUP | POLLERR | POLLNVAL))) {
            /* Parent already died: PDEATHSIG was armed too late. */
            _exit(SANDBOX_PID1_EXIT_PDEATHRACE);
        }

        /*
         * Same check for the plain case where the parent is in our PID
         * namespace (getpid() != 1): getppid() is meaningful there.
         */
        if (getpid() != 1 && getppid() != parent_pid)
            _exit(SANDBOX_PID1_EXIT_PDEATHRACE);
        return 0;
    }

    /* Intermediate: keep sync_pipe[1] open until exit as described above. */
    close(sync_pipe[0]);
    (void)sync_pipe[1];
    return pid;
}
