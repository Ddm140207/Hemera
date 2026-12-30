#ifndef HEMERA_SANDBOX_POLICY_H
#define HEMERA_SANDBOX_POLICY_H

struct sandbox_limits {
    long max_as_mb; /* <= 0 means unset */
    long max_pids;  /* <= 0 means default 4096 */
    long cpu_secs;  /* <= 0 means unset */
};

/* Apply RLIMIT_CORE=0, RLIMIT_NOFILE=min(1024, current hard), RLIMIT_NPROC=max_pids
 * (default 4096), RLIMIT_AS if max_as_mb>0, RLIMIT_CPU if cpu_secs>0.
 * Returns 0 on success, -1 on failure with diagnostic on stderr. */
int sandbox_apply_limits(const struct sandbox_limits *lim);

/* Drop all capabilities (bounding set + ambient + effective/permitted/inheritable)
 * and set PR_SET_NO_NEW_PRIVS. Callable both inside a user namespace as uid 0
 * and from an unprivileged no-sandbox process where some drops may be unavailable.
 * Returns 0 on success, -1 on critical failure with stderr diagnostic. */
int sandbox_drop_caps(void);

/* Install the x86_64 seccomp-bpf basic allowlist filter via
 * prctl(PR_SET_SECCOMP, SECCOMP_MODE_FILTER, &prog) (after ensuring no_new_privs).
 * Returns 0 on success, -1 with errno + stderr diagnostic on failure. */
int sandbox_install_seccomp_basic(void);

#endif
