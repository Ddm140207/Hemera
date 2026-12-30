/*
 * hemepool - tiny native bridge between the Hemera runtime (AAP pipes) and the
 * warm adapter pool broker (Unix socket, Linux). Blood spawns this helper as a
 * normal PipeChild; it opens a pooled session and forwards stdin/stdout bytes.
 * Cold Python adapter startup is paid only when the pool creates a new worker.
 *
 * Usage:
 *   hemepool <socket> <workspace> <memory_mb> <pids_max> <sandbox> <seccomp|-> -- <cmd...>
 */
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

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
        off += (size_t)n;
    }
    return 0;
}

static int send_open_line(int sock, int argc, char **argv)
{
    size_t cap = 256;
    int i;
    char *line;
    size_t len = 0;

    for (i = 2; i < argc; i++)
        cap += strlen(argv[i]) + 2;
    line = malloc(cap);
    if (line == NULL)
        return -1;
    memcpy(line, "OPEN\t", 5);
    len = 5;
    for (i = 2; i < argc; i++) {
        size_t l = strlen(argv[i]);
        if (i > 2)
            line[len++] = '\t';
        memcpy(line + len, argv[i], l);
        len += l;
    }
    line[len++] = '\n';
    if (write_all(sock, line, len) != 0) {
        free(line);
        return -1;
    }
    free(line);
    return 0;
}

int main(int argc, char **argv)
{
    struct sockaddr_un addr;
    int sock;
    int stdin_open = 1;
    char buf[65536];

    if (argc < 9 || strcmp(argv[7], "--") != 0) {
        fprintf(stderr, "usage: hemepool <socket> <workspace> <memory_mb> <pids_max> <sandbox> <seccomp|-> -- <cmd...>\n");
        return 2;
    }
    if (strlen(argv[1]) >= sizeof(addr.sun_path)) {
        fprintf(stderr, "hemepool: socket path too long\n");
        return 2;
    }
    sock = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (sock < 0) {
        perror("hemepool: socket");
        return 125;
    }
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", argv[1]);
    if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        fprintf(stderr, "hemepool: connect %s: %s\n", argv[1], strerror(errno));
        close(sock);
        return 125;
    }
    if (send_open_line(sock, argc, argv) != 0) {
        fprintf(stderr, "hemepool: send open line failed\n");
        close(sock);
        return 125;
    }
    for (;;) {
        struct pollfd fds[2];
        int rc;

        fds[0].fd = stdin_open ? STDIN_FILENO : -1;
        fds[0].events = POLLIN;
        fds[0].revents = 0;
        fds[1].fd = sock;
        fds[1].events = POLLIN;
        fds[1].revents = 0;
        rc = poll(fds, 2, -1);
        if (rc < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (fds[0].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
            if (n <= 0) {
                stdin_open = 0;
                shutdown(sock, SHUT_WR);
            } else if (write_all(sock, buf, (size_t)n) != 0) {
                break;
            }
        }
        if (fds[1].revents & (POLLIN | POLLHUP | POLLERR)) {
            ssize_t n = recv(sock, buf, sizeof(buf), 0);
            if (n <= 0)
                break;
            if (write_all(STDOUT_FILENO, buf, (size_t)n) != 0)
                break;
        }
    }
    close(sock);
    return 0;
}
