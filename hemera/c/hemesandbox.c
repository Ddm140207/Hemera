/*
 * hemesandbox - launch a Hemera actor adapter inside a process sandbox.
 *
 * The daemon spawns this helper with pipes on stdin/stdout/stderr.  We keep
 * those descriptors inherited, wait for the sandboxed program, and exit with
 * its status (or 125/126/127 for setup/exec failures).
 *
 * Default sandbox:
 *   user + mount + pid + net + uts + ipc namespaces, hostname "hemera-cell",
 *   private mount propagation, all capabilities dropped, no_new_privs,
 *   rlimits, Landlock filesystem write-jail on --workspace, delegated cgroup
 *   v2 limits, and the "basic" seccomp allowlist.
 *
 * --no-sandbox:
 *   skips namespaces, capability drop, Landlock, and seccomp; applies rlimits
 *   and (unless --no-cgroup) cgroup limits, then exec (debugging aid, not a
 *   security boundary).
 */
#define _GNU_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include "sandbox_cgroup.h"
#include "sandbox_fs.h"
#include "sandbox_ns.h"
#include "sandbox_policy.h"

#define HEMESANDBOX_EXIT_SETUP 125
#define HEMESANDBOX_EXIT_NOEXEC 126
#define HEMESANDBOX_EXIT_NOTFOUND 127

enum hemesandbox_seccomp {
    SECCOMP_OPT_NONE = 0,
    SECCOMP_OPT_BASIC = 1
};

struct hemesandbox_options {
    const char *workspace;
    int no_sandbox;
    long max_as_mb;
    long max_pids;
    long cpu_secs;
    enum hemesandbox_seccomp seccomp;
    enum sandbox_fs_jail_mode fs_jail;
    int read_jail;
    const char *read_allow[32];
    int read_allow_count;
    const char *vol_rw[16];
    int vol_rw_count;
    int no_cgroup;
    const char *cgroup_path; /* NULL when cgroup disabled or unavailable */
    char **prog_argv;
};

static void usage(FILE *out)
{
    fprintf(out,
            "Usage: hemesandbox [--workspace DIR] [--no-sandbox] [--max-as-mb N]\n"
            "                   [--max-pids N] [--cpu-secs N] [--seccomp none|basic]\n"
            "                   [--fs-jail auto|strict|off] [--no-cgroup]\n"
            "                   [--read-jail] [--read-allow PATH]...\n"
            "                   [--] PROGRAM [ARGS...]\n");
}

static int parse_nonneg_long(const char *s, long *out)
{
    const char *p;
    char *end = NULL;
    long value;

    if (s == NULL || *s == '\0')
        return -1;
    for (p = s; *p != '\0'; ++p) {
        if (*p < '0' || *p > '9')
            return -1;
    }

    errno = 0;
    value = strtol(s, &end, 10);
    if (errno == ERANGE || end == s || *end != '\0' || value < 0)
        return -1;
    *out = value;
    return 0;
}

/* Matches "--name" (returns *inline_val == NULL) or "--name=value". */
static int match_option(const char *arg, const char *name, const char **inline_val)
{
    size_t n = strlen(name);

    if (strncmp(arg, name, n) != 0)
        return 0;
    if (arg[n] == '\0') {
        *inline_val = NULL;
        return 1;
    }
    if (arg[n] == '=') {
        *inline_val = arg + n + 1;
        return 1;
    }
    return 0;
}

static const char *option_value(const char *inline_val, int *index, int argc,
                                char **argv, const char *name)
{
    if (inline_val != NULL)
        return inline_val;
    if (*index + 1 >= argc) {
        fprintf(stderr, "hemesandbox: option '%s' requires an argument\n", name);
        return NULL;
    }
    ++*index;
    return argv[*index];
}

/* Returns 0 on success, or 125 after printing a diagnostic (if print_errors). */
static int parse_args(int argc, char **argv, struct hemesandbox_options *opt,
                      int print_errors)
{
    int i;

    memset(opt, 0, sizeof(*opt));
    opt->seccomp = SECCOMP_OPT_BASIC;
    opt->max_pids = 4096;
    opt->fs_jail = SANDBOX_FS_JAIL_AUTO;

    for (i = 1; i < argc; ++i) {
        const char *arg = argv[i];
        const char *inline_val = NULL;
        const char *val;

        if (strcmp(arg, "--") == 0) {
            ++i;
            break;
        }
        if (arg[0] != '-' || arg[1] == '\0')
            break; /* PROGRAM starts here */

        if (strcmp(arg, "--no-sandbox") == 0) {
            opt->no_sandbox = 1;
            continue;
        }

        if (strcmp(arg, "--no-cgroup") == 0) {
            opt->no_cgroup = 1;
            continue;
        }

        if (match_option(arg, "--volume", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--volume");
            if (val == NULL) {
                if (print_errors)
                    usage(stderr);
                return HEMESANDBOX_EXIT_SETUP;
            }
            if (opt->vol_rw_count >= 16) {
                if (print_errors) {
                    fprintf(stderr, "hemesandbox: too many --volume paths (max 16)\n");
                    usage(stderr);
                }
                return HEMESANDBOX_EXIT_SETUP;
            }
            opt->vol_rw[opt->vol_rw_count++] = val;
            continue;
        }

        if (match_option(arg, "--volume-ro", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--volume-ro");
            if (val == NULL) {
                if (print_errors)
                    usage(stderr);
                return HEMESANDBOX_EXIT_SETUP;
            }
            if (opt->read_allow_count >= 32) {
                if (print_errors) {
                    fprintf(stderr, "hemesandbox: too many --volume-ro/--read-allow paths (max 32)\n");
                    usage(stderr);
                }
                return HEMESANDBOX_EXIT_SETUP;
            }
            opt->read_allow[opt->read_allow_count++] = val;
            continue;
        }

        if (strcmp(arg, "--read-jail") == 0) {
            opt->read_jail = 1;
            continue;
        }

        if (match_option(arg, "--read-allow", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--read-allow");
            if (val == NULL) {
                if (print_errors)
                    usage(stderr);
                return HEMESANDBOX_EXIT_SETUP;
            }
            if (opt->read_allow_count >= 32) {
                if (print_errors) {
                    fprintf(stderr, "hemesandbox: too many --read-allow paths (max 32)\n");
                    usage(stderr);
                }
                return HEMESANDBOX_EXIT_SETUP;
            }
            opt->read_allow[opt->read_allow_count++] = val;
            continue;
        }

        if (match_option(arg, "--fs-jail", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--fs-jail");
            if (val == NULL) {
                if (print_errors)
                    usage(stderr);
                return HEMESANDBOX_EXIT_SETUP;
            }
            if (strcmp(val, "auto") == 0) {
                opt->fs_jail = SANDBOX_FS_JAIL_AUTO;
            } else if (strcmp(val, "strict") == 0) {
                opt->fs_jail = SANDBOX_FS_JAIL_STRICT;
            } else if (strcmp(val, "off") == 0) {
                opt->fs_jail = SANDBOX_FS_JAIL_OFF;
            } else {
                if (print_errors) {
                    fprintf(stderr,
                            "hemesandbox: invalid --fs-jail value '%s' (expected auto|strict|off)\n",
                            val);
                    usage(stderr);
                }
                return HEMESANDBOX_EXIT_SETUP;
            }
            continue;
        }

        if (match_option(arg, "--workspace", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--workspace");
            if (val == NULL) {
                if (print_errors)
                    usage(stderr);
                return HEMESANDBOX_EXIT_SETUP;
            }
            opt->workspace = val;
            continue;
        }

        /* --memory-mb is accepted as a compatibility alias used by runtime.blood. */
        if (match_option(arg, "--max-as-mb", &inline_val) ||
            match_option(arg, "--memory-mb", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--max-as-mb");
            if (val == NULL || parse_nonneg_long(val, &opt->max_as_mb) != 0) {
                if (print_errors) {
                    fprintf(stderr, "hemesandbox: invalid --max-as-mb value '%s'\n",
                            val != NULL ? val : "");
                    usage(stderr);
                }
                return HEMESANDBOX_EXIT_SETUP;
            }
            continue;
        }

        /* --pids-max is accepted as a compatibility alias used by runtime.blood. */
        if (match_option(arg, "--max-pids", &inline_val) ||
            match_option(arg, "--pids-max", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--max-pids");
            if (val == NULL || parse_nonneg_long(val, &opt->max_pids) != 0) {
                if (print_errors) {
                    fprintf(stderr, "hemesandbox: invalid --max-pids value '%s'\n",
                            val != NULL ? val : "");
                    usage(stderr);
                }
                return HEMESANDBOX_EXIT_SETUP;
            }
            continue;
        }

        if (match_option(arg, "--cpu-secs", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--cpu-secs");
            if (val == NULL || parse_nonneg_long(val, &opt->cpu_secs) != 0) {
                if (print_errors) {
                    fprintf(stderr, "hemesandbox: invalid --cpu-secs value '%s'\n",
                            val != NULL ? val : "");
                    usage(stderr);
                }
                return HEMESANDBOX_EXIT_SETUP;
            }
            continue;
        }

        if (match_option(arg, "--seccomp", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv, "--seccomp");
            if (val == NULL) {
                if (print_errors)
                    usage(stderr);
                return HEMESANDBOX_EXIT_SETUP;
            }
            if (strcmp(val, "none") == 0) {
                opt->seccomp = SECCOMP_OPT_NONE;
            } else if (strcmp(val, "basic") == 0) {
                opt->seccomp = SECCOMP_OPT_BASIC;
            } else {
                if (print_errors) {
                    fprintf(stderr,
                            "hemesandbox: invalid --seccomp value '%s' (expected none|basic)\n",
                            val);
                    usage(stderr);
                }
                return HEMESANDBOX_EXIT_SETUP;
            }
            continue;
        }

        if (print_errors) {
            fprintf(stderr, "hemesandbox: unknown option '%s'\n", arg);
            usage(stderr);
        }
        return HEMESANDBOX_EXIT_SETUP;
    }

    if (i >= argc) {
        if (print_errors) {
            fprintf(stderr, "hemesandbox: missing PROGRAM\n");
            usage(stderr);
        }
        return HEMESANDBOX_EXIT_SETUP;
    }

    opt->prog_argv = &argv[i];
    return 0;
}

static int status_to_exit_code(int status)
{
    if (WIFEXITED(status))
        return WEXITSTATUS(status);
    if (WIFSIGNALED(status))
        return 128 + WTERMSIG(status);
    return HEMESANDBOX_EXIT_SETUP;
}

static int trace_enabled(void)
{
    const char *value = getenv("HEMERA_SANDBOX_TRACE");

    return value != NULL && *value != '\0' && strcmp(value, "0") != 0;
}

/*
 * True when this process already lives inside the user systemd slice
 * (/user.slice/user-<uid>.slice/...), i.e. inside the delegated cgroup
 * subtree.  This is only used to decide whether a cgroup re-exec is needed;
 * cgroup base detection itself always tries the configured candidate paths.
 */
static int cgroup_self_in_delegated_subtree(void)
{
    char prefix[128];
    char line[4096];
    size_t prefix_len;
    FILE *fp;
    int found = 0;

    snprintf(prefix, sizeof(prefix), "/user.slice/user-%lu.slice/",
             (unsigned long)geteuid());
    prefix_len = strlen(prefix);

    fp = fopen("/proc/self/cgroup", "r");
    if (fp == NULL)
        return 0;
    while (fgets(line, sizeof(line), fp) != NULL) {
        char *path;

        if (strncmp(line, "0::", 3) != 0)
            continue;
        path = line + 3;
        path[strcspn(path, "\r\n")] = '\0';
        if (strncmp(path, prefix, prefix_len) == 0)
            found = 1;
        break;
    }
    fclose(fp);
    return found;
}

/* Probe whether `systemd-run --user --scope` works in this session. */
static int systemd_run_probe(void)
{
    pid_t pid;
    int status;

    pid = fork();
    if (pid < 0)
        return 0;
    if (pid == 0) {
        int devnull = open("/dev/null", O_RDWR | O_CLOEXEC);

        if (devnull >= 0) {
            (void)dup2(devnull, STDIN_FILENO);
            (void)dup2(devnull, STDOUT_FILENO);
            (void)dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO)
                close(devnull);
        }
        execlp("systemd-run", "systemd-run", "--user", "--scope", "--quiet",
               "true", (char *)NULL);
        _exit(127);
    }

    for (;;) {
        pid_t waited = waitpid(pid, &status, 0);

        if (waited == pid)
            break;
        if (waited < 0 && errno == EINTR)
            continue;
        return 0;
    }
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

/*
 * Re-exec this helper as a child process inside a transient user systemd scope
 * (`systemd-run --user --scope`).  systemd-run moves itself (same PID, same
 * parent) into user@<uid>.service/app.slice/run-*.scope and execs the command,
 * so PDEATHSIG relative to the original parent and waitpid status propagation
 * keep working.  The child carries HEMERA_SANDBOX_CGROUP_REEXEC=1 to prevent
 * recursion.  Returns the child's exit status, or -1 if the fork/alloc failed.
 */
static int reexec_via_systemd_run(int argc, char **argv, pid_t main_pid,
                                  const char *self_exe)
{
    char **new_argv;
    pid_t pid;
    int status;
    int i;
    int n = 0;

    new_argv = calloc((size_t)argc + 6, sizeof(char *));
    if (new_argv == NULL)
        return -1;
    new_argv[n++] = "systemd-run";
    new_argv[n++] = "--user";
    new_argv[n++] = "--scope";
    new_argv[n++] = "--quiet";
    new_argv[n++] = (char *)self_exe;
    for (i = 1; i < argc; i++)
        new_argv[n++] = argv[i];
    new_argv[n] = NULL;

    pid = fork();
    if (pid < 0) {
        free(new_argv);
        return -1;
    }
    if (pid == 0) {
        if (prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0) != 0)
            _exit(HEMESANDBOX_EXIT_SETUP);
        if (getppid() != main_pid)
            _exit(HEMESANDBOX_EXIT_SETUP);
        setenv("HEMERA_SANDBOX_CGROUP_REEXEC", "1", 1);
        execvp("systemd-run", new_argv);
        _exit(127);
    }
    free(new_argv);

    for (;;) {
        pid_t waited = waitpid(pid, &status, 0);

        if (waited == pid)
            break;
        if (waited < 0 && errno == EINTR)
            continue;
        fprintf(stderr, "hemesandbox: waitpid(%ld) for cgroup re-exec: %s\n",
                (long)pid, strerror(errno));
        return HEMESANDBOX_EXIT_SETUP;
    }
    return status_to_exit_code(status);
}

static const char *cgroup_trace_value(const struct hemesandbox_options *opt)
{
    if (opt->no_cgroup)
        return "off";
    if (opt->cgroup_path != NULL && opt->cgroup_path[0] != '\0')
        return opt->cgroup_path;
    return "skipped";
}

static void emit_trace(int sandboxed, int pid_namespace,
                       const char *landlock_value, const char *cgroup_value)
{
    char hostname[256];
    pid_t pid;
    pid_t ppid;

    hostname[0] = '\0';
    if (gethostname(hostname, sizeof(hostname) - 1) != 0)
        snprintf(hostname, sizeof(hostname), "unknown");
    hostname[sizeof(hostname) - 1] = '\0';

    pid = getpid();
    ppid = getppid();
    fprintf(stderr,
            "hemesandbox: trace: sandbox=%s hostname=%s pid=%ld ppid=%ld pidns=%s landlock=%s cgroup=%s\n",
            sandboxed ? "on" : "off", hostname, (long)pid, (long)ppid,
            (pid_namespace && pid == 1) ? "yes" : "no",
            landlock_value, cgroup_value);
}

static void apply_workspace_or_die(const char *workspace)
{
    if (workspace == NULL)
        return;
    if (chdir(workspace) != 0) {
        fprintf(stderr, "hemesandbox: chdir '%s': %s\n", workspace, strerror(errno));
        _exit(HEMESANDBOX_EXIT_SETUP);
    }
}

static void exec_program_or_die(char *const argv[])
{
    int saved_errno;

    execvp(argv[0], argv);
    saved_errno = errno;
    fprintf(stderr, "hemesandbox: exec '%s': %s\n", argv[0], strerror(saved_errno));
    if (saved_errno == ENOENT || saved_errno == ENOTDIR)
        _exit(HEMESANDBOX_EXIT_NOTFOUND);
    _exit(HEMESANDBOX_EXIT_NOEXEC);
}

/* Runs in the forked intermediate child.  Never returns. */
static void run_intermediate(const struct hemesandbox_options *opt_in, pid_t main_pid)
{
    struct hemesandbox_options opt = *opt_in;
    struct sandbox_limits limits;
    pid_t grandchild;
    int status;
    int cgroup_active;

    /* If the helper's parent disappears, take the whole sandbox with us. */
    if (prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0) != 0) {
        fprintf(stderr, "hemesandbox: prctl(PR_SET_PDEATHSIG): %s\n", strerror(errno));
        _exit(HEMESANDBOX_EXIT_SETUP);
    }
    if (getppid() != main_pid)
        _exit(HEMESANDBOX_EXIT_SETUP);

    limits.max_as_mb = opt.max_as_mb;
    limits.max_pids = opt.max_pids;
    limits.cpu_secs = opt.cpu_secs;
    cgroup_active = (opt.cgroup_path != NULL && opt.cgroup_path[0] != '\0');

    /*
     * Attach this supervisor to the delegated cgroup before unshare(CLONE_NEWUSER)
     * and before forking PID 1; the grandchild and all adapter descendants then
     * inherit the cgroup from birth.
     *
     * cgroup v2 migration checks write access at the common ancestor of the
     * source and destination cgroups.  When hemesandbox is launched from
     * outside the delegated subtree (e.g. /init.scope in WSL), even host uid
     * 1000 gets EACCES writing cgroup.procs here.  In that case skip cgroups
     * gracefully instead of failing the sandbox; the main process still
     * removes the empty cgroup directory at exit.
     */
    if (cgroup_active) {
        if (sandbox_cgroup_attach_pid(opt.cgroup_path, (long)getpid()) != 0) {
            opt.cgroup_path = NULL;
            cgroup_active = 0;
        }
    }

    if (opt.no_sandbox) {
        /* Debug mode: namespaces, capability drop, Landlock and seccomp are
         * skipped; rlimits and (when migration is possible) cgroup limits
         * still apply. */
        if (sandbox_apply_limits(&limits) != 0) {
            fprintf(stderr, "hemesandbox: failed to apply rlimits\n");
            _exit(HEMESANDBOX_EXIT_SETUP);
        }
        apply_workspace_or_die(opt.workspace);
        if (trace_enabled())
            emit_trace(0, 0, "off", cgroup_trace_value(&opt));
        exec_program_or_die(opt.prog_argv);
    }

    if (sandbox_enter_namespaces() != 0) {
        fprintf(stderr, "hemesandbox: failed to enter sandbox namespaces\n");
        _exit(HEMESANDBOX_EXIT_SETUP);
    }

    grandchild = sandbox_fork_pid1();
    if (grandchild < 0) {
        fprintf(stderr, "hemesandbox: fork pid1: %s\n", strerror(errno));
        _exit(HEMESANDBOX_EXIT_SETUP);
    }

    if (grandchild == 0) {
        /* PID 1 in the new PID namespace. */
        if (sandbox_drop_caps() != 0) {
            fprintf(stderr, "hemesandbox: failed to drop capabilities\n");
            _exit(HEMESANDBOX_EXIT_SETUP);
        }
        if (sandbox_apply_limits(&limits) != 0) {
            fprintf(stderr, "hemesandbox: failed to apply rlimits\n");
            _exit(HEMESANDBOX_EXIT_SETUP);
        }

        {
            struct sandbox_fs_jail_result fs_res;

            /* Landlock must be applied after no_new_privs (set by
             * sandbox_drop_caps) and before seccomp/exec.  Resolve the
             * workspace before chdir() so relative paths still work. */
            if (sandbox_fs_apply_jail_ex(opt.workspace, opt.fs_jail,
                                         opt.read_jail, opt.read_allow,
                                         opt.read_allow_count,
                                         opt.vol_rw, opt.vol_rw_count,
                                         &fs_res) != 0) {
                fprintf(stderr, "hemesandbox: failed to apply filesystem jail\n");
                _exit(HEMESANDBOX_EXIT_SETUP);
            }
            apply_workspace_or_die(opt.workspace);
            if (trace_enabled()) {
                char landlock_buf[32];

                if (fs_res.enforced) {
                    snprintf(landlock_buf, sizeof(landlock_buf), "%d",
                             fs_res.abi);
                } else {
                    snprintf(landlock_buf, sizeof(landlock_buf), "%s",
                             fs_res.status != NULL ? fs_res.status : "off");
                }
                emit_trace(1, 1, landlock_buf, cgroup_trace_value(&opt));
            }
        }

        if (opt.seccomp == SECCOMP_OPT_BASIC &&
            sandbox_install_seccomp_basic() != 0) {
            fprintf(stderr, "hemesandbox: failed to install seccomp filter\n");
            _exit(HEMESANDBOX_EXIT_SETUP);
        }
        exec_program_or_die(opt.prog_argv);
    }

    /* Intermediate: wait for PID 1 and mirror exit code or 128+signal. */
    for (;;) {
        pid_t waited = waitpid(grandchild, &status, 0);

        if (waited == grandchild)
            break;
        if (waited < 0 && errno == EINTR)
            continue;
        fprintf(stderr, "hemesandbox: waitpid(%ld): %s\n", (long)grandchild,
                strerror(errno));
        _exit(HEMESANDBOX_EXIT_SETUP);
    }

    _exit(status_to_exit_code(status));
}

int main(int argc, char **argv)
{
    struct hemesandbox_options opt;
    struct stat st;
    char cgroup_path[PATH_MAX];
    int cgroup_active = 0;
    pid_t original_parent;
    pid_t main_pid;
    pid_t intermediate;
    int status;
    int rc;

    /*
     * Die with the process that spawned us (the Hemera daemon).
     *
     * PDEATHSIG is cleared on fork and is not inherited across exec, so every
     * process in the chain arms its own: main against the daemon, the
     * intermediate supervisor against main (run_intermediate), and the PID 1
     * grandchild against the intermediate (sandbox_fork_pid1).  If the daemon
     * is SIGKILLed, SIGKILL cascades through the whole tree: daemon -> main ->
     * intermediate -> PID 1/adapter.  The getppid() re-check closes the race
     * where the parent died between our fork/exec and the prctl() call.
     */
    original_parent = getppid();
    if (prctl(PR_SET_PDEATHSIG, SIGKILL, 0, 0, 0) != 0) {
        fprintf(stderr, "hemesandbox: prctl(PR_SET_PDEATHSIG): %s\n",
                strerror(errno));
        return HEMESANDBOX_EXIT_SETUP;
    }
    if (getppid() != original_parent) {
        fprintf(stderr, "hemesandbox: parent exited during startup\n");
        return HEMESANDBOX_EXIT_SETUP;
    }

    rc = parse_args(argc, argv, &opt, 1);
    if (rc != 0)
        return rc;

    if (opt.workspace != NULL) {
        if (stat(opt.workspace, &st) != 0) {
            fprintf(stderr, "hemesandbox: workspace '%s': %s\n", opt.workspace,
                    strerror(errno));
            return HEMESANDBOX_EXIT_SETUP;
        }
        if (!S_ISDIR(st.st_mode)) {
            fprintf(stderr, "hemesandbox: workspace '%s': not a directory\n",
                    opt.workspace);
            return HEMESANDBOX_EXIT_SETUP;
        }
    }

    main_pid = getpid();

    /*
     * cgroup v2 delegation context.  A process launched from WSL's /init.scope
     * cannot be migrated unprivileged into user@<uid>.service (cgroup v2 checks
     * write access at the common ancestor of source and destination).  When
     * cgroups are enabled and we are outside the user slice, re-exec this
     * helper once inside a transient `systemd-run --user --scope`; the new
     * process has the same PID and parent (so PDEATHSIG and exit status still
     * work) and can migrate into its own hemera-* cgroup.  If systemd-run is
     * unavailable or fails to probe, fall through: cgroup attachment later
     * skips gracefully.
     */
    {
        int cgroup_reexec_done = 0;
        const char *reexec_env = getenv("HEMERA_SANDBOX_CGROUP_REEXEC");

        if (reexec_env != NULL && strcmp(reexec_env, "1") == 0) {
            cgroup_reexec_done = 1;
            unsetenv("HEMERA_SANDBOX_CGROUP_REEXEC");
        }

        if (!opt.no_cgroup && !cgroup_reexec_done &&
            !cgroup_self_in_delegated_subtree() && systemd_run_probe()) {
            char self_exe[PATH_MAX];
            ssize_t len = readlink("/proc/self/exe", self_exe,
                                   sizeof(self_exe) - 1);

            if (len > 0) {
                int reexec_rc;

                self_exe[len] = '\0';
                reexec_rc = reexec_via_systemd_run(argc, argv, main_pid,
                                                   self_exe);
                if (reexec_rc >= 0)
                    return reexec_rc;
            }
        }
    }

    /*
     * cgroup v2 enforcement: create the delegated cgroup and write its limits
     * before forking any sandboxed process.  If no writable delegated base is
     * available, enforcement is gracefully skipped (cgroup_active remains 0).
     */
    cgroup_path[0] = '\0';
    if (!opt.no_cgroup) {
        struct sandbox_cgroup_limits cg_limits;

        cg_limits.memory_mb = opt.max_as_mb;
        cg_limits.pids_max = opt.max_pids;
        if (sandbox_cgroup_create(&cg_limits, cgroup_path, sizeof(cgroup_path),
                                  &cgroup_active) != 0) {
            fprintf(stderr, "hemesandbox: failed to create cgroup\n");
            return HEMESANDBOX_EXIT_SETUP;
        }
        if (cgroup_active)
            opt.cgroup_path = cgroup_path;
    }

    intermediate = fork();
    if (intermediate < 0) {
        fprintf(stderr, "hemesandbox: fork: %s\n", strerror(errno));
        sandbox_cgroup_destroy(opt.cgroup_path);
        return HEMESANDBOX_EXIT_SETUP;
    }
    if (intermediate == 0)
        run_intermediate(&opt, main_pid);

    for (;;) {
        pid_t waited = waitpid(intermediate, &status, 0);

        if (waited == intermediate)
            break;
        if (waited < 0 && errno == EINTR)
            continue;
        fprintf(stderr, "hemesandbox: waitpid(%ld): %s\n", (long)intermediate,
                strerror(errno));
        sandbox_cgroup_destroy(opt.cgroup_path);
        return HEMESANDBOX_EXIT_SETUP;
    }

    sandbox_cgroup_destroy(opt.cgroup_path);
    return status_to_exit_code(status);
}
