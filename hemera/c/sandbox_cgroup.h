#ifndef HEMERA_SANDBOX_CGROUP_H
#define HEMERA_SANDBOX_CGROUP_H

#include <stddef.h>

struct sandbox_cgroup_limits {
    long memory_mb; /* <= 0 means no memory.max limit */
    long pids_max;  /* <= 0 means default 4096 */
};

/*
 * Create a delegated cgroup v2 directory <base>/hemera-<pid>-<seq> and write
 * its limits.  Candidates, in order:
 *   $HEMERA_CGROUP_BASE (if non-empty),
 *   /sys/fs/cgroup/user.slice/user-<uid>.slice/user@<uid>.service,
 *   /sys/fs/cgroup/user.slice/user-<uid>.slice/user@<uid>.service/app.slice,
 *   /sys/fs/cgroup/user.slice/user-<uid>.slice.
 *
 * The first candidate where mkdir succeeds and the required limit files
 * (memory.max when memory_mb > 0, and pids.max) can be written is used.
 * memory.swap.max=0 and memory.oom.group=1 are best-effort.  If no candidate
 * works, cgroup enforcement is gracefully skipped.
 *
 * Returns 0 on success (active_out=1 with path_out set, or active_out=0 when
 * skipped) and -1 on an internal error with a diagnostic on stderr.
 */
int sandbox_cgroup_create(const struct sandbox_cgroup_limits *limits,
                          char *path_out, size_t path_size, int *active_out);

/*
 * Write pid (in the caller's PID namespace) into <path>/cgroup.procs.
 * Returns 0 on success, -1 with errno set on failure (quiet: callers treat a
 * migration denial as a graceful cgroup skip).
 */
int sandbox_cgroup_attach_pid(const char *path, long pid);

/*
 * Remove the cgroup directory after the sandboxed processes exit.  Retries
 * briefly on EBUSY/ENOTEMPTY; other errors and final failure are ignored.
 */
void sandbox_cgroup_destroy(const char *path);

#endif /* HEMERA_SANDBOX_CGROUP_H */
