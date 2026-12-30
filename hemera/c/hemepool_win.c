/*
 * hemepool_win - tiny native bridge between the Hemera runtime (AAP pipes) and
 * the warm adapter pool broker over TCP loopback (Windows).
 *
 * Usage:
 *   hemepool_win.exe <addr_file> <workspace> <memory_mb> <pids_max> <sandbox> <seccomp|-> -- <cmd...>
 *
 * The addr file (written by adapter_pool.py) contains "<port>:<token>".
 */
#define WIN32_LEAN_AND_MEAN
#define _WINSOCK_DEPRECATED_NO_WARNINGS
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int write_all_handle(HANDLE h, const char *buf, DWORD len)
{
    DWORD off = 0;
    while (off < len) {
        DWORD wrote = 0;
        if (!WriteFile(h, buf + off, len - off, &wrote, NULL) || wrote == 0)
            return -1;
        off += wrote;
    }
    return 0;
}

static int send_all(SOCKET s, const char *buf, size_t len)
{
    size_t off = 0;
    while (off < len) {
        int n = send(s, buf + off, (int)(len - off), 0);
        if (n <= 0)
            return -1;
        off += (size_t)n;
    }
    return 0;
}

static char *wide_to_utf8(const wchar_t *w)
{
    int need = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
    char *out;
    if (need <= 0)
        return NULL;
    out = (char *)malloc((size_t)need);
    if (out == NULL)
        return NULL;
    if (WideCharToMultiByte(CP_UTF8, 0, w, -1, out, need, NULL, NULL) <= 0) {
        free(out);
        return NULL;
    }
    return out;
}

static SOCKET reader_thread_sock = INVALID_SOCKET;

static DWORD WINAPI socket_to_stdout(LPVOID param)
{
    HANDLE out = (HANDLE)param;
    char buf[65536];
    SOCKET s = reader_thread_sock;

    for (;;) {
        int n = recv(s, buf, (int)sizeof(buf), 0);
        if (n <= 0)
            break;
        if (write_all_handle(out, buf, (DWORD)n) != 0)
            break;
    }
    return 0;
}

int wmain(int argc, wchar_t **argv)
{
    char *addr_arg = NULL;
    char *ws = NULL, *mem = NULL, *pids = NULL, *sandbox = NULL, *seccomp = NULL;
    char *open_line = NULL;
    char tokbuf[512];
    char host[64];
    int port = 0;
    char *colon;
    HANDLE hAddr, hIn, hOut, th;
    DWORD got = 0;
    char *filebuf;
    WSADATA wsa;
    SOCKET s = INVALID_SOCKET;
    struct sockaddr_in sa;
    size_t cap, len, i;
    int rc = 0;
    char buf[65536];

    if (argc < 9 || wcscmp(argv[7], L"--") != 0) {
        fprintf(stderr, "usage: hemepool_win <addr_file> <workspace> <memory_mb> <pids_max> <sandbox> <seccomp|-> -- <cmd...>\n");
        return 2;
    }
    addr_arg = wide_to_utf8(argv[1]);
    ws = wide_to_utf8(argv[2]);
    mem = wide_to_utf8(argv[3]);
    pids = wide_to_utf8(argv[4]);
    sandbox = wide_to_utf8(argv[5]);
    seccomp = wide_to_utf8(argv[6]);
    if (!addr_arg || !ws || !mem || !pids || !sandbox || !seccomp) {
        free(addr_arg); free(ws); free(mem); free(pids); free(sandbox); free(seccomp);
        return 125;
    }

    hAddr = CreateFileA(addr_arg, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                        NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hAddr == INVALID_HANDLE_VALUE) {
        fprintf(stderr, "hemepool_win: cannot open addr file\n");
        return 125;
    }
    filebuf = (char *)calloc(1, 512);
    if (filebuf == NULL) {
        CloseHandle(hAddr);
        return 125;
    }
    if (!ReadFile(hAddr, filebuf, 511, &got, NULL)) {
        CloseHandle(hAddr);
        free(filebuf);
        fprintf(stderr, "hemepool_win: cannot read addr file\n");
        return 125;
    }
    CloseHandle(hAddr);
    filebuf[got] = '\0';
    colon = strchr(filebuf, ':');
    if (colon == NULL) {
        free(filebuf);
        fprintf(stderr, "hemepool_win: malformed addr file\n");
        return 125;
    }
    *colon = '\0';
    port = atoi(filebuf);
    snprintf(tokbuf, sizeof(tokbuf), "%s", colon + 1);
    tokbuf[strcspn(tokbuf, "\r\n")] = '\0';
    if (port <= 0 || port > 65535 || tokbuf[0] == '\0') {
        free(filebuf);
        fprintf(stderr, "hemepool_win: invalid port/token\n");
        return 125;
    }

    if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) {
        fprintf(stderr, "hemepool_win: WSAStartup failed\n");
        return 125;
    }
    s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) {
        WSACleanup();
        fprintf(stderr, "hemepool_win: socket failed\n");
        return 125;
    }
    memset(&sa, 0, sizeof(sa));
    sa.sin_family = AF_INET;
    sa.sin_port = htons((u_short)port);
    sa.sin_addr.s_addr = inet_addr("127.0.0.1");
    if (connect(s, (struct sockaddr *)&sa, sizeof(sa)) != 0) {
        closesocket(s);
        WSACleanup();
        fprintf(stderr, "hemepool_win: connect failed\n");
        return 125;
    }

    snprintf(host, sizeof(host), "AUTH\t%s\n", tokbuf);
    if (send_all(s, host, strlen(host)) != 0) {
        closesocket(s);
        WSACleanup();
        return 125;
    }

    cap = 256;
    for (i = 2; i < (size_t)argc; i++) {
        char *tmp = wide_to_utf8(argv[i]);
        if (tmp == NULL) {
            closesocket(s);
            WSACleanup();
            return 125;
        }
        cap += strlen(tmp) + 2;
        free(tmp);
    }
    open_line = (char *)malloc(cap);
    if (open_line == NULL) {
        closesocket(s);
        WSACleanup();
        return 125;
    }
    memcpy(open_line, "OPEN\t", 5);
    len = 5;
    for (i = 2; i < (size_t)argc; i++) {
        char *tmp = wide_to_utf8(argv[i]);
        size_t l = strlen(tmp);
        if (i > 2)
            open_line[len++] = '\t';
        memcpy(open_line + len, tmp, l);
        len += l;
        free(tmp);
    }
    open_line[len++] = '\n';
    if (send_all(s, open_line, len) != 0) {
        free(open_line);
        closesocket(s);
        WSACleanup();
        return 125;
    }
    free(open_line);

    reader_thread_sock = s;
    hIn = GetStdHandle(STD_INPUT_HANDLE);
    hOut = GetStdHandle(STD_OUTPUT_HANDLE);
    th = CreateThread(NULL, 0, socket_to_stdout, (LPVOID)hOut, 0, NULL);
    if (th == NULL) {
        closesocket(s);
        WSACleanup();
        return 125;
    }

    for (;;) {
        DWORD n = 0;
        if (!ReadFile(hIn, buf, (DWORD)sizeof(buf), &n, NULL) || n == 0)
            break;
        if (send_all(s, buf, (size_t)n) != 0) {
            rc = 1;
            break;
        }
    }
    shutdown(s, SD_SEND);
    WaitForSingleObject(th, INFINITE);
    CloseHandle(th);
    closesocket(s);
    WSACleanup();
    free(addr_arg);
    free(ws);
    free(mem);
    free(pids);
    free(sandbox);
    free(seccomp);
    return rc;
}
