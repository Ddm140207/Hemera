#ifndef HEMERA_SANDBOX_FS_H
#define HEMERA_SANDBOX_FS_H

enum sandbox_fs_jail_mode {
    SANDBOX_FS_JAIL_AUTO = 0,   /* enforce only when --workspace is given */
    SANDBOX_FS_JAIL_STRICT = 1, /* always enforce; no workspace => read-only */
    SANDBOX_FS_JAIL_OFF = 2     /* disabled */
};

struct sandbox_fs_jail_result {
    int abi;            /* Landlock ABI reported by the kernel, 0 if not detected */
    int enforced;       /* 1 after landlock_restrict_self() succeeded */
    const char *status; /* "enforced", "skipped", "off", or "unsupported" */
};

/*
 * Apply the Landlock filesystem write-jail in the current process.
 *
 * Rules when enforced:
 *   - "/" allows EXECUTE | READ_FILE | READ_DIR only;
 *   - the --workspace directory (and its realpath) allows all handled rights;
 *   - "/dev/null" allows WRITE_FILE | READ_FILE | TRUNCATE when the kernel
 *     accepts a file rule (failure to add this optional rule is ignored).
 *
 * Requires PR_SET_NO_NEW_PRIVS to already be set (sandbox_drop_caps() does it).
 * AUTO without a workspace is skipped.  STRICT without a workspace enforces a
 * read-only filesystem.  ENOSYS/EOPNOTSUPP from the Landlock ABI query is a
 * graceful skip with status "unsupported".
 *
 * Returns 0 on success (including graceful skip), -1 on a real setup failure
 * after printing a diagnostic to stderr.
 */
int sandbox_fs_apply_jail(const char *workspace,
                          enum sandbox_fs_jail_mode mode,
                          struct sandbox_fs_jail_result *result);

/*
 * Extended Landlock policy.  When read_jail != 0 the host-wide "/" read/exec
 * rule is replaced by read/exec rules for the allow list (workspace and
 * /dev/null are always added), restricting reads to explicitly allowed trees.
 */
int sandbox_fs_apply_jail_ex(const char *workspace,
                             enum sandbox_fs_jail_mode mode,
                             int read_jail,
                             const char *const *allow_paths,
                             int allow_count,
                             const char *const *rw_paths,
                             int rw_count,
                             struct sandbox_fs_jail_result *result);

#endif /* HEMERA_SANDBOX_FS_H */
