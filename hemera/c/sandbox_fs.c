#define _GNU_SOURCE

#include "sandbox_fs.h"

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>
#include <sys/stat.h>

#if defined(__has_include)
# if __has_include(<linux/landlock.h>)
#  include <linux/landlock.h>
#  define HEMERA_HAVE_LANDLOCK_HEADER 1
# endif
#endif

#ifndef HEMERA_HAVE_LANDLOCK_HEADER
struct landlock_ruleset_attr {
    uint64_t handled_access_fs;
};
struct landlock_path_beneath_attr {
    uint64_t allowed_access;
    int32_t parent_fd;
} __attribute__((packed));
#define LANDLOCK_CREATE_RULESET_VERSION (1U << 0)
#define LANDLOCK_RULE_PATH_BENEATH 1
#endif

#ifndef __NR_landlock_create_ruleset
#define __NR_landlock_create_ruleset 444
#endif
#ifndef __NR_landlock_add_rule
#define __NR_landlock_add_rule 445
#endif
#ifndef __NR_landlock_restrict_self
#define __NR_landlock_restrict_self 446
#endif

#ifndef LANDLOCK_ACCESS_FS_EXECUTE
#define LANDLOCK_ACCESS_FS_EXECUTE (1ULL << 0)
#endif
#ifndef LANDLOCK_ACCESS_FS_WRITE_FILE
#define LANDLOCK_ACCESS_FS_WRITE_FILE (1ULL << 1)
#endif
#ifndef LANDLOCK_ACCESS_FS_READ_FILE
#define LANDLOCK_ACCESS_FS_READ_FILE (1ULL << 2)
#endif
#ifndef LANDLOCK_ACCESS_FS_READ_DIR
#define LANDLOCK_ACCESS_FS_READ_DIR (1ULL << 3)
#endif
#ifndef LANDLOCK_ACCESS_FS_REMOVE_DIR
#define LANDLOCK_ACCESS_FS_REMOVE_DIR (1ULL << 4)
#endif
#ifndef LANDLOCK_ACCESS_FS_REMOVE_FILE
#define LANDLOCK_ACCESS_FS_REMOVE_FILE (1ULL << 5)
#endif
#ifndef LANDLOCK_ACCESS_FS_MAKE_CHAR
#define LANDLOCK_ACCESS_FS_MAKE_CHAR (1ULL << 6)
#endif
#ifndef LANDLOCK_ACCESS_FS_MAKE_DIR
#define LANDLOCK_ACCESS_FS_MAKE_DIR (1ULL << 7)
#endif
#ifndef LANDLOCK_ACCESS_FS_MAKE_REG
#define LANDLOCK_ACCESS_FS_MAKE_REG (1ULL << 8)
#endif
#ifndef LANDLOCK_ACCESS_FS_MAKE_SOCK
#define LANDLOCK_ACCESS_FS_MAKE_SOCK (1ULL << 9)
#endif
#ifndef LANDLOCK_ACCESS_FS_MAKE_FIFO
#define LANDLOCK_ACCESS_FS_MAKE_FIFO (1ULL << 10)
#endif
#ifndef LANDLOCK_ACCESS_FS_MAKE_BLOCK
#define LANDLOCK_ACCESS_FS_MAKE_BLOCK (1ULL << 11)
#endif
#ifndef LANDLOCK_ACCESS_FS_MAKE_SYM
#define LANDLOCK_ACCESS_FS_MAKE_SYM (1ULL << 12)
#endif
#ifndef LANDLOCK_ACCESS_FS_REFER
#define LANDLOCK_ACCESS_FS_REFER (1ULL << 13)
#endif
#ifndef LANDLOCK_ACCESS_FS_TRUNCATE
#define LANDLOCK_ACCESS_FS_TRUNCATE (1ULL << 14)
#endif

#define HEMERA_LL_FS_V1_RIGHTS \
    (LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_WRITE_FILE | \
     LANDLOCK_ACCESS_FS_READ_FILE | LANDLOCK_ACCESS_FS_READ_DIR | \
     LANDLOCK_ACCESS_FS_REMOVE_DIR | LANDLOCK_ACCESS_FS_REMOVE_FILE | \
     LANDLOCK_ACCESS_FS_MAKE_CHAR | LANDLOCK_ACCESS_FS_MAKE_DIR | \
     LANDLOCK_ACCESS_FS_MAKE_REG | LANDLOCK_ACCESS_FS_MAKE_SOCK | \
     LANDLOCK_ACCESS_FS_MAKE_FIFO | LANDLOCK_ACCESS_FS_MAKE_BLOCK | \
     LANDLOCK_ACCESS_FS_MAKE_SYM)

#define HEMERA_LL_READ_EXEC \
    (LANDLOCK_ACCESS_FS_EXECUTE | LANDLOCK_ACCESS_FS_READ_FILE | \
     LANDLOCK_ACCESS_FS_READ_DIR)

static int ll_add_path_rule(int ruleset_fd, const char *path,
                            uint64_t allowed_access, int required)
{
    struct landlock_path_beneath_attr attr;
    int parent_fd;
    int saved_errno;

    parent_fd = open(path, O_PATH | O_CLOEXEC);
    if (parent_fd < 0) {
        saved_errno = errno;
        if (required) {
            fprintf(stderr, "hemesandbox: landlock open '%s' failed: %s\n",
                    path, strerror(saved_errno));
            errno = saved_errno;
            return -1;
        }
        return 0;
    }

    memset(&attr, 0, sizeof(attr));
    attr.allowed_access = allowed_access;
    attr.parent_fd = parent_fd;
    if (syscall(__NR_landlock_add_rule, ruleset_fd,
                LANDLOCK_RULE_PATH_BENEATH, &attr, 0) != 0) {
        saved_errno = errno;
        close(parent_fd);
        if (required) {
            fprintf(stderr,
                    "hemesandbox: landlock_add_rule '%s' (access=0x%llx) failed: %s\n",
                    path, (unsigned long long)allowed_access,
                    strerror(saved_errno));
            errno = saved_errno;
            return -1;
        }
        return 0;
    }

    close(parent_fd);
    return 0;
}

int sandbox_fs_apply_jail(const char *workspace,
                          enum sandbox_fs_jail_mode mode,
                          struct sandbox_fs_jail_result *result)
{
    return sandbox_fs_apply_jail_ex(workspace, mode, 0, NULL, 0, NULL, 0, result);
}

int sandbox_fs_apply_jail_ex(const char *workspace,
                             enum sandbox_fs_jail_mode mode,
                             int read_jail,
                             const char *const *allow_paths,
                             int allow_count,
                             const char *const *rw_paths,
                             int rw_count,
                             struct sandbox_fs_jail_result *result)
{
    struct sandbox_fs_jail_result local_result;
    struct landlock_ruleset_attr ruleset_attr;
    char *real_workspace = NULL;
    uint64_t handled;
    uint64_t devnull_access;
    long abi;
    int ruleset_fd;
    int saved_errno;

    if (result == NULL)
        result = &local_result;
    memset(result, 0, sizeof(*result));
    result->status = "off";

    if (mode == SANDBOX_FS_JAIL_OFF)
        return 0;

    if (mode == SANDBOX_FS_JAIL_AUTO && workspace == NULL) {
        result->status = "skipped";
        return 0;
    }

    /* ABI query: flags=LANDLOCK_CREATE_RULESET_VERSION returns the ABI. */
    errno = 0;
    abi = syscall(__NR_landlock_create_ruleset, NULL, 0,
                  LANDLOCK_CREATE_RULESET_VERSION);
    if (abi < 0) {
        saved_errno = errno;
        if (saved_errno == ENOSYS || saved_errno == EOPNOTSUPP) {
            result->status = "unsupported";
            return 0;
        }
        fprintf(stderr, "hemesandbox: landlock ABI query failed: %s\n",
                strerror(saved_errno));
        errno = saved_errno;
        return -1;
    }
    if (abi < 1) {
        result->status = "unsupported";
        return 0;
    }
    result->abi = (int)abi;

    /* Kernel 6.6 reports ABI 3: v1 bits 0..12, v2 adds REFER (13), v3 adds
     * TRUNCATE (14).  Mask to the rights this policy knows how to handle. */
    handled = HEMERA_LL_FS_V1_RIGHTS;
    if (abi >= 2)
        handled |= LANDLOCK_ACCESS_FS_REFER;
    if (abi >= 3)
        handled |= LANDLOCK_ACCESS_FS_TRUNCATE;

    memset(&ruleset_attr, 0, sizeof(ruleset_attr));
    ruleset_attr.handled_access_fs = handled;
    ruleset_fd = (int)syscall(__NR_landlock_create_ruleset, &ruleset_attr,
                              sizeof(ruleset_attr), 0);
    if (ruleset_fd < 0) {
        saved_errno = errno;
        if (saved_errno == ENOSYS || saved_errno == EOPNOTSUPP) {
            result->abi = 0;
            result->status = "unsupported";
            return 0;
        }
        fprintf(stderr, "hemesandbox: landlock_create_ruleset failed: %s\n",
                strerror(saved_errno));
        errno = saved_errno;
        return -1;
    }

    /* (1) Default: the whole filesystem is readable and executable, never
     *     writable.  With read_jail, only the allow-listed trees (plus the
     *     workspace and /dev/null below) are readable/executable. */
    if (!read_jail) {
        if (ll_add_path_rule(ruleset_fd, "/", HEMERA_LL_READ_EXEC, 1) != 0) {
            saved_errno = errno;
            close(ruleset_fd);
            errno = saved_errno;
            return -1;
        }
    } else {
        int ai;
        for (ai = 0; ai < allow_count; ai++) {
            if (allow_paths != NULL && allow_paths[ai] != NULL &&
                allow_paths[ai][0] != '\0') {
                uint64_t racc = HEMERA_LL_READ_EXEC;
                struct stat ast;
                if (stat(allow_paths[ai], &ast) == 0 &&
                    S_ISREG(ast.st_mode)) {
                    racc = LANDLOCK_ACCESS_FS_EXECUTE |
                           LANDLOCK_ACCESS_FS_READ_FILE;
                }
                (void)ll_add_path_rule(ruleset_fd, allow_paths[ai], racc, 0);
            }
        }
    }

    /* (2) The workspace is the only writable directory tree.  Add both the
     *     supplied path and its realpath so operations through symlinks or the
     *     resolved path resolve to the same allowed hierarchy. */
    if (workspace != NULL) {
        real_workspace = realpath(workspace, NULL);
        if (real_workspace == NULL) {
            saved_errno = errno;
            fprintf(stderr, "hemesandbox: realpath('%s') for landlock failed: %s\n",
                    workspace, strerror(saved_errno));
            close(ruleset_fd);
            errno = saved_errno;
            return -1;
        }

        if (ll_add_path_rule(ruleset_fd, workspace, handled, 1) != 0) {
            saved_errno = errno;
            free(real_workspace);
            close(ruleset_fd);
            errno = saved_errno;
            return -1;
        }
        if (strcmp(workspace, real_workspace) != 0 &&
            ll_add_path_rule(ruleset_fd, real_workspace, handled, 1) != 0) {
            saved_errno = errno;
            free(real_workspace);
            close(ruleset_fd);
            errno = saved_errno;
            return -1;
        }
        free(real_workspace);
    }

    /* (2b) Extra read-write volumes (Landlock full access on the given path). */
    if (rw_paths != NULL) {
        int vi;
        for (vi = 0; vi < rw_count; vi++) {
            if (rw_paths[vi] != NULL && rw_paths[vi][0] != '\0') {
                (void)ll_add_path_rule(ruleset_fd, rw_paths[vi], handled, 0);
            }
        }
    }

    /* (3) /dev/null is commonly opened for writing; allow it explicitly.
     *     If the kernel refuses a file rule, keep the read-only "/" rule and
     *     continue (the workspace jail is still intact). */
    devnull_access = (LANDLOCK_ACCESS_FS_WRITE_FILE |
                      LANDLOCK_ACCESS_FS_READ_FILE |
                      LANDLOCK_ACCESS_FS_TRUNCATE) & handled;
    (void)ll_add_path_rule(ruleset_fd, "/dev/null", devnull_access, 0);

    if (syscall(__NR_landlock_restrict_self, ruleset_fd, 0) != 0) {
        saved_errno = errno;
        fprintf(stderr, "hemesandbox: landlock_restrict_self failed: %s\n",
                strerror(saved_errno));
        close(ruleset_fd);
        errno = saved_errno;
        return -1;
    }
    close(ruleset_fd);

    result->enforced = 1;
    result->status = "enforced";
    return 0;
}
