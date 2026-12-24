// One query per fresh, caller-timed worker. A provider may block inside any COM call.
#include "button-reader.h"
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef BRIDGEVM_BUTTON_READER_TEST
#undef NDEBUG
#include <assert.h>
typedef struct { int32_t left, top, right, bottom; } RECT;
#else
#define COBJMACROS
#include <windows.h>
#include <dwmapi.h>
#include <uiautomationclient.h>
#endif

enum { MaxBytes = 24576, MaxRows = 128, MaxField = 512, FieldSize = 4 * ((MaxField + 2) / 3) + 1 };
typedef struct { char data[MaxBytes + 1]; int used, count; } Rows;

static bool decimal(const char **p, uint64_t max_value, uint64_t *result) {
    if (**p < '1' || **p > '9') return false;
    uint64_t n = 0;
    do {
        unsigned digit = *(*p)++ - '0';
        if (n > (max_value - digit) / 10) return false;
        n = n * 10 + digit;
    } while (**p >= '0' && **p <= '9');
    *result = n;
    return true;
}

static bool parse_request(const char *p, uint64_t *hwnd, uint64_t *pid) {
    if (!p) return false;
    for (int i = 0; i < 36; i++) {
        char c = *p++;
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (c != '-') return false;
        } else if (!(('0' <= c && c <= '9') || ('a' <= c && c <= 'f'))) return false;
    }
    return *p++ == ' ' && decimal(&p, INT64_MAX, hwnd) && *p++ == ' ' &&
           decimal(&p, UINT32_MAX, pid) && !*p;
}

// Match NativeWindowInventory.SeenFrame: the region box is relative to GetWindowRect,
// not the DWM frame. Widen before adding, and fail closed on disjoint explicit boxes.
static bool narrow(RECT *frame, RECT window, RECT box) {
    int64_t x = window.left, y = window.top;
    int64_t l = x + box.left, t = y + box.top, r = x + box.right, b = y + box.bottom;
    if (window.right <= x || window.bottom <= y || r <= l || b <= t ||
        r <= frame->left || b <= frame->top || l >= frame->right || t >= frame->bottom) return false;
    if (l > frame->left) frame->left = (int32_t)l;
    if (t > frame->top) frame->top = (int32_t)t;
    if (r < frame->right) frame->right = (int32_t)r;
    if (b < frame->bottom) frame->bottom = (int32_t)b;
    return true;
}

static bool on_screen(RECT r, uint32_t w, uint32_t h) {
    return w > 0 && w <= 16384 && h > 0 && h <= 16384 && r.left >= 0 && r.top >= 0 &&
           r.right > r.left && r.bottom > r.top && (uint32_t)r.right <= w && (uint32_t)r.bottom <= h;
}

// BoundingRectangle's double array is physical x, y, width, height (not right, bottom).
static bool inward(RECT frame, const double b[4], RECT *r) {
    double right = b[0] + b[2], bottom = b[1] + b[3];
    if (!(b[0] >= frame.left && b[1] >= frame.top && b[2] > 0 && b[3] > 0 &&
          right <= frame.right && bottom <= frame.bottom)) return false;
    *r = (RECT){(int)ceil(b[0]), (int)ceil(b[1]), (int)floor(right), (int)floor(bottom)};
    return r->right > r->left && r->bottom > r->top;
}

static void base64(const unsigned char *bytes, int n, char *out) {
    static const char alphabet[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    if (!n) *out++ = '-';
    for (int i = 0; i < n; i += 3) {
        unsigned a = bytes[i], b = i + 1 < n ? bytes[i + 1] : 0, c = i + 2 < n ? bytes[i + 2] : 0;
        *out++ = alphabet[a >> 2];
        *out++ = alphabet[((a & 3) << 4) | (b >> 4)];
        *out++ = i + 1 < n ? alphabet[((b & 15) << 2) | (c >> 6)] : '=';
        *out++ = i + 2 < n ? alphabet[c & 63] : '=';
    }
    *out = 0;
}

static bool add_row(Rows *rows, RECT r, const char *name, const char *id) {
    if (rows->count >= MaxRows) return false;
    int room = MaxBytes + 1 - rows->used;
    int n = snprintf(rows->data + rows->used, room, "\nBUTTON %d %d %d %d %s %s",
                     (int)r.left, (int)r.top, (int)(r.right - r.left), (int)(r.bottom - r.top), name, id);
    if (n < 0 || n >= room) return false;
    rows->used += n;
    rows->count++;
    return true;
}

static int finish(const char *request, RECT r, const Rows *rows, char *out, size_t capacity) {
    char header[128];
    int n = snprintf(header, sizeof header, "BVCONTROLS1 %s %d %d %d %d %d", request,
                     (int)r.left, (int)r.top, (int)(r.right - r.left), (int)(r.bottom - r.top), rows->count);
    if (n < 0 || n >= (int)sizeof header || n + rows->used > MaxBytes ||
        (size_t)(n + rows->used) > capacity) return 0;
    memcpy(out, header, n);
    memcpy(out + n, rows->data, rows->used);
    return n + rows->used;
}

#ifdef BRIDGEVM_BUTTON_READER_TEST
// Standalone synthetic checks: no Windows APIs, provider or desktop.
int main(void) {
    const char *request = "12345678-1234-1234-1234-123456789abc 42 7";
    uint64_t hwnd, pid;
    assert(parse_request(request, &hwnd, &pid) && hwnd == 42 && pid == 7);
    assert(parse_request("12345678-1234-1234-1234-123456789abc 9223372036854775807 4294967295", &hwnd, &pid));
    assert(!parse_request("12345678-1234-1234-1234-123456789abc 9223372036854775808 7", &hwnd, &pid));
    assert(!parse_request("12345678-1234-1234-1234-123456789abc 042 7", &hwnd, &pid));
    assert(!parse_request("12345678-1234-1234-1234-123456789abc 42 4294967296", &hwnd, &pid));
    RECT frame = {10, 20, 310, 220}, r;
    assert(inward(frame, (double[]){19.75, 29.5, 5.75, 8.75}, &r));
    assert(r.left == 20 && r.top == 30 && r.right == 25 && r.bottom == 38);
    assert(!inward(frame, (double[]){9.9, 20, 6, 10}, &r));
    assert(!inward(frame, (double[]){10, NAN, 5, 5}, &r));
    assert(!inward(frame, (double[]){10.25, 20, 0.5, 6}, &r));
    RECT seen = {0, 0, 384, 936};
    assert(narrow(&seen, (RECT){-8, -8, 392, 944}, (RECT){0, 589, 400, 944}));
    assert(seen.left == 0 && seen.top == 581 && seen.right == 384 && seen.bottom == 936);
    assert(on_screen(seen, 384, 936) && !on_screen(seen, 384, 935) && !on_screen(seen, 16385, 936));
    assert(!on_screen((RECT){0, 0, 0, 1}, 800, 600));
    assert(!narrow(&seen, (RECT){1, 1, 4, 4}, (RECT){0, 0, INT32_MAX, 40}));
    assert(!inward(seen, (double[]){10, 580, 20, 30}, &r));
    assert(inward(seen, (double[]){10, 581, 20, 30}, &r));
    Rows rows = {0};
    char field[FieldSize], out[MaxBytes + 1];
    base64((const unsigned char *)"A", 1, field);
    assert(add_row(&rows, r, field, "-"));
    const char expected[] = "BVCONTROLS1 12345678-1234-1234-1234-123456789abc 42 7 0 581 384 355 1"
                            "\nBUTTON 10 581 20 30 QQ== -";
    assert(finish(request, seen, &rows, out, sizeof out) == (int)sizeof expected - 1);
    assert(!memcmp(out, expected, sizeof expected - 1));
    rows = (Rows){0};
    for (int i = 0; i < MaxRows; i++) assert(add_row(&rows, r, field, "-"));
    assert(!add_row(&rows, r, field, "-"));
    rows = (Rows){0};
    unsigned char bytes[MaxField];
    memset(bytes, 'x', sizeof bytes);
    base64(bytes, MaxField, field);
    for (int i = 0; i < 17; i++) assert(add_row(&rows, (RECT){20, 30, 25, 38}, field, field));
    char last[FieldSize];
    base64(bytes, 168, last);
    assert(add_row(&rows, (RECT){20, 30, 25, 38}, field, last));
    assert(finish(request, frame, &rows, out, sizeof out) == MaxBytes);
    assert(!finish(request, frame, &rows, out, MaxBytes - 1));
    assert(add_row(&rows, (RECT){20, 30, 25, 38}, "-", "-"));
    assert(!finish(request, frame, &rows, out, sizeof out));
    return 0;
}
#else
typedef struct { HWND hwnd; DWORD pid; } Target;
typedef struct { RECT dwm, seen; DWORD width, height; } Frame;

static bool named(HANDLE obj, const wchar_t *expected) {
    wchar_t name[256];
    DWORD needed;
    return obj && GetUserObjectInformationW(obj, UOI_NAME, name, sizeof name, &needed) &&
           !_wcsicmp(name, expected);
}

static bool foreground(Target target) {
    HWND w = target.hwnd;
    DWORD pid;
    return GetForegroundWindow() == w && GetAncestor(w, GA_ROOT) == w &&
           GetWindowThreadProcessId(w, &pid) && pid == target.pid &&
           IsWindowVisible(w) && IsWindowEnabled(w) && !IsIconic(w);
}

static bool default_desktop(void) {
    HDESK input = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
    if (!input) return false;
    bool ok = named(GetProcessWindowStation(), L"WinSta0") && named(input, L"Default") &&
              named(GetThreadDesktop(GetCurrentThreadId()), L"Default");
    CloseDesktop(input);
    return ok;
}

static bool read_frame(Target target, Frame *f) {
    if (!default_desktop() || !foreground(target)) return false;
    // Just one active path fits, ruling out cloned outputs as well as extended desktops.
    UINT32 paths = 1, modes = 2;
    DISPLAYCONFIG_PATH_INFO path;
    DISPLAYCONFIG_MODE_INFO mode[2];
    DEVMODEW primary = {.dmSize = sizeof primary};
    if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, &paths, &path, &modes, mode, NULL) != ERROR_SUCCESS ||
        paths != 1 || !EnumDisplaySettingsW(NULL, ENUM_CURRENT_SETTINGS, &primary)) return false;
    f->width = primary.dmPelsWidth;
    f->height = primary.dmPelsHeight;
    HWND w = target.hwnd;
    DWORD style = (DWORD)GetWindowLongW(w, GWL_STYLE), cloaked;
    wchar_t name[256];
    // WINLIST checks popup eligibility before and after the query. A hosted app
    // such as Calculator can have both WS_POPUP and a full caption.
    if ((style & WS_CAPTION) != WS_CAPTION || !GetClassNameW(w, name, 256) ||
        !_wcsicmp(name, L"Shell_TrayWnd") || !_wcsicmp(name, L"Shell_SecondaryTrayWnd") ||
        DwmGetWindowAttribute(w, DWMWA_CLOAKED, &cloaked, sizeof cloaked) != S_OK || cloaked ||
        DwmGetWindowAttribute(w, DWMWA_EXTENDED_FRAME_BOUNDS, &f->dwm, sizeof f->dwm) != S_OK) return false;
    f->seen = f->dwm;
    RECT box, window;
    int kind = GetWindowRgnBox(w, &box);
    if ((kind == SIMPLEREGION || kind == COMPLEXREGION) &&
        (!GetWindowRect(w, &window) || !narrow(&f->seen, window, box))) return false;
    return on_screen(f->seen, f->width, f->height) && foreground(target);
}

static bool field(IUIAutomation *uia, IUIAutomationElement *button, PROPERTYID key, char *out) {
    VARIANT v = {0};
    bool ok = false;
    if (IUIAutomationElement_GetCurrentPropertyValueEx(button, key, TRUE, &v) == S_OK) {
        BOOL missing = FALSE;
        if (V_VT(&v) == VT_BSTR) {
            BSTR text = V_BSTR(&v);
            UINT units = SysStringLen(text);
            if (units <= MaxField && SysStringByteLen(text) == units * sizeof(WCHAR)) {
                unsigned char utf8[MaxField];
                int n = units ? WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, text, (int)units,
                                                   (char *)utf8, sizeof utf8, NULL, NULL) : 0;
                ok = !units || n > 0;
                if (ok) base64(utf8, n, out);
            }
        } else if (V_VT(&v) == VT_UNKNOWN && V_UNKNOWN(&v) &&
                   IUIAutomation_CheckNotSupported(uia, v, &missing) == S_OK && missing) {
            strcpy(out, "-");
            ok = true;
        }
    }
    VariantClear(&v);
    return ok;
}

// Missing or unusable geometry skips a button. A failed array read aborts the inventory.
static bool bounds(VARIANT *v, RECT frame, RECT *r, bool *inside) {
    *inside = false;
    if (V_VT(v) != (VT_ARRAY | VT_R8)) return true;
    SAFEARRAY *a = V_ARRAY(v);
    LONG lo, hi;
    VARTYPE type;
    if (!a || SafeArrayGetDim(a) != 1 || SafeArrayGetElemsize(a) != sizeof(double)) return true;
    if (SafeArrayGetVartype(a, &type) != S_OK) return false;
    if (type != VT_R8) return true;
    if (SafeArrayGetLBound(a, 1, &lo) != S_OK) return false;
    if (lo) return true;
    if (SafeArrayGetUBound(a, 1, &hi) != S_OK) return false;
    if (hi != 3) return true;
    double b[4];
    for (LONG i = 0; i < 4; i++) if (SafeArrayGetElement(a, &i, &b[i]) != S_OK) return false;
    *inside = inward(frame, b, r);
    return true;
}

static bool collect_button(IUIAutomation *uia, IUIAutomationElement *button, Target target, RECT frame, Rows *rows) {
    // Never use UIA defaults for an unknown flag. Hosted buttons need not have the root's PID.
    static const PROPERTYID keys[] = {UIA_ControlTypePropertyId, UIA_IsPasswordPropertyId,
                                      UIA_IsEnabledPropertyId, UIA_IsOffscreenPropertyId};
    for (size_t i = 0; i < sizeof keys / sizeof keys[0]; i++) {
        VARIANT v = {0};
        HRESULT hr = IUIAutomationElement_GetCurrentPropertyValueEx(button, keys[i], TRUE, &v);
        bool allowed = keys[i] == UIA_ControlTypePropertyId ? V_VT(&v) == VT_I4 && V_I4(&v) == UIA_ButtonControlTypeId :
            V_VT(&v) == VT_BOOL && V_BOOL(&v) == (keys[i] == UIA_IsEnabledPropertyId ? VARIANT_TRUE : VARIANT_FALSE);
        VariantClear(&v);
        if (hr != S_OK) return false;
        if (!allowed) return true;
    }
    RECT r;
    VARIANT v = {0};
    HRESULT hr = IUIAutomationElement_GetCurrentPropertyValueEx(button, UIA_BoundingRectanglePropertyId, TRUE, &v);
    bool inside;
    bool ok = hr == S_OK && bounds(&v, frame, &r, &inside);
    VariantClear(&v);
    if (!ok) return false;
    if (!inside) return true;
    if (!default_desktop() || !foreground(target)) return false;
    POINT center = {(r.left + r.right) / 2, (r.top + r.bottom) / 2};
    HWND hit = WindowFromPoint(center);
    if (!hit || GetAncestor(hit, GA_ROOT) != target.hwnd) return true;
    char name[FieldSize], id[FieldSize];
    return foreground(target) && rows->count < MaxRows &&
           field(uia, button, UIA_NamePropertyId, name) && field(uia, button, UIA_AutomationIdPropertyId, id) &&
           add_row(rows, r, name, id);
}

static bool collect(Target target, RECT frame, Rows *rows) {
    IUIAutomation *uia = NULL;
    IUIAutomationElement *root = NULL;
    IUIAutomationCondition *filter = NULL;
    IUIAutomationElementArray *buttons = NULL;
    VARIANT type = {0};
    V_VT(&type) = VT_I4;
    V_I4(&type) = UIA_ButtonControlTypeId;
    int count;
    bool ok = CoCreateInstance(&CLSID_CUIAutomation, NULL, CLSCTX_INPROC_SERVER, &IID_IUIAutomation,
                               (void **)&uia) == S_OK && uia &&
              IUIAutomation_ElementFromHandle(uia, target.hwnd, &root) == S_OK && root &&
              IUIAutomation_CreatePropertyCondition(uia, UIA_ControlTypePropertyId, type, &filter) == S_OK && filter &&
              IUIAutomationElement_FindAll(root, TreeScope_Descendants, filter, &buttons) == S_OK && buttons &&
              IUIAutomationElementArray_get_Length(buttons, &count) == S_OK && count >= 0;
    for (int i = 0; ok && i < count; i++) {
        IUIAutomationElement *button = NULL;
        ok = IUIAutomationElementArray_GetElement(buttons, i, &button) == S_OK && button &&
             collect_button(uia, button, target, frame, rows);
        if (button) IUIAutomationElement_Release(button);
    }
    if (buttons) IUIAutomationElementArray_Release(buttons);
    if (filter) IUIAutomationCondition_Release(filter);
    if (root) IUIAutomationElement_Release(root);
    if (uia) IUIAutomation_Release(uia);
    return ok;
}

int bridgevm_button_rows(const char *request, char *out, size_t capacity) {
    uint64_t hwnd, pid;
    if (!out || !capacity || !parse_request(request, &hwnd, &pid)) return 0;
    Target target = {(HWND)(uintptr_t)hwnd, (DWORD)pid};
    DPI_AWARENESS_CONTEXT old = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    if (!old) return 0;
    Rows rows = {0};
    Frame before, after;
    bool ok = SUCCEEDED(CoInitializeEx(NULL, COINIT_MULTITHREADED));
    if (ok) {
        ok = read_frame(target, &before) && collect(target, before.seen, &rows) && read_frame(target, &after) &&
             before.width == after.width && before.height == after.height &&
             EqualRect(&before.dwm, &after.dwm) && EqualRect(&before.seen, &after.seen);
        CoUninitialize();
    }
    if (!SetThreadDpiAwarenessContext(old) || !ok) return 0;
    return finish(request, before.seen, &rows, out, capacity);
}
#endif
