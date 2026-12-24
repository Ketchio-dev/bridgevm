// Manually started desktop observer. One local connection, one request, one reader.
#define _WIN32_WINNT 0x0a00
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <aclapi.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <wchar.h>
#include "button-reader.h"

enum { REQUEST_MAX = 80, REPLY_MAX = 24576 };

// Canonical unsigned decimal. Leave the cursor at the separator.
static BOOL number(const char **cursor, uint64_t limit, uint64_t *value) {
    const char *p = *cursor;
    if (*p < '0' || *p > '9' || (*p == '0' && p[1] >= '0' && p[1] <= '9')) return FALSE;
    uint64_t n = 0;
    do {
        unsigned digit = *p++ - '0';
        if (n > (limit - digit) / 10) return FALSE;
        n = 10 * n + digit;
    } while (*p >= '0' && *p <= '9');
    *cursor = p;
    *value = n;
    return TRUE;
}

static BOOL request_ok(const char *s) {
    for (int i = 0; i < 36; ++i) {
        char c = *s++;
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (c != '-') return FALSE;
        } else if (!(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f')) return FALSE;
    }
    uint64_t hwnd, pid;
    return *s++ == ' ' && number(&s, INT64_MAX, &hwnd) && hwnd &&
           *s++ == ' ' && number(&s, UINT32_MAX, &pid) && pid && !*s;
}

typedef struct { uint64_t left, top, right, bottom; } Bounds;

static BOOL rectangle(const char **s, Bounds outer, Bounds *r) {
    uint64_t x, y, w, h;
    if (!number(s, 16384, &x) || *(*s)++ != ' ' || !number(s, 16384, &y) || *(*s)++ != ' ' ||
        !number(s, 16384, &w) || *(*s)++ != ' ' || !number(s, 16384, &h) || *(*s)++ != ' ' ||
        !w || !h || x < outer.left || y < outer.top || x + w > outer.right || y + h > outer.bottom)
        return FALSE;
    *r = (Bounds){x, y, x + w, y + h};
    return TRUE;
}

// Standard padded base64 only, including zero unused bits. '-' denotes the empty field.
static BOOL field(const char **cursor) {
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const char *p = *cursor;
    if (*p == '-') { *cursor = p + 1; return TRUE; }
    char bytes[512];
    unsigned bits = 0, used = 0, n = 0;
    const char *digit;
    while (*p && (digit = strchr(alphabet, *p)) != NULL) {
        bits = (bits << 6) | (unsigned)(digit - alphabet);
        ++p;
        used += 6;
        if (used >= 8) {
            if (n == sizeof(bytes)) return FALSE;
            used -= 8;
            bytes[n++] = (char)(bits >> used);
        }
    }
    if (!n || used == 6 || (bits & ((1u << used) - 1))) return FALSE;
    if (used >= 2 && *p++ != '=') return FALSE;
    if (used == 4 && *p++ != '=') return FALSE;
    *cursor = p;
    return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, bytes, (int)n, NULL, 0) > 0;
}

static BOOL reply_ok(const char *request, const char *s) {
    const char prefix[] = "BVCONTROLS1 ";
    if (strncmp(s, prefix, sizeof(prefix) - 1)) return FALSE;
    s += sizeof(prefix) - 1;
    size_t len = strlen(request);
    if (strncmp(s, request, len) || s[len] != ' ') return FALSE;
    s += len + 1;
    Bounds window, button;
    uint64_t count;
    if (!rectangle(&s, (Bounds){0, 0, 16384, 16384}, &window) || !number(&s, 128, &count)) return FALSE;
    for (uint64_t i = 0; i < count; ++i) {
        if (strncmp(s, "\nBUTTON ", 8)) return FALSE;
        s += 8;
        if (!rectangle(&s, window, &button) || !field(&s) || *s++ != ' ' || !field(&s)) return FALSE;
    }
    return !*s;
}

typedef struct { DWORD session; SE_TOKEN_USER user; } Observer;

static BOOL desktop_user(Observer *who) {
    USEROBJECTFLAGS flags;
    DWORD size, sid_size = SECURITY_MAX_SID_SIZE;
    BYTE admins[SECURITY_MAX_SID_SIZE];
    BOOL admin;
    HANDLE token;
    TOKEN_ELEVATION elevation;
    if (!GetUserObjectInformationW(GetProcessWindowStation(), UOI_FLAGS, &flags, sizeof(flags), &size) ||
        !(flags.dwFlags & WSF_VISIBLE) || !ProcessIdToSessionId(GetCurrentProcessId(), &who->session) ||
        !who->session || !CreateWellKnownSid(WinBuiltinAdministratorsSid, NULL, admins, &sid_size) ||
        !CheckTokenMembership(NULL, admins, &admin) || admin ||
        !OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return FALSE;
    BOOL ok = GetTokenInformation(token, TokenElevation, &elevation, sizeof(elevation), &size) &&
              !elevation.TokenIsElevated &&
              GetTokenInformation(token, TokenUser, &who->user, sizeof(who->user), &size);
    CloseHandle(token);
    return ok;
}

static BOOL trusted_server(HANDLE pipe, const Observer *who) {
    ULONG session;
    PSID owner = NULL;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!GetNamedPipeServerSessionId(pipe, &session) || session != who->session ||
        GetSecurityInfo(pipe, SE_KERNEL_OBJECT, OWNER_SECURITY_INFORMATION, &owner, NULL, NULL, NULL, &sd)
            != ERROR_SUCCESS) return FALSE;
    BOOL ok = owner && IsValidSid(owner) && (EqualSid(owner, who->user.User.Sid) ||
              IsWellKnownSid(owner, WinBuiltinAdministratorsSid) || IsWellKnownSid(owner, WinLocalSystemSid));
    LocalFree(sd);
    return ok;
}

static DWORD remaining(ULONGLONG deadline) {
    ULONGLONG now = GetTickCount64();
    return now < deadline ? (DWORD)(deadline - now) : 0;
}

// Never release an OVERLAPPED or its backing bytes while cancellation is still pending.
static DWORD transfer(HANDLE pipe, BOOL send, void *bytes, DWORD size, ULONGLONG deadline) {
    OVERLAPPED op = {0};
    DWORD n = 0;
    if (!remaining(deadline) || !(op.hEvent = CreateEventW(NULL, TRUE, FALSE, NULL))) return 0;
    BOOL done = send ? WriteFile(pipe, bytes, size, NULL, &op) : ReadFile(pipe, bytes, size, NULL, &op);
    if (done || GetLastError() == ERROR_IO_PENDING) {
        if (!GetOverlappedResultEx(pipe, &op, &n, remaining(deadline), FALSE)) {
            CancelIoEx(pipe, &op);
            if (WaitForSingleObject(op.hEvent, 1000) != WAIT_OBJECT_0) ExitProcess(1);
            n = 0;
        }
    }
    CloseHandle(op.hEvent);
    return remaining(deadline) ? n : 0;
}

static BOOL read_request(HANDLE pipe, char *request) {
    ULONGLONG deadline = GetTickCount64() + 1000;
    DWORD used = 0;
    while (used < REQUEST_MAX + 1) {
        DWORD n = transfer(pipe, FALSE, request + used, REQUEST_MAX + 1 - used, deadline);
        if (!n || memchr(request + used, 0, n)) return FALSE;
        used += n;
        char *lf = memchr(request, '\n', used);
        if (lf) {
            if (lf != request + used - 1) return FALSE;
            *lf = 0;
            DWORD extra;
            return request_ok(request) && PeekNamedPipe(pipe, NULL, 0, NULL, &extra, NULL) &&
                   !extra && remaining(deadline);
        }
    }
    return FALSE;
}

// One unnamed, pagefile-backed section is the only handle passed to the reader.
// Neither request nor response appears in a command line, file or console stream.
typedef struct { char request[REQUEST_MAX + 1]; DWORD length; char reply[REPLY_MAX + 1]; } Exchange;

static int worker(const wchar_t *arg) {
    BOOL in_job;
    wchar_t *end;
    uintptr_t value = wcstoull(arg, &end, 10);
    HANDLE section = (HANDLE)value;
    DWORD flags;
    if (*arg < L'1' || *arg > L'9' || *end || value > UINT32_MAX ||
        !IsProcessInJob(GetCurrentProcess(), NULL, &in_job) || !in_job ||
        !GetHandleInformation(section, &flags) || !(flags & HANDLE_FLAG_INHERIT)) return 1;
    Exchange *data = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, sizeof(*data));
    if (!data) return 1;
    CloseHandle(section);
    char request[sizeof(data->request)];
    memcpy(request, data->request, sizeof(request));
    int n = 0;
    if (memchr(request, 0, sizeof(request)) && request_ok(request))
        n = bridgevm_button_rows(request, data->reply, sizeof(data->reply));
    BOOL ok = n > 0 && n <= REPLY_MAX;
    if (ok) data->length = (DWORD)n;
    UnmapViewOfFile(data);
    return ok ? 0 : 1;
}

static BOOL start_worker(const wchar_t *exe, HANDLE job, HANDLE section, PROCESS_INFORMATION *child) {
    STARTUPINFOEXW info = {0};
    info.StartupInfo.cb = sizeof(info);
    SIZE_T bytes = 0;
    InitializeProcThreadAttributeList(NULL, 2, 0, &bytes);
    info.lpAttributeList = LocalAlloc(LPTR, bytes);
    if (!info.lpAttributeList) return FALSE;
    BOOL ok = InitializeProcThreadAttributeList(info.lpAttributeList, 2, 0, &bytes);
    if (ok) {
        wchar_t cmd[80];
        // Assign the kill-on-close job atomically, before any reader code can run.
        ok = swprintf(cmd, 80, L"button-observer --worker %llu", (unsigned long long)(uintptr_t)section) > 0 &&
             UpdateProcThreadAttribute(info.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
                                       &section, sizeof(section), NULL, NULL) &&
             UpdateProcThreadAttribute(info.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST,
                                       &job, sizeof(job), NULL, NULL) &&
             CreateProcessW(exe, cmd, NULL, NULL, TRUE, EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW,
                            NULL, NULL, &info.StartupInfo, child);
        DeleteProcThreadAttributeList(info.lpAttributeList);
    }
    LocalFree(info.lpAttributeList);
    return ok;
}

static void send_reply(HANDLE pipe, const Observer *who, const char *request, const Exchange *data) {
    DWORD n = data->length;
    if (!n || n > REPLY_MAX) return;
    char packet[4 + REPLY_MAX + 1];
    memcpy(packet, &n, 4); // Windows ARM64 is little endian.
    memcpy(packet + 4, data->reply, n);
    packet[4 + n] = 0;
    DWORD extra;
    if (memchr(packet + 4, 0, n) || !reply_ok(request, packet + 4) ||
        !PeekNamedPipe(pipe, NULL, 0, NULL, &extra, NULL) || extra || !trusted_server(pipe, who)) return;
    ULONGLONG deadline = GetTickCount64() + 1000;
    for (DWORD sent = 0; sent < 4 + n;) {
        DWORD written = transfer(pipe, TRUE, packet + sent, 4 + n - sent, deadline);
        if (!written) return;
        sent += written;
    }
}

// Return FALSE only if the observer must stop rather than risk overlapping workers.
static BOOL serve(HANDLE pipe, const Observer *who, const wchar_t *exe, HANDLE job) {
    char request[REQUEST_MAX + 1] = {0};
    if (!trusted_server(pipe, who) || !read_request(pipe, request)) return TRUE;
    SECURITY_ATTRIBUTES inherit = {sizeof(inherit), NULL, TRUE};
    HANDLE section = CreateFileMappingW(INVALID_HANDLE_VALUE, &inherit, PAGE_READWRITE, 0, sizeof(Exchange), NULL);
    if (!section) return TRUE;
    Exchange *data = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, sizeof(*data));
    BOOL again = TRUE;
    if (data) {
        memcpy(data->request, request, sizeof(request));
        PROCESS_INFORMATION child;
        ULONGLONG deadline = GetTickCount64() + 6000;
        if (start_worker(exe, job, section, &child)) {
            CloseHandle(child.hThread);
            DWORD code;
            if (WaitForSingleObject(child.hProcess, remaining(deadline)) != WAIT_OBJECT_0) {
                TerminateProcess(child.hProcess, 1);
                again = WaitForSingleObject(child.hProcess, 1000) == WAIT_OBJECT_0;
            } else if (remaining(deadline) && GetExitCodeProcess(child.hProcess, &code) && !code) {
                send_reply(pipe, who, request, data);
            }
            CloseHandle(child.hProcess);
        }
        UnmapViewOfFile(data);
    }
    CloseHandle(section);
    return again;
}

int wmain(int argc, wchar_t **argv) {
    Observer who;
    if (argc == 3 && !wcscmp(argv[1], L"--worker")) return desktop_user(&who) ? worker(argv[2]) : 1;
    DWORD mode, written;
    HANDLE console = GetStdHandle(STD_OUTPUT_HANDLE);
    if (argc != 1 || !GetConsoleMode(console, &mode) || !GetConsoleMode(GetStdHandle(STD_INPUT_HANDLE), &mode)) return 1;
    if (!desktop_user(&who)) {
        const wchar_t error[] = L"Start BridgeVM Button Observer as a normal desktop user, not as administrator.\r\n";
        WriteConsoleW(console, error, ARRAYSIZE(error) - 1, &written, NULL);
        return 1;
    }
    wchar_t exe[32768], name[80];
    DWORD length = GetModuleFileNameW(NULL, exe, ARRAYSIZE(exe));
    if (!length || length >= ARRAYSIZE(exe) ||
        swprintf(name, ARRAYSIZE(name), L"\\\\.\\pipe\\BridgeVM.Buttons.v1.%lu", who.session) <= 0) return 1;
    HANDLE job = CreateJobObjectW(NULL, NULL);
    if (!job) return 1;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits = {0};
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
    limits.BasicLimitInformation.ActiveProcessLimit = 1;
    const wchar_t notice[] = L"BridgeVM can read button names, IDs and positions in the foreground window.\r\n"
                             L"Press Ctrl+C or close this console to stop sharing.\r\n";
    if (SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, sizeof(limits)) &&
        WriteConsoleW(console, notice, ARRAYSIZE(notice) - 1, &written, NULL) && written == ARRAYSIZE(notice) - 1) {
        for (;; Sleep(200)) {
            if (!WaitNamedPipeW(name, 500)) continue;
            // GENERIC_WRITE would also ask for the right to create pipe instances.
            HANDLE pipe = CreateFileW(name, FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | READ_CONTROL,
                0, NULL, OPEN_EXISTING, FILE_FLAG_OVERLAPPED | SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS, NULL);
            if (pipe != INVALID_HANDLE_VALUE) {
                BOOL again = serve(pipe, &who, exe, job);
                CloseHandle(pipe);
                if (!again) break;
            }
        }
    }
    CloseHandle(job);
    return 1;
}
