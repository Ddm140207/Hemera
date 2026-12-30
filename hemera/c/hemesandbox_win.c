/*
 * hemesandbox_win.c - Windows launcher for Hemera actor adapters.
 *
 * The Hemera daemon (Blood) spawns this helper with pipes on stdin/stdout/stderr.
 * We create the adapter process suspended, place it in a Windows Job Object
 * with enforced limits, then resume it and wait for it.  stdin/stdout/stderr
 * are passed through unchanged (only those three handles are inherited), and
 * the helper exits with the adapter's exit code.
 *
 * Limits (Job Object):
 *   --memory-mb N   JOB_OBJECT_LIMIT_PROCESS_MEMORY + JOB_OBJECT_LIMIT_JOB_MEMORY
 *   --pids-max N    JOB_OBJECT_LIMIT_ACTIVE_PROCESS
 *   --cpu-secs N    JOB_OBJECT_LIMIT_JOB_TIME (per-job user-mode time)
 *   always          JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
 *                   JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION
 *
 * Cleanup:
 *   - KILL_ON_JOB_CLOSE: when this helper exits for any reason (including
 *     TerminateProcess by the daemon), the job handle closes and Windows
 *     terminates every process still in the job.
 *   - A watchdog thread waits on the spawning process (the daemon).  If the
 *     daemon dies, the watchdog terminates the job and exits immediately.
 *
 * --no-job is a debugging aid: no Job Object, no limits, no kill-on-close
 * (the watchdog can then only terminate the direct child).
 *
 * This is not a security boundary by itself: there is no filesystem jail,
 * restricted token, or AppContainer.  See README_WINDOWS.md.
 */

#define WIN32_LEAN_AND_MEAN
#define _CRT_SECURE_NO_WARNINGS
#define UNICODE
#define _UNICODE

#include <windows.h>
#include <tlhelp32.h>
#include <userenv.h>
#include <aclapi.h>
#include <sddl.h>

#include <limits.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define HEMESANDBOX_EXIT_SETUP    125
#define HEMESANDBOX_EXIT_NOEXEC   126
#define HEMESANDBOX_EXIT_NOTFOUND 127

/* Mirrors the Linux helper's default RLIMIT_NPROC default. */
#define HEMESANDBOX_DEFAULT_MAX_PIDS 4096ULL

/* CreateProcessW accepts at most 32767 characters including the terminator. */
#define HEMESANDBOX_MAX_CMDLINE 32767u

/* ------------------------------------------------------------------------- */
/* Options                                                                    */
/* ------------------------------------------------------------------------- */

struct hemesandbox_options {
    const wchar_t *workspace;
    int no_job;
    int appcontainer;
    int help;
    unsigned long long memory_mb;
    unsigned long long pids_max;
    unsigned long long cpu_secs;
    wchar_t **prog_argv;
    int prog_argc;
};

static const char HEMESANDBOX_USAGE[] =
    "Usage: hemesandbox [--workspace DIR] [--memory-mb N] [--pids-max N]\n"
    "                   [--cpu-secs N] [--no-job] [--appcontainer] [--seccomp none|basic]\n"
    "                   [--] PROGRAM [ARGS...]\n"
    "\n"
    "Runs PROGRAM inside a Windows Job Object with enforced limits and reliable\n"
    "cleanup while passing stdin/stdout/stderr through unchanged.\n"
    "\n"
    "Options:\n"
    "  --workspace DIR    working directory for the child (exit 125 if not a directory)\n"
    "  --memory-mb N      job + per-process commit limit in MiB (alias: --max-as-mb)\n"
    "  --pids-max N       max active processes in the job (alias: --max-pids; 0 = default 4096)\n"
    "  --cpu-secs N       per-job user-mode CPU time limit in seconds (0 = unlimited)\n"
    "  --no-job           debug only: run without a Job Object (no limits, no kill-on-close)\n"
    "  --seccomp MODE     accepted for compatibility with the Linux helper; ignored\n"
    "  --help, -h         show this help and exit\n"
    "  --                 end of options; the next argument is PROGRAM\n"
    "\n"
    "Exit status: the child's exit code, or 125 (setup), 126 (not executable),\n"
    "127 (program not found).\n";

/* ------------------------------------------------------------------------- */
/* Diagnostics (Unicode-safe writes straight to the std handles)              */
/* ------------------------------------------------------------------------- */

static void write_handle_bytes(HANDLE h, const char *data, size_t len)
{
    while (len > 0) {
        DWORD chunk = (len > 0x40000000u) ? 0x40000000u : (DWORD)len;
        DWORD written = 0;

        if (!WriteFile(h, data, chunk, &written, NULL) || written == 0)
            return;
        data += written;
        len -= written;
    }
}

static void write_handle_wide(HANDLE h, const wchar_t *text)
{
    size_t wlen = wcslen(text);
    DWORD mode = 0;

    if (wlen == 0)
        return;
    if (GetConsoleMode(h, &mode)) {
        while (wlen > 0) {
            DWORD chunk = (wlen > 16384u) ? 16384u : (DWORD)wlen;
            DWORD written = 0;

            if (!WriteConsoleW(h, text, chunk, &written, NULL) || written == 0)
                return;
            text += written;
            wlen -= written;
        }
        return;
    }
    {
        int bytes = WideCharToMultiByte(CP_UTF8, 0, text, (int)wlen, NULL, 0, NULL, NULL);
        char stack_buf[4096];
        char *buf;

        if (bytes <= 0)
            return;
        if ((size_t)bytes <= sizeof(stack_buf)) {
            buf = stack_buf;
        } else {
            buf = (char *)malloc((size_t)bytes);
            if (buf == NULL)
                return;
        }
        bytes = WideCharToMultiByte(CP_UTF8, 0, text, (int)wlen, buf, bytes, NULL, NULL);
        if (bytes > 0)
            write_handle_bytes(h, buf, (size_t)bytes);
        if (buf != stack_buf)
            free(buf);
    }
}

static void emit_stderr(const wchar_t *text)
{
    HANDLE h = GetStdHandle(STD_ERROR_HANDLE);

    if (h == NULL || h == INVALID_HANDLE_VALUE)
        return;
    write_handle_wide(h, text);
}

static void errorf(const wchar_t *fmt, ...)
{
    wchar_t buf[1024];
    va_list ap;

    va_start(ap, fmt);
    _vsnwprintf_s(buf, ARRAYSIZE(buf), _TRUNCATE, fmt, ap);
    va_end(ap);
    buf[ARRAYSIZE(buf) - 1] = L'\0';
    emit_stderr(buf);
}

static void error_win32(DWORD err, const wchar_t *fmt, ...)
{
    wchar_t msg[1024];
    wchar_t sys[768];
    wchar_t line[2048];
    va_list ap;
    DWORD n;

    n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                       NULL, err, MAKELANGID(LANG_NEUTRAL, SUBLANG_DEFAULT),
                       sys, ARRAYSIZE(sys), NULL);
    if (n == 0) {
        _snwprintf_s(sys, ARRAYSIZE(sys), _TRUNCATE, L"error %lu", (unsigned long)err);
    } else {
        while (n > 0 && (sys[n - 1] == L'\r' || sys[n - 1] == L'\n' ||
                         sys[n - 1] == L' ' || sys[n - 1] == L'.')) {
            sys[--n] = L'\0';
        }
    }
    sys[ARRAYSIZE(sys) - 1] = L'\0';

    va_start(ap, fmt);
    _vsnwprintf_s(msg, ARRAYSIZE(msg), _TRUNCATE, fmt, ap);
    va_end(ap);
    msg[ARRAYSIZE(msg) - 1] = L'\0';

    _snwprintf_s(line, ARRAYSIZE(line), _TRUNCATE, L"%ls (error %lu: %ls)\n",
                 msg, (unsigned long)err, sys);
    line[ARRAYSIZE(line) - 1] = L'\0';
    emit_stderr(line);
}

static void print_usage(int to_stderr)
{
    HANDLE h = GetStdHandle(to_stderr ? STD_ERROR_HANDLE : STD_OUTPUT_HANDLE);

    if (h == NULL || h == INVALID_HANDLE_VALUE)
        return;
    write_handle_bytes(h, HEMESANDBOX_USAGE, strlen(HEMESANDBOX_USAGE));
}

/* ------------------------------------------------------------------------- */
/* Argument parsing                                                           */
/* ------------------------------------------------------------------------- */

static int parse_nonneg_ull(const wchar_t *s, unsigned long long *out)
{
    const wchar_t *p;
    unsigned long long value = 0;

    if (s == NULL || *s == L'\0')
        return -1;
    for (p = s; *p != L'\0'; ++p) {
        unsigned int digit;

        if (*p < L'0' || *p > L'9')
            return -1;
        digit = (unsigned int)(*p - L'0');
        if (value > (ULLONG_MAX - digit) / 10ULL)
            return -1;
        value = value * 10ULL + digit;
    }
    *out = value;
    return 0;
}

/* Matches "--name" (returns *inline_val == NULL) or "--name=value". */
static int match_option(const wchar_t *arg, const wchar_t *name,
                        const wchar_t **inline_val)
{
    size_t n = wcslen(name);

    if (wcsncmp(arg, name, n) != 0)
        return 0;
    if (arg[n] == L'\0') {
        *inline_val = NULL;
        return 1;
    }
    if (arg[n] == L'=') {
        *inline_val = arg + n + 1;
        return 1;
    }
    return 0;
}

static const wchar_t *option_value(const wchar_t *inline_val, int *index,
                                   int argc, wchar_t **argv)
{
    if (inline_val != NULL)
        return inline_val;
    if (*index + 1 >= argc)
        return NULL;
    ++*index;
    return argv[*index];
}

/* Returns 0 on success, or 125 after printing a diagnostic. */
static int parse_args(int argc, wchar_t **argv, struct hemesandbox_options *opt)
{
    int i;

    memset(opt, 0, sizeof(*opt));
    opt->pids_max = HEMESANDBOX_DEFAULT_MAX_PIDS;

    for (i = 1; i < argc; ++i) {
        const wchar_t *arg = argv[i];
        const wchar_t *inline_val = NULL;
        const wchar_t *val = NULL;
        unsigned long long number = 0;

        if (wcscmp(arg, L"--") == 0) {
            ++i;
            break;
        }
        if (arg[0] != L'-' || arg[1] == L'\0')
            break; /* PROGRAM starts here */

        if (wcscmp(arg, L"--help") == 0 || wcscmp(arg, L"-h") == 0) {
            opt->help = 1;
            return 0;
        }
        if (wcscmp(arg, L"--no-job") == 0) {
            opt->no_job = 1;
            continue;
        }
        if (wcscmp(arg, L"--appcontainer") == 0) {
            opt->appcontainer = 1;
            continue;
        }

        if (match_option(arg, L"--workspace", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv);
            if (val == NULL) {
                errorf(L"hemesandbox: option '--workspace' requires an argument\n");
                print_usage(1);
                return HEMESANDBOX_EXIT_SETUP;
            }
            opt->workspace = val;
            continue;
        }

        /* --memory-mb is the contract name; --max-as-mb is the Linux helper name. */
        if (match_option(arg, L"--memory-mb", &inline_val) ||
            match_option(arg, L"--max-as-mb", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv);
            if (val == NULL || parse_nonneg_ull(val, &number) != 0 ||
                number > (unsigned long long)(SIZE_MAX / (1024u * 1024u))) {
                errorf(L"hemesandbox: invalid --memory-mb value '%ls'\n",
                       val != NULL ? val : L"");
                print_usage(1);
                return HEMESANDBOX_EXIT_SETUP;
            }
            opt->memory_mb = number;
            continue;
        }

        if (match_option(arg, L"--pids-max", &inline_val) ||
            match_option(arg, L"--max-pids", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv);
            if (val == NULL || parse_nonneg_ull(val, &number) != 0 ||
                number > 0xFFFFFFFFULL) {
                errorf(L"hemesandbox: invalid --pids-max value '%ls'\n",
                       val != NULL ? val : L"");
                print_usage(1);
                return HEMESANDBOX_EXIT_SETUP;
            }
            opt->pids_max = number;
            continue;
        }

        if (match_option(arg, L"--cpu-secs", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv);
            if (val == NULL || parse_nonneg_ull(val, &number) != 0 ||
                number > (ULLONG_MAX / 10000000ULL)) {
                errorf(L"hemesandbox: invalid --cpu-secs value '%ls'\n",
                       val != NULL ? val : L"");
                print_usage(1);
                return HEMESANDBOX_EXIT_SETUP;
            }
            opt->cpu_secs = number;
            continue;
        }

        /* Accepted so the Linux runtime command line works unchanged on Windows. */
        if (match_option(arg, L"--seccomp", &inline_val)) {
            val = option_value(inline_val, &i, argc, argv);
            if (val == NULL) {
                errorf(L"hemesandbox: option '--seccomp' requires an argument\n");
                print_usage(1);
                return HEMESANDBOX_EXIT_SETUP;
            }
            if (wcscmp(val, L"none") != 0 && wcscmp(val, L"basic") != 0) {
                errorf(L"hemesandbox: invalid --seccomp value '%ls' (expected none|basic)\n", val);
                print_usage(1);
                return HEMESANDBOX_EXIT_SETUP;
            }
            continue;
        }

        errorf(L"hemesandbox: unknown option '%ls'\n", arg);
        print_usage(1);
        return HEMESANDBOX_EXIT_SETUP;
    }

    if (i >= argc) {
        errorf(L"hemesandbox: missing PROGRAM\n");
        print_usage(1);
        return HEMESANDBOX_EXIT_SETUP;
    }

    opt->prog_argv = &argv[i];
    opt->prog_argc = argc - i;
    if (opt->pids_max == 0)
        opt->pids_max = HEMESANDBOX_DEFAULT_MAX_PIDS;
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Windows command-line construction (MSVC CRT quoting rules)                 */
/* ------------------------------------------------------------------------- */

static int arg_needs_quotes(const wchar_t *arg)
{
    if (arg[0] == L'\0')
        return 1;
    for (; *arg != L'\0'; ++arg) {
        if (*arg == L' ' || *arg == L'\t' || *arg == L'"')
            return 1;
    }
    return 0;
}

static wchar_t *append_quoted(wchar_t *dst, const wchar_t *arg)
{
    const wchar_t *p;
    size_t backslashes;
    size_t k;

    if (!arg_needs_quotes(arg)) {
        while (*arg != L'\0')
            *dst++ = *arg++;
        return dst;
    }

    *dst++ = L'"';
    p = arg;
    for (;;) {
        backslashes = 0;
        while (*p == L'\\') {
            ++p;
            ++backslashes;
        }
        if (*p == L'\0') {
            /* Double trailing backslashes so they do not escape the closing quote. */
            for (k = 0; k < backslashes * 2; ++k)
                *dst++ = L'\\';
            break;
        }
        if (*p == L'"') {
            /* 2n+1 backslashes followed by a quote produce n backslashes + literal quote. */
            for (k = 0; k < backslashes * 2 + 1; ++k)
                *dst++ = L'\\';
            *dst++ = L'"';
            ++p;
            continue;
        }
        for (k = 0; k < backslashes; ++k)
            *dst++ = L'\\';
        *dst++ = *p++;
    }
    *dst++ = L'"';
    return dst;
}

static wchar_t *build_command_line(wchar_t *const *args, int argc)
{
    size_t total = 1;
    wchar_t *buf;
    wchar_t *p;
    int i;

    for (i = 0; i < argc; ++i) {
        size_t len = wcslen(args[i]);

        if (len > ((size_t)-1) / 4 - 8)
            return NULL;
        total += len * 2 + 4;
    }
    if (total > HEMESANDBOX_MAX_CMDLINE)
        return NULL;
    buf = (wchar_t *)malloc(total * sizeof(wchar_t));
    if (buf == NULL)
        return NULL;
    p = buf;
    for (i = 0; i < argc; ++i) {
        if (i > 0)
            *p++ = L' ';
        p = append_quoted(p, args[i]);
    }
    *p = L'\0';
    return buf;
}

/* ------------------------------------------------------------------------- */
/* Program resolution for path-qualified names                                */
/* ------------------------------------------------------------------------- */

static int has_path_separator(const wchar_t *s)
{
    return wcschr(s, L'\\') != NULL || wcschr(s, L'/') != NULL;
}

static int is_absolute_path(const wchar_t *s)
{
    if (s[0] == L'\\' || s[0] == L'/')
        return 1; /* rooted on the current drive, or UNC */
    if (((s[0] >= L'A' && s[0] <= L'Z') || (s[0] >= L'a' && s[0] <= L'z')) &&
        s[1] == L':')
        return 1;
    return 0;
}

static int ends_with_separator(const wchar_t *s)
{
    size_t n = wcslen(s);

    return n > 0 && (s[n - 1] == L'\\' || s[n - 1] == L'/');
}

/*
 * Returns 0 on success with *out set to the application path to pass as
 * lpApplicationName, or *out == NULL when PROGRAM is a bare name and should
 * be resolved by CreateProcessW's search (application dir, helper cwd,
 * System32, Windows, PATH).  Returns -1 on allocation/environment failure.
 *
 * A path-qualified relative PROGRAM is resolved against --workspace (or the
 * helper's cwd) so --workspace behaves like the Linux chdir+exec, and ".exe"
 * is appended when the final component has no extension.
 */
static int resolve_application_path(const wchar_t *prog, const wchar_t *workspace,
                                    wchar_t **out, DWORD *err_out)
{
    wchar_t *joined;
    wchar_t *result;
    const wchar_t *last_sep;
    const wchar_t *last_dot;

    *out = NULL;
    if (!has_path_separator(prog))
        return 0;

    if (is_absolute_path(prog)) {
        size_t n = wcslen(prog);

        joined = (wchar_t *)malloc((n + 5) * sizeof(wchar_t));
        if (joined == NULL) {
            *err_out = ERROR_OUTOFMEMORY;
            return -1;
        }
        memcpy(joined, prog, (n + 1) * sizeof(wchar_t));
    } else {
        wchar_t *base;
        size_t base_len;
        size_t prog_len;
        size_t need;

        if (workspace != NULL) {
            base_len = wcslen(workspace);
            base = (wchar_t *)malloc((base_len + 1) * sizeof(wchar_t));
            if (base == NULL) {
                *err_out = ERROR_OUTOFMEMORY;
                return -1;
            }
            memcpy(base, workspace, (base_len + 1) * sizeof(wchar_t));
        } else {
            DWORD n = GetCurrentDirectoryW(0, NULL);

            if (n == 0) {
                *err_out = GetLastError();
                return -1;
            }
            base = (wchar_t *)malloc((size_t)n * sizeof(wchar_t));
            if (base == NULL) {
                *err_out = ERROR_OUTOFMEMORY;
                return -1;
            }
            if (GetCurrentDirectoryW(n, base) == 0) {
                *err_out = GetLastError();
                free(base);
                return -1;
            }
        }
        base_len = wcslen(base);
        prog_len = wcslen(prog);
        need = base_len + 1 + prog_len + 1;
        joined = (wchar_t *)malloc((need + 4) * sizeof(wchar_t));
        if (joined == NULL) {
            *err_out = ERROR_OUTOFMEMORY;
            free(base);
            return -1;
        }
        memcpy(joined, base, base_len * sizeof(wchar_t));
        if (base_len > 0 && !ends_with_separator(base))
            joined[base_len++] = L'\\';
        memcpy(joined + base_len, prog, (prog_len + 1) * sizeof(wchar_t));
        free(base);
    }

    last_sep = wcsrchr(joined, L'\\');
    {
        const wchar_t *fs = wcsrchr(joined, L'/');

        if (fs != NULL && (last_sep == NULL || fs > last_sep))
            last_sep = fs;
    }
    last_dot = wcsrchr(joined, L'.');
    if (last_dot == NULL || (last_sep != NULL && last_dot < last_sep) ||
        (last_sep != NULL && last_dot == last_sep + 1)) {
        size_t n = wcslen(joined);

        result = (wchar_t *)realloc(joined, (n + 5) * sizeof(wchar_t));
        if (result == NULL) {
            free(joined);
            *err_out = ERROR_OUTOFMEMORY;
            return -1;
        }
        memcpy(result + n, L".exe", 5 * sizeof(wchar_t));
        joined = result;
    }
    *out = joined;
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Parent process discovery (watchdog)                                        */
/* ------------------------------------------------------------------------- */

typedef LONG (NTAPI *hemera_nt_query_information_process_fn)(
    HANDLE, ULONG, PVOID, ULONG, PULONG);

typedef struct hemera_process_basic_information {
    PVOID Reserved1;
    PVOID PebBaseAddress;
    PVOID Reserved2[2];
    ULONG_PTR UniqueProcessId;
    ULONG_PTR InheritedFromUniqueProcessId;
} hemera_process_basic_information_t;

static DWORD get_parent_pid(void)
{
    HMODULE ntdll = GetModuleHandleW(L"ntdll.dll");

    if (ntdll != NULL) {
        FARPROC proc = GetProcAddress(ntdll, "NtQueryInformationProcess");
        hemera_nt_query_information_process_fn fn = NULL;

        if (proc != NULL) {
            hemera_process_basic_information_t pbi;
            ULONG returned = 0;
            LONG status;

            memcpy(&fn, &proc, sizeof(fn)); /* avoid function-pointer cast warnings */
            memset(&pbi, 0, sizeof(pbi));
            /* ProcessBasicInformation == 0 */
            status = fn(GetCurrentProcess(), 0, &pbi, (ULONG)sizeof(pbi), &returned);
            if (status >= 0 && pbi.InheritedFromUniqueProcessId != 0 &&
                pbi.InheritedFromUniqueProcessId <= 0xFFFFFFFFULL) {
                return (DWORD)pbi.InheritedFromUniqueProcessId;
            }
        }
    }

    /* Fallback: Toolhelp32 process snapshot. */
    {
        HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);

        if (snap != INVALID_HANDLE_VALUE) {
            PROCESSENTRY32W pe;
            DWORD self = GetCurrentProcessId();
            DWORD parent = 0;

            memset(&pe, 0, sizeof(pe));
            pe.dwSize = sizeof(pe);
            if (Process32FirstW(snap, &pe)) {
                do {
                    if (pe.th32ProcessID == self) {
                        parent = pe.th32ParentProcessID;
                        break;
                    }
                } while (Process32NextW(snap, &pe));
            }
            CloseHandle(snap);
            if (parent != 0)
                return parent;
        }
    }
    return 0;
}

/*
 * Returns 1 with *out set to a SYNCHRONIZE handle on the parent process,
 * 0 when no watchdog is possible (parent unknown or not openable), or -1
 * when the parent has already exited (startup race, mirrors Linux PDEATHSIG
 * check).
 */
static int open_parent_handle(HANDLE *out)
{
    DWORD ppid;
    HANDLE h;

    *out = NULL;
    ppid = get_parent_pid();
    if (ppid == 0)
        return 0;
    h = OpenProcess(SYNCHRONIZE, FALSE, ppid);
    if (h == NULL) {
        DWORD err = GetLastError();

        if (err == ERROR_INVALID_PARAMETER)
            return -1; /* no such process: the parent is already gone */
        return 0;      /* access denied etc.: run without a watchdog */
    }
    if (WaitForSingleObject(h, 0) == WAIT_OBJECT_0) {
        CloseHandle(h);
        return -1;
    }
    *out = h;
    return 1;
}

/* ------------------------------------------------------------------------- */
/* Watchdog                                                                   */
/* ------------------------------------------------------------------------- */

static HANDLE g_watchdog_parent = NULL;
static HANDLE g_watchdog_job = NULL;
static HANDLE g_watchdog_child = NULL;

static DWORD WINAPI watchdog_main(LPVOID param)
{
    (void)param;
    if (WaitForSingleObject(g_watchdog_parent, INFINITE) != WAIT_OBJECT_0)
        return 0;
    /* The daemon is gone: tear the adapter down and exit promptly.  Exiting
       also closes the job handle, which triggers KILL_ON_JOB_CLOSE. */
    if (g_watchdog_job != NULL) {
        TerminateJobObject(g_watchdog_job, 1);
        if (g_watchdog_child != NULL)
            WaitForSingleObject(g_watchdog_child, 250);
    } else if (g_watchdog_child != NULL) {
        TerminateProcess(g_watchdog_child, 1);
        WaitForSingleObject(g_watchdog_child, 250);
    }
    ExitProcess(1);
    return 0;
}

/* ------------------------------------------------------------------------- */
/* Job Object                                                                 */
/* ------------------------------------------------------------------------- */

static HANDLE create_limits_job(const struct hemesandbox_options *opt, DWORD *err_out)
{
    HANDLE job;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION info;

    job = CreateJobObjectW(NULL, NULL);
    if (job == NULL) {
        *err_out = GetLastError();
        return NULL;
    }

    memset(&info, 0, sizeof(info));
    info.BasicLimitInformation.LimitFlags =
        JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE |
        JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;

    if (opt->memory_mb > 0) {
        SIZE_T bytes = (SIZE_T)(opt->memory_mb * 1024ULL * 1024ULL);

        info.ProcessMemoryLimit = bytes;
        info.JobMemoryLimit = bytes;
        info.BasicLimitInformation.LimitFlags |=
            JOB_OBJECT_LIMIT_PROCESS_MEMORY | JOB_OBJECT_LIMIT_JOB_MEMORY;
    }
    if (opt->pids_max > 0) {
        info.BasicLimitInformation.ActiveProcessLimit = (DWORD)opt->pids_max;
        info.BasicLimitInformation.LimitFlags |= JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
    }
    if (opt->cpu_secs > 0) {
        info.BasicLimitInformation.PerJobUserTimeLimit.QuadPart =
            (LONGLONG)(opt->cpu_secs * 10000000ULL);
        info.BasicLimitInformation.LimitFlags |= JOB_OBJECT_LIMIT_JOB_TIME;
    }

    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation,
                                 &info, sizeof(info))) {
        *err_out = GetLastError();
        CloseHandle(job);
        return NULL;
    }
    return job;
}

/* ------------------------------------------------------------------------- */
/* Child stdio                                                                */
/* ------------------------------------------------------------------------- */

struct child_stdio {
    HANDLE handles[3];  /* stdin, stdout, stderr for the child */
    int owned[3];       /* 1 when the handle is ours to close */
    HANDLE list[3];     /* deduplicated inheritable handles for the handle list */
    DWORD list_count;
};

static void close_child_stdio(struct child_stdio *s)
{
    int i;

    for (i = 0; i < 3; ++i) {
        if (s->owned[i] && s->handles[i] != NULL &&
            s->handles[i] != INVALID_HANDLE_VALUE) {
            CloseHandle(s->handles[i]);
        }
        s->handles[i] = NULL;
        s->owned[i] = 0;
    }
}

/*
 * Duplicate the helper's stdin/stdout/stderr as inheritable handles so the
 * child inherits exactly those three (the daemon's pipe handles reach the
 * adapter even if they were not created inheritable).  Missing handles are
 * replaced with NUL so CreateProcessW always gets three valid handles.
 */
static int prepare_stdio(struct child_stdio *s, DWORD *err_out)
{
    static const DWORD ids[3] = { STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE };
    int i;

    memset(s, 0, sizeof(*s));
    for (i = 0; i < 3; ++i) {
        HANDLE src = GetStdHandle(ids[i]);
        HANDLE dup = NULL;

        if (src != NULL && src != INVALID_HANDLE_VALUE) {
            if (DuplicateHandle(GetCurrentProcess(), src, GetCurrentProcess(),
                                &dup, 0, TRUE, DUPLICATE_SAME_ACCESS)) {
                s->handles[i] = dup;
                s->owned[i] = 1;
            } else if (SetHandleInformation(src, HANDLE_FLAG_INHERIT, HANDLE_FLAG_INHERIT)) {
                s->handles[i] = src;
                s->owned[i] = 0;
            } else {
                *err_out = GetLastError();
                close_child_stdio(s);
                return -1;
            }
        } else {
            SECURITY_ATTRIBUTES sa;
            HANDLE nul;

            sa.nLength = (DWORD)sizeof(sa);
            sa.lpSecurityDescriptor = NULL;
            sa.bInheritHandle = TRUE;
            nul = CreateFileW(L"NUL", (i == 0) ? GENERIC_READ : GENERIC_WRITE,
                              FILE_SHARE_READ | FILE_SHARE_WRITE, &sa,
                              OPEN_EXISTING, 0, NULL);
            if (nul == INVALID_HANDLE_VALUE) {
                *err_out = GetLastError();
                close_child_stdio(s);
                return -1;
            }
            s->handles[i] = nul;
            s->owned[i] = 1;
        }
    }

    s->list_count = 0;
    for (i = 0; i < 3; ++i) {
        DWORD j;
        int found = 0;

        for (j = 0; j < s->list_count; ++j) {
            if (s->list[j] == s->handles[i]) {
                found = 1;
                break;
            }
        }
        if (!found)
            s->list[s->list_count++] = s->handles[i];
    }
    return 0;
}

static PSID create_appcontainer_sid(void)
{
    PSID sid = NULL;
    HRESULT hr = CreateAppContainerProfile(L"HemeraSandbox", L"Hemera Sandbox",
                                           L"Hemera sandboxed adapter", NULL, 0, &sid);
    if (FAILED(hr)) {
        hr = DeriveAppContainerSidFromAppContainerName(L"HemeraSandbox", &sid);
    }
    if (FAILED(hr)) {
        return NULL;
    }
    return sid;
}

static int grant_appcontainer_access(const wchar_t *path, PSID sid, DWORD perms)
{
    PACL old_dacl = NULL;
    PACL new_dacl = NULL;
    PSECURITY_DESCRIPTOR sd = NULL;
    EXPLICIT_ACCESSW ea;
    DWORD rc;

    if (path == NULL || sid == NULL) {
        return -1;
    }
    rc = GetNamedSecurityInfoW(path, SE_FILE_OBJECT, DACL_SECURITY_INFORMATION,
                               NULL, NULL, &old_dacl, NULL, &sd);
    if (rc != ERROR_SUCCESS) {
        return -1;
    }
    memset(&ea, 0, sizeof(ea));
    ea.grfAccessPermissions = perms;
    ea.grfAccessMode = GRANT_ACCESS;
    ea.grfInheritance = SUB_CONTAINERS_AND_OBJECTS_INHERIT;
    ea.Trustee.TrusteeForm = TRUSTEE_IS_SID;
    ea.Trustee.TrusteeType = TRUSTEE_IS_USER;
    ea.Trustee.ptstrName = (LPWSTR)sid;
    rc = SetEntriesInAclW(1, &ea, old_dacl, &new_dacl);
    if (rc == ERROR_SUCCESS) {
        rc = TreeSetNamedSecurityInfoW((LPWSTR)path, SE_FILE_OBJECT,
                                       DACL_SECURITY_INFORMATION, NULL, NULL,
                                       new_dacl, NULL, TREE_SEC_INFO_SET,
                                       NULL, ProgressInvokeNever, NULL);
    }
    if (new_dacl != NULL) {
        LocalFree(new_dacl);
    }
    if (sd != NULL) {
        LocalFree(sd);
    }
    return rc == ERROR_SUCCESS ? 0 : -1;
}

static void grant_parent_dir(const wchar_t *file_path, PSID sid, DWORD perms)
{
    wchar_t dir[MAX_PATH];
    size_t len;
    wchar_t *slash;

    if (file_path == NULL || wcslen(file_path) >= MAX_PATH) {
        return;
    }
    wcscpy(dir, file_path);
    len = wcslen(dir);
    slash = wcsrchr(dir, L'\\');
    if (slash == NULL) {
        return;
    }
    if (slash == dir + 2 && dir[1] == L':') {
        slash[3] = L'\0'; /* drive root */
    } else {
        *slash = L'\0';
    }
    (void)len;
    (void)grant_appcontainer_access(dir, sid, perms);
}

static int init_attr_list(STARTUPINFOEXW *si, HANDLE *handles, DWORD count,
                          SECURITY_CAPABILITIES *caps, DWORD *err_out)
{
    SIZE_T size = 0;

    memset(si, 0, sizeof(*si));
    si->StartupInfo.cb = (DWORD)sizeof(*si);

    DWORD attr_count = caps != NULL ? 2 : 1;
    if (!InitializeProcThreadAttributeList(NULL, attr_count, 0, &size) &&
        GetLastError() != ERROR_INSUFFICIENT_BUFFER) {
        *err_out = GetLastError();
        return -1;
    }
    si->lpAttributeList = (LPPROC_THREAD_ATTRIBUTE_LIST)HeapAlloc(
        GetProcessHeap(), 0, size);
    if (si->lpAttributeList == NULL) {
        *err_out = ERROR_OUTOFMEMORY;
        return -1;
    }
    if (!InitializeProcThreadAttributeList(si->lpAttributeList, attr_count, 0, &size)) {
        *err_out = GetLastError();
        HeapFree(GetProcessHeap(), 0, si->lpAttributeList);
        si->lpAttributeList = NULL;
        return -1;
    }
    if (!UpdateProcThreadAttribute(si->lpAttributeList, 0,
                                   PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                   handles, (SIZE_T)count * sizeof(HANDLE),
                                   NULL, NULL)) {
        *err_out = GetLastError();
        DeleteProcThreadAttributeList(si->lpAttributeList);
        HeapFree(GetProcessHeap(), 0, si->lpAttributeList);
        si->lpAttributeList = NULL;
        return -1;
    }
    if (caps != NULL &&
        !UpdateProcThreadAttribute(si->lpAttributeList, 0,
                                   PROC_THREAD_ATTRIBUTE_SECURITY_CAPABILITIES,
                                   caps, sizeof(*caps), NULL, NULL)) {
        *err_out = GetLastError();
        DeleteProcThreadAttributeList(si->lpAttributeList);
        HeapFree(GetProcessHeap(), 0, si->lpAttributeList);
        si->lpAttributeList = NULL;
        return -1;
    }
    return 0;
}

static void free_attr_list(STARTUPINFOEXW *si)
{
    if (si->lpAttributeList != NULL) {
        DeleteProcThreadAttributeList(si->lpAttributeList);
        HeapFree(GetProcessHeap(), 0, si->lpAttributeList);
        si->lpAttributeList = NULL;
    }
}

static int create_error_exit(DWORD err)
{
    switch (err) {
    case ERROR_FILE_NOT_FOUND:
    case ERROR_PATH_NOT_FOUND:
        return HEMESANDBOX_EXIT_NOTFOUND;
    case ERROR_ACCESS_DENIED:
    case ERROR_BAD_EXE_FORMAT:
    case ERROR_EXE_MACHINE_TYPE_MISMATCH:
    case ERROR_ELEVATION_REQUIRED:
        return HEMESANDBOX_EXIT_NOEXEC;
    default:
        return HEMESANDBOX_EXIT_SETUP;
    }
}

/* ------------------------------------------------------------------------- */
/* main                                                                       */
/* ------------------------------------------------------------------------- */

int wmain(int argc, wchar_t **argv)
{
    struct hemesandbox_options opt;
    HANDLE parent_handle = NULL;
    int rc;
    HANDLE job = NULL;
    DWORD err = 0;
    wchar_t *cmdline = NULL;
    wchar_t *app_path = NULL;
    struct child_stdio stdio;
    STARTUPINFOEXW si;
    PROCESS_INFORMATION pi;
    DWORD flags;
    DWORD wait_rc;
    DWORD exit_code = 0;
    HANDLE watchdog_thread;
    PSID app_sid = NULL;
    SECURITY_CAPABILITIES caps;
    int use_caps = 0;

    rc = parse_args(argc, argv, &opt);
    if (rc != 0)
        return rc;
    if (opt.help) {
        print_usage(0);
        return 0;
    }

    /* Die with the process that spawned us (the Hemera daemon). */
    rc = open_parent_handle(&parent_handle);
    if (rc < 0) {
        errorf(L"hemesandbox: parent process exited during startup\n");
        return HEMESANDBOX_EXIT_SETUP;
    }

    if (opt.workspace != NULL) {
        DWORD attrs = GetFileAttributesW(opt.workspace);

        if (attrs == INVALID_FILE_ATTRIBUTES) {
            error_win32(GetLastError(), L"hemesandbox: workspace '%ls'", opt.workspace);
            return HEMESANDBOX_EXIT_SETUP;
        }
        if ((attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
            errorf(L"hemesandbox: workspace '%ls': not a directory\n", opt.workspace);
            return HEMESANDBOX_EXIT_SETUP;
        }
    }

    cmdline = build_command_line(opt.prog_argv, opt.prog_argc);
    if (cmdline == NULL) {
        errorf(L"hemesandbox: command line is too long or out of memory\n");
        return HEMESANDBOX_EXIT_SETUP;
    }

    if (resolve_application_path(opt.prog_argv[0], opt.workspace, &app_path, &err) != 0) {
        error_win32(err, L"hemesandbox: cannot resolve '%ls'", opt.prog_argv[0]);
        free(cmdline);
        return HEMESANDBOX_EXIT_SETUP;
    }

    if (!opt.no_job) {
        job = create_limits_job(&opt, &err);
        if (job == NULL) {
            error_win32(err, L"hemesandbox: failed to create/configure job object");
            free(cmdline);
            free(app_path);
            return HEMESANDBOX_EXIT_SETUP;
        }
    }

    if (prepare_stdio(&stdio, &err) != 0) {
        error_win32(err, L"hemesandbox: failed to prepare std handles");
        free(cmdline);
        free(app_path);
        return HEMESANDBOX_EXIT_SETUP;
    }

    memset(&caps, 0, sizeof(caps));
    if (opt.appcontainer) {
        int ai;
        app_sid = create_appcontainer_sid();
        if (app_sid == NULL) {
            errorf(L"hemesandbox: AppContainer profile unavailable\n");
            close_child_stdio(&stdio);
            free(cmdline);
            free(app_path);
            if (job != NULL)
                CloseHandle(job);
            return HEMESANDBOX_EXIT_SETUP;
        }
        caps.AppContainerSid = app_sid;
        caps.Capabilities = NULL;
        caps.CapabilityCount = 0;
        use_caps = 1;
        if (opt.workspace != NULL) {
            if (grant_appcontainer_access(opt.workspace, app_sid, FILE_ALL_ACCESS) != 0) {
                errorf(L"hemesandbox: failed to grant workspace to AppContainer\n");
            }
        }
        grant_parent_dir(app_path, app_sid, GENERIC_READ | GENERIC_EXECUTE);
        for (ai = 1; ai < opt.prog_argc; ai++) {
            const wchar_t *a = opt.prog_argv[ai];
            if (a != NULL && a[0] != L'\0' && a[1] == L':' && (a[2] == L'\\' || a[2] == L'/')) {
                grant_parent_dir(a, app_sid, GENERIC_READ | GENERIC_EXECUTE);
            }
        }
    }
    if (init_attr_list(&si, stdio.list, stdio.list_count, use_caps ? &caps : NULL, &err) != 0) {
        error_win32(err, L"hemesandbox: failed to initialize process attributes");
        close_child_stdio(&stdio);
        free(cmdline);
        free(app_path);
        return HEMESANDBOX_EXIT_SETUP;
    }

    si.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
    si.StartupInfo.hStdInput = stdio.handles[0];
    si.StartupInfo.hStdOutput = stdio.handles[1];
    si.StartupInfo.hStdError = stdio.handles[2];

    flags = CREATE_SUSPENDED | CREATE_NEW_PROCESS_GROUP | EXTENDED_STARTUPINFO_PRESENT;
    memset(&pi, 0, sizeof(pi));
    if (!CreateProcessW(app_path, cmdline, NULL, NULL, TRUE, flags, NULL,
                        opt.workspace, &si.StartupInfo, &pi)) {
        err = GetLastError();
        error_win32(err, L"hemesandbox: launch '%ls'", opt.prog_argv[0]);
        free_attr_list(&si);
        close_child_stdio(&stdio);
        free(cmdline);
        free(app_path);
        if (job != NULL)
            CloseHandle(job);
        return create_error_exit(err);
    }

    /* The child owns its copies of the std handles now. */
    if (app_sid != NULL) {
        FreeSid(app_sid);
        app_sid = NULL;
    }
    free_attr_list(&si);
    close_child_stdio(&stdio);
    free(cmdline);
    free(app_path);

    /* Assign while the child is still suspended so it can never run outside
       the job. */
    if (job != NULL) {
        if (!AssignProcessToJobObject(job, pi.hProcess)) {
            err = GetLastError();
            error_win32(err, L"hemesandbox: AssignProcessToJobObject");
            TerminateProcess(pi.hProcess, HEMESANDBOX_EXIT_SETUP);
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            CloseHandle(job);
            return HEMESANDBOX_EXIT_SETUP;
        }
    }

    if (ResumeThread(pi.hThread) == (DWORD)-1) {
        err = GetLastError();
        error_win32(err, L"hemesandbox: ResumeThread");
        if (job != NULL)
            TerminateJobObject(job, HEMESANDBOX_EXIT_SETUP);
        else
            TerminateProcess(pi.hProcess, HEMESANDBOX_EXIT_SETUP);
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
        if (job != NULL)
            CloseHandle(job);
        return HEMESANDBOX_EXIT_SETUP;
    }
    CloseHandle(pi.hThread);

    if (parent_handle != NULL) {
        g_watchdog_parent = parent_handle;
        g_watchdog_job = job; /* NULL in --no-job mode */
        g_watchdog_child = pi.hProcess;
        watchdog_thread = CreateThread(NULL, 0, watchdog_main, NULL, 0, NULL);
        if (watchdog_thread == NULL) {
            err = GetLastError();
            error_win32(err, L"hemesandbox: CreateThread (parent watchdog)");
            if (job != NULL)
                TerminateJobObject(job, HEMESANDBOX_EXIT_SETUP);
            else
                TerminateProcess(pi.hProcess, HEMESANDBOX_EXIT_SETUP);
            CloseHandle(pi.hProcess);
            if (job != NULL)
                CloseHandle(job);
            return HEMESANDBOX_EXIT_SETUP;
        }
        CloseHandle(watchdog_thread);
    }

    wait_rc = WaitForSingleObject(pi.hProcess, INFINITE);
    if (wait_rc != WAIT_OBJECT_0) {
        err = GetLastError();
        error_win32(err, L"hemesandbox: WaitForSingleObject");
        if (job != NULL)
            TerminateJobObject(job, HEMESANDBOX_EXIT_SETUP);
        else
            TerminateProcess(pi.hProcess, HEMESANDBOX_EXIT_SETUP);
        return HEMESANDBOX_EXIT_SETUP;
    }
    if (!GetExitCodeProcess(pi.hProcess, &exit_code)) {
        err = GetLastError();
        error_win32(err, L"hemesandbox: GetExitCodeProcess");
        return HEMESANDBOX_EXIT_SETUP;
    }

    /* Returning from wmain exits the process.  Closing the job handle (with
       KILL_ON_JOB_CLOSE) terminates any descendants the child left behind. */
    return (int)exit_code;
}
