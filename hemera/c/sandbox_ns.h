#ifndef HEMERA_SANDBOX_NS_H
#define HEMERA_SANDBOX_NS_H

#include <sys/types.h>

/* Called in the forked intermediate child. Enters a new user namespace,
 * writes setgroups ("deny"), gid_map ("0 <getegid> 1") and uid_map
 * ("0 <geteuid> 1"), ensures uid/gid 0 inside the namespace, enters
 * mount/pid/net/uts/ipc namespaces, makes mount propagation private,
 * and sets hostname to "hemera-cell".
 * Returns 0 on success; on failure prints a clear diagnostic to stderr
 * and returns -1. */
int sandbox_enter_namespaces(void);

/* Forks a grandchild that becomes PID 1 in the new PID namespace.
 * In the grandchild (return value 0): sets PR_SET_PDEATHSIG(SIGKILL),
 * guards against the parent-death race, and returns 0 with
 * stdin/stdout/stderr inherited.
 * In the parent/intermediate: returns the grandchild's pid (>0), or -1
 * on fork error. */
pid_t sandbox_fork_pid1(void);

#endif /* HEMERA_SANDBOX_NS_H */
