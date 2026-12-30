#define _GNU_SOURCE

#include "sandbox_cgroup.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <time.h>
#include <unistd.h>

#define HEMERA_CGROUP_DEFAULT_PIDS 4096L
#define HEMERA_CGROUP_MAX_CANDIDATES 4
#define HEMERA_CGROUP_MKDIR_ATTEMPTS 64U
#define HEMERA_CGROUP_RMDIR_RETRIES 20

static int write_all_fd(int fd, const char *buf, size_t len)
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

/* Writes text to an existing cgroup file (never creates it). */
static int write_cgroup_file(const char *dir, const char *name,
                             const char *text)
{
    char path[PATH_MAX];
    int fd;
    int saved_errno;
    int n;

    n = snprintf(path, sizeof(path), "%s/%s", dir, name);
    if (n < 0 || (size_t)n >= sizeof(path)) {
        errno = ENAMETOOLONG;
        return -1;
    }

    fd = open(path, O_WRONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;

    if (write_all_fd(fd, text, strlen(text)) != 0) {
        saved_errno = errno;
        close(fd);
        errno = saved_errno;
        return -1;
    }
    if (close(fd) != 0)
        return -1;
    return 0;
}

static void strip_trailing_slashes(char *path)
{
    size_t len = strlen(path);

    while (len > 1 && path[len - 1] == '/') {
        path[len - 1] = '\0';
        len--;
    }
}

static int add_candidate(char candidates[][PATH_MAX], int count, int max,
                         const char *path)
{
    int n;

    if (path == NULL || *path == '\0' || count >= max)
        return count;
    n = snprintf(candidates[count], PATH_MAX, "%s", path);
    if (n < 0 || n >= PATH_MAX)
        return count;
    strip_trailing_slashes(candidates[count]);
    return count + 1;
}

/*
 * Try one base directory.  On success returns 1 and fills path_out.  Returns 0
 * if this candidate cannot host a usable cgroup (not writable, no controller,
 * etc.); any partially created directory is removed.
 */
static int try_base(const char *base,
                    const struct sandbox_cgroup_limits *limits,
                    char *path_out, size_t path_size)
{
    long pids_max;
    unsigned int seq;
    char dir[PATH_MAX];
    char value[64];
    uint64_t memory_bytes = 0;
    int have_memory = 0;
    int n;

    if (limits->memory_mb > 0) {
        uint64_t mb = (uint64_t)limits->memory_mb;
        if (mb > UINT64_MAX / (1024ULL * 1024ULL))
            return 0;
        memory_bytes = mb * 1024ULL * 1024ULL;
        have_memory = 1;
    }
    pids_max = limits->pids_max > 0 ? limits->pids_max
                                    : HEMERA_CGROUP_DEFAULT_PIDS;

    for (seq = 1; seq <= HEMERA_CGROUP_MKDIR_ATTEMPTS; seq++) {
        n = snprintf(dir, sizeof(dir), "%s/hemera-%ld-%u", base,
                     (long)getpid(), seq);
        if (n < 0 || (size_t)n >= sizeof(dir))
            return 0;
        if (mkdir(dir, 0755) == 0)
            break;
        if (errno != EEXIST)
            return 0; /* candidate not writable / missing */
    }
    if (seq > HEMERA_CGROUP_MKDIR_ATTEMPTS)
        return 0;

    /* Required limits.  If the controller is absent or the write fails, this
     * candidate is unusable; clean up and let the caller try the next one. */
    if (have_memory) {
        snprintf(value, sizeof(value), "%llu\n",
                 (unsigned long long)memory_bytes);
        if (write_cgroup_file(dir, "memory.max", value) != 0)
            goto unusable;
    }

    snprintf(value, sizeof(value), "%ld\n", pids_max);
    if (write_cgroup_file(dir, "pids.max", value) != 0)
        goto unusable;

    /* Best-effort hardening: no swap and kill the whole cgroup on OOM. */
    (void)write_cgroup_file(dir, "memory.swap.max", "0\n");
    (void)write_cgroup_file(dir, "memory.oom.group", "1\n");

    n = snprintf(path_out, path_size, "%s", dir);
    if (n < 0 || (size_t)n >= path_size) {
        (void)rmdir(dir);
        errno = ENAMETOOLONG;
        return -1;
    }
    return 1;

unusable:
    (void)rmdir(dir);
    return 0;
}

int sandbox_cgroup_create(const struct sandbox_cgroup_limits *limits,
                          char *path_out, size_t path_size, int *active_out)
{
    char candidates[HEMERA_CGROUP_MAX_CANDIDATES][PATH_MAX];
    char uid_candidate[PATH_MAX];
    const char *env_base;
    struct sandbox_cgroup_limits defaults = { 0, 0 };
    uid_t uid;
    int count = 0;
    int i;

    if (active_out == NULL || path_out == NULL || path_size == 0) {
        errno = EINVAL;
        return -1;
    }
    *active_out = 0;
    path_out[0] = '\0';
    if (limits == NULL)
        limits = &defaults;

    env_base = getenv("HEMERA_CGROUP_BASE");
    if (env_base != NULL && *env_base != '\0')
        count = add_candidate(candidates, count,
                              HEMERA_CGROUP_MAX_CANDIDATES, env_base);

    uid = geteuid();
    snprintf(uid_candidate, sizeof(uid_candidate),
             "/sys/fs/cgroup/user.slice/user-%lu.slice/user@%lu.service",
             (unsigned long)uid, (unsigned long)uid);
    count = add_candidate(candidates, count, HEMERA_CGROUP_MAX_CANDIDATES,
                          uid_candidate);

    snprintf(uid_candidate, sizeof(uid_candidate),
             "/sys/fs/cgroup/user.slice/user-%lu.slice/user@%lu.service/app.slice",
             (unsigned long)uid, (unsigned long)uid);
    count = add_candidate(candidates, count, HEMERA_CGROUP_MAX_CANDIDATES,
                          uid_candidate);

    snprintf(uid_candidate, sizeof(uid_candidate),
             "/sys/fs/cgroup/user.slice/user-%lu.slice",
             (unsigned long)uid);
    count = add_candidate(candidates, count, HEMERA_CGROUP_MAX_CANDIDATES,
                          uid_candidate);

    for (i = 0; i < count; i++) {
        int rc = try_base(candidates[i], limits, path_out, path_size);
        if (rc > 0) {
            *active_out = 1;
            return 0;
        }
        if (rc < 0)
            return -1;
    }

    /* No writable delegated base with usable controllers: skip gracefully. */
    return 0;
}

int sandbox_cgroup_attach_pid(const char *path, long pid)
{
    char procs_path[PATH_MAX];
    char value[64];
    int fd;
    int saved_errno;
    int n;

    if (path == NULL || *path == '\0') {
        errno = EINVAL;
        return -1;
    }
    n = snprintf(procs_path, sizeof(procs_path), "%s/cgroup.procs", path);
    if (n < 0 || (size_t)n >= sizeof(procs_path)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    snprintf(value, sizeof(value), "%ld\n", pid);

    fd = open(procs_path, O_WRONLY | O_CLOEXEC);
    if (fd < 0)
        return -1;
    if (write_all_fd(fd, value, strlen(value)) != 0) {
        saved_errno = errno;
        close(fd);
        errno = saved_errno;
        return -1;
    }
    if (close(fd) != 0)
        return -1;
    return 0;
}

void sandbox_cgroup_destroy(const char *path)
{
    int i;

    if (path == NULL || *path == '\0')
        return;

    for (i = 0; i < HEMERA_CGROUP_RMDIR_RETRIES; i++) {
        struct timespec ts;

        if (rmdir(path) == 0)
            return;
        if (errno != EBUSY && errno != ENOTEMPTY)
            return;
        ts.tv_sec = 0;
        ts.tv_nsec = 2L * 1000L * 1000L; /* 2 ms (rmdir can need a brief grace after exit) */
        (void)nanosleep(&ts, NULL);
    }
}
