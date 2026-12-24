#define NOMINMAX
#define UNICODE
#define _UNICODE
#include "include/WindowsUI.h"

#include <windows.h>
#include <windowsx.h>
#include <algorithm>
#include <dwmapi.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <objidl.h>
#include <gdiplus.h>
#include <wrl.h>
#include <WebView2.h>
#include <future>
#include <string>
#include <thread>

using Microsoft::WRL::Callback;
using Microsoft::WRL::ComPtr;

namespace {

const wchar_t *kMainClass = L"AgentScopeMain";
const wchar_t *kPanelClass = L"AgentScopePanel";
constexpr UINT kTrayMessage = WM_APP + 1, kUpdate = WM_APP + 2, kNotify = WM_APP + 3;
constexpr UINT kTrayId = 1;
enum Command : UINT { kOpen = 1, kFinished, kStartup, kQuit };

struct Update { int active, dot; std::wstring tooltip; };
struct Notice { std::wstring title, body, session; bool urgent; };

/// One top-level window with the browser component filling it.
struct Page {
    HWND window = nullptr;
    ComPtr<ICoreWebView2Controller> controller;
    ComPtr<ICoreWebView2> view;
    std::wstring pending;  // message for the page, sent once it has loaded
    bool loaded = false;
};

std::wstring g_url, g_folder, g_notified_session;
Page g_main, g_panel;
ComPtr<ICoreWebView2Environment> g_environment;
bool g_environment_requested = false, g_notify_finished = false, g_tray_added = false;
void (*g_on_notify_finished)(bool) = nullptr;
void (*g_on_quit)() = nullptr;
UINT g_open_message, g_taskbar_created;
HICON g_tray_icon = nullptr;
Update g_state{0, AS_DOT_NONE, L"AgentScope"};
ULONGLONG g_panel_hidden_at = 0;

std::wstring text(const uint16_t *value) { return value ? reinterpret_cast<const wchar_t *>(value) : L""; }

bool light_setting(const wchar_t *name) {
    DWORD value = 1, size = sizeof value;
    RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", name, RRF_RT_REG_DWORD, nullptr, &value, &size);
    return value != 0;
}
COLORREF surface() { return light_setting(L"AppsUseLightTheme") ? RGB(0xF6, 0xF6, 0xF7) : RGB(0x23, 0x23, 0x25); }

void apply_theme(HWND window) {
    BOOL dark = !light_setting(L"AppsUseLightTheme");
    DwmSetWindowAttribute(window, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &dark, sizeof dark);
}

// ---- Tray icon

/// The macOS menu bar glyph, or the number of working agents, with the attention dot.
HICON draw_icon(int active, int dot) {
    using namespace Gdiplus;
    int size = GetSystemMetricsForDpi(SM_CXSMICON, GetDpiForSystem());
    Bitmap bitmap(size, size, PixelFormat32bppARGB);
    Graphics g(&bitmap);
    g.SetSmoothingMode(SmoothingModeAntiAlias);
    g.SetTextRenderingHint(TextRenderingHintAntiAliasGridFit);
    g.Clear(Color(0, 0, 0, 0));
    Color ink = light_setting(L"SystemUsesLightTheme") ? Color(255, 29, 29, 31) : Color(255, 255, 255, 255);
    float s = size / 24.0f;
    if (active > 0) {
        std::wstring label = active > 99 ? L"99" : std::to_wstring(active);
        FontFamily family(L"Segoe UI");
        Font font(&family, size * (label.size() > 1 ? 0.72f : 0.92f), FontStyleBold, UnitPixel);
        StringFormat format(StringFormat::GenericTypographic());
        format.SetAlignment(StringAlignmentCenter);
        format.SetLineAlignment(StringAlignmentCenter);
        SolidBrush brush(ink);
        g.DrawString(label.c_str(), -1, &font, RectF(0, 0, float(size), float(size)), &format, &brush);
    } else {
        Pen pen(ink, 2.4f * s);
        pen.SetStartCap(LineCapRound);
        pen.SetEndCap(LineCapRound);
        const float circles[3][2] = {{5, 6}, {19, 6}, {12, 18}};
        for (auto &c : circles) g.DrawEllipse(&pen, (c[0] - 2.8f) * s, (c[1] - 2.8f) * s, 5.6f * s, 5.6f * s);
        g.DrawLine(&pen, 7 * s, 8.5f * s, 10.4f * s, 15 * s);
        g.DrawLine(&pen, 17 * s, 8.5f * s, 13.6f * s, 15 * s);
    }
    if (dot != AS_DOT_NONE) {
        Color color = dot == AS_DOT_NEEDS_YOU ? Color(255, 232, 137, 12) : dot == AS_DOT_FAILED ? Color(255, 217, 63, 63) : Color(255, 34, 160, 107);
        float d = size * 0.46f;
        g.SetCompositingMode(CompositingModeSourceCopy);  // clear a ring so the dot stands out from the number
        SolidBrush clear(Color(0, 0, 0, 0)), brush(color);
        g.FillEllipse(&clear, size - d - 1.0f, size - d - 1.0f, d + 1, d + 1);
        g.SetCompositingMode(CompositingModeSourceOver);
        g.FillEllipse(&brush, size - d, size - d, d - 0.5f, d - 0.5f);
    }
    HICON icon = nullptr;
    bitmap.GetHICON(&icon);
    return icon;
}

NOTIFYICONDATAW tray_data() {
    NOTIFYICONDATAW data{};
    data.cbSize = sizeof data;
    data.hWnd = g_main.window;
    data.uID = kTrayId;
    return data;
}

void refresh_tray() {
    HICON old = g_tray_icon;
    g_tray_icon = draw_icon(g_state.active, g_state.dot);
    NOTIFYICONDATAW data = tray_data();
    data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP;
    data.uCallbackMessage = kTrayMessage;
    data.hIcon = g_tray_icon;
    lstrcpynW(data.szTip, g_state.tooltip.c_str(), ARRAYSIZE(data.szTip));
    if (!g_tray_added || !Shell_NotifyIconW(NIM_MODIFY, &data)) {
        g_tray_added = Shell_NotifyIconW(NIM_ADD, &data);
        data.uVersion = NOTIFYICON_VERSION_4;
        Shell_NotifyIconW(NIM_SETVERSION, &data);
    }
    if (old) DestroyIcon(old);
}

void show_notice(const Notice &notice) {
    g_notified_session = notice.session;
    NOTIFYICONDATAW data = tray_data();
    data.uFlags = NIF_INFO;
    data.dwInfoFlags = NIIF_USER | NIIF_LARGE_ICON | NIIF_RESPECT_QUIET_TIME | (notice.urgent ? 0 : NIIF_NOSOUND);
    data.hBalloonIcon = static_cast<HICON>(LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(1), IMAGE_ICON,
        GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), LR_SHARED));
    lstrcpynW(data.szInfoTitle, notice.title.c_str(), ARRAYSIZE(data.szInfoTitle));
    lstrcpynW(data.szInfo, notice.body.c_str(), ARRAYSIZE(data.szInfo));
    Shell_NotifyIconW(NIM_MODIFY, &data);
}

// ---- Pages

void fit(Page &page) {
    if (!page.controller) return;
    RECT bounds;
    GetClientRect(page.window, &bounds);
    page.controller->put_Bounds(bounds);
}

void send(Page &page, const std::wstring &message) {
    if (page.loaded) page.view->PostWebMessageAsString(message.c_str());
    else page.pending = message;
}

void open_main(const std::wstring &session = L"");

void setup(Page &page, const std::wstring &url) {
    ComPtr<ICoreWebView2Settings> settings;
    page.view->get_Settings(&settings);
    settings->put_AreDevToolsEnabled(FALSE);
    settings->put_AreDefaultContextMenusEnabled(FALSE);
    settings->put_IsStatusBarEnabled(FALSE);
    settings->put_AreHostObjectsAllowed(FALSE);
    EventRegistrationToken token;
    // Only the local page: nothing it shows can lead the window elsewhere.
    page.view->add_NavigationStarting(Callback<ICoreWebView2NavigationStartingEventHandler>(
        [](ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *args) -> HRESULT {
            LPWSTR uri = nullptr;
            if (SUCCEEDED(args->get_Uri(&uri)) && uri && wcsncmp(uri, g_url.c_str(), g_url.size()) != 0) args->put_Cancel(TRUE);
            CoTaskMemFree(uri);
            return S_OK;
        }).Get(), &token);
    page.view->add_NewWindowRequested(Callback<ICoreWebView2NewWindowRequestedEventHandler>(
        [](ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *args) -> HRESULT { return args->put_Handled(TRUE); }).Get(), &token);
    page.view->add_NavigationCompleted(Callback<ICoreWebView2NavigationCompletedEventHandler>(
        [&page](ICoreWebView2 *view, ICoreWebView2NavigationCompletedEventArgs *) -> HRESULT {
            page.loaded = true;
            if (!page.pending.empty()) view->PostWebMessageAsString(page.pending.c_str());
            page.pending.clear();
            return S_OK;
        }).Get(), &token);
    // "open" or "open:<session id>", from the panel.
    page.view->add_WebMessageReceived(Callback<ICoreWebView2WebMessageReceivedEventHandler>(
        [](ICoreWebView2 *, ICoreWebView2WebMessageReceivedEventArgs *args) -> HRESULT {
            LPWSTR message = nullptr;
            if (SUCCEEDED(args->TryGetWebMessageAsString(&message)) && message && wcsncmp(message, L"open", 4) == 0)
                open_main(message[4] == L':' ? message + 5 : L"");
            CoTaskMemFree(message);
            return S_OK;
        }).Get(), &token);
    page.view->Navigate(url.c_str());
}

void create_view(Page &page, const std::wstring &url) {
    g_environment->CreateCoreWebView2Controller(page.window, Callback<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler>(
        [&page, url](HRESULT result, ICoreWebView2Controller *controller) -> HRESULT {
            if (FAILED(result) || !controller) return result;
            page.controller = controller;
            controller->get_CoreWebView2(&page.view);
            ComPtr<ICoreWebView2Controller2> colored;
            if (SUCCEEDED(page.controller.As(&colored))) {
                COLORREF c = surface();
                colored->put_DefaultBackgroundColor({255, GetRValue(c), GetGValue(c), GetBValue(c)});
            }
            setup(page, url);
            fit(page);
            controller->put_IsVisible(IsWindowVisible(page.window));
            return S_OK;
        }).Get());
}

void request_environment() {
    if (g_environment_requested) return;
    g_environment_requested = true;
    HRESULT result = CreateCoreWebView2EnvironmentWithOptions(nullptr, (g_folder + L"\\webview").c_str(), nullptr,
        Callback<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler>([](HRESULT result, ICoreWebView2Environment *environment) -> HRESULT {
            if (FAILED(result)) return result;
            g_environment = environment;
            create_view(g_main, g_url);
            create_view(g_panel, g_url + L"?panel");
            return S_OK;
        }).Get());
    if (FAILED(result)) {
        // No WebView2 runtime (it is part of Windows 11): the browser shows the same page.
        g_environment_requested = false;
        ShellExecuteW(nullptr, L"open", g_url.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
    }
}

std::wstring placement_file() { return g_folder + L"\\window.bin"; }

void save_placement() {
    WINDOWPLACEMENT placement{sizeof placement};
    if (!GetWindowPlacement(g_main.window, &placement)) return;
    HANDLE file = CreateFileW(placement_file().c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, 0, nullptr);
    if (file == INVALID_HANDLE_VALUE) return;
    DWORD written;
    WriteFile(file, &placement, sizeof placement, &written, nullptr);
    CloseHandle(file);
}

/// Restores the saved place without showing the window. False when there is none on a connected screen.
bool restore_placement() {
    WINDOWPLACEMENT placement{};
    DWORD count = 0;
    HANDLE file = CreateFileW(placement_file().c_str(), GENERIC_READ, FILE_SHARE_READ, nullptr, OPEN_EXISTING, 0, nullptr);
    if (file == INVALID_HANDLE_VALUE) return false;
    ReadFile(file, &placement, sizeof placement, &count, nullptr);
    CloseHandle(file);
    if (count != sizeof placement || placement.length != sizeof placement) return false;
    if (!MonitorFromRect(&placement.rcNormalPosition, MONITOR_DEFAULTTONULL)) return false;
    bool maximized = placement.showCmd == SW_SHOWMAXIMIZED;
    placement.showCmd = SW_HIDE;
    SetWindowPlacement(g_main.window, &placement);
    if (maximized) SetPropW(g_main.window, L"maximize", reinterpret_cast<HANDLE>(1));
    return true;
}

void show(Page &page, bool visible) {
    if (page.controller) page.controller->put_IsVisible(visible);
    if (!visible) ShowWindow(page.window, SW_HIDE);
}

void hide_panel() {
    if (!IsWindowVisible(g_panel.window)) return;
    g_panel_hidden_at = GetTickCount64();
    show(g_panel, false);
}

void open_main(const std::wstring &session) {
    hide_panel();
    request_environment();
    if (!session.empty()) send(g_main, L"session:" + session);
    show(g_main, true);
    int command = IsIconic(g_main.window) ? SW_RESTORE : RemovePropW(g_main.window, L"maximize") ? SW_SHOWMAXIMIZED : SW_SHOW;
    ShowWindow(g_main.window, command);
    SetForegroundWindow(g_main.window);
    if (g_main.controller) g_main.controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
}

void toggle_panel() {
    // Clicking the icon first takes the focus from an open panel, which hides it.
    if (IsWindowVisible(g_panel.window) || GetTickCount64() - g_panel_hidden_at < 300) { hide_panel(); return; }
    request_environment();
    NOTIFYICONIDENTIFIER id{sizeof id};
    id.hWnd = g_main.window;
    id.uID = kTrayId;
    RECT icon{};
    if (FAILED(Shell_NotifyIconGetRect(&id, &icon))) {
        POINT cursor;
        GetCursorPos(&cursor);
        icon = {cursor.x, cursor.y, cursor.x, cursor.y};
    }
    MONITORINFO monitor{sizeof monitor};
    GetMonitorInfoW(MonitorFromRect(&icon, MONITOR_DEFAULTTONEAREST), &monitor);
    RECT area = monitor.rcWork;
    // Moved to the right screen first, so that its scale is known.
    SetWindowPos(g_panel.window, nullptr, area.left, area.top, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
    int dpi = GetDpiForWindow(g_panel.window), margin = MulDiv(12, dpi, 96);
    int width = MulDiv(340, dpi, 96), height = std::min<int>(MulDiv(520, dpi, 96), area.bottom - area.top - 2 * margin);
    int left = area.left + margin, right = area.right - width - margin;
    int x = std::max<int>(left, std::min<int>((icon.left + icon.right - width) / 2, right));
    int y = icon.top > (area.top + area.bottom) / 2 ? area.bottom - height - margin : area.top + margin;
    show(g_panel, true);
    SetWindowPos(g_panel.window, HWND_TOPMOST, x, y, width, height, SWP_SHOWWINDOW);
    fit(g_panel);
    SetForegroundWindow(g_panel.window);
    if (g_panel.controller) g_panel.controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
}

// ---- Start with Windows (in the tray), the usual per-user registry entry

const wchar_t *kRunKey = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";

std::wstring startup_command() {
    wchar_t path[32768];
    DWORD length = GetModuleFileNameW(nullptr, path, ARRAYSIZE(path));
    return L"\"" + std::wstring(path, length) + L"\" --tray";
}

/// Also false for an entry of a copy in another folder, so that turning it on moves it here.
bool starts_with_windows() {
    wchar_t value[32768];
    DWORD size = sizeof value;
    return RegGetValueW(HKEY_CURRENT_USER, kRunKey, L"AgentScope", RRF_RT_REG_SZ, nullptr, value, &size) == ERROR_SUCCESS
        && _wcsicmp(value, startup_command().c_str()) == 0;
}

void toggle_startup() {
    if (starts_with_windows()) {
        RegDeleteKeyValueW(HKEY_CURRENT_USER, kRunKey, L"AgentScope");
    } else {
        std::wstring command = startup_command();
        RegSetKeyValueW(HKEY_CURRENT_USER, kRunKey, L"AgentScope", REG_SZ, command.c_str(), DWORD((command.size() + 1) * sizeof(wchar_t)));
    }
}

void show_menu(int x, int y) {
    HMENU menu = CreatePopupMenu();
    AppendMenuW(menu, MF_STRING, kOpen, L"Open AgentScope");
    AppendMenuW(menu, MF_STRING | (g_notify_finished ? MF_CHECKED : 0), kFinished, L"Notify when an agent finishes");
    AppendMenuW(menu, MF_STRING | (starts_with_windows() ? MF_CHECKED : 0), kStartup, L"Start with Windows");
    AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(menu, MF_STRING, kQuit, L"Quit");
    SetMenuDefaultItem(menu, kOpen, FALSE);
    SetForegroundWindow(g_main.window);  // otherwise the menu stays open after a click elsewhere
    UINT command = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, x, y, 0, g_main.window, nullptr);
    DestroyMenu(menu);
    switch (command) {
    case kOpen: open_main(); break;
    case kFinished:
        g_notify_finished = !g_notify_finished;
        if (g_on_notify_finished) g_on_notify_finished(g_notify_finished);
        break;
    case kStartup: toggle_startup(); break;
    case kQuit: DestroyWindow(g_main.window); break;
    }
}

LRESULT CALLBACK main_proc(HWND window, UINT message, WPARAM w, LPARAM l) {
    if (message == g_open_message) { open_main(); return 1; }
    if (message == g_taskbar_created) { g_tray_added = false; refresh_tray(); return 0; }
    switch (message) {
    case kTrayMessage:
        switch (LOWORD(l)) {
        case NIN_SELECT: case NIN_KEYSELECT: toggle_panel(); break;
        case WM_CONTEXTMENU: show_menu(GET_X_LPARAM(w), GET_Y_LPARAM(w)); break;
        case NIN_BALLOONUSERCLICK: open_main(g_notified_session); break;
        }
        return 0;
    case kUpdate: {
        Update *update = reinterpret_cast<Update *>(l);
        bool changed = update->active != g_state.active || update->dot != g_state.dot || update->tooltip != g_state.tooltip;
        g_state = *update;
        delete update;
        if (changed) refresh_tray();
        return 0;
    }
    case kNotify: {
        Notice *notice = reinterpret_cast<Notice *>(l);
        show_notice(*notice);
        delete notice;
        return 0;
    }
    case WM_SIZE:
        if (g_main.controller) g_main.controller->put_IsVisible(w != SIZE_MINIMIZED && IsWindowVisible(window));
        fit(g_main);
        return 0;
    case WM_MOVE:
        if (g_main.controller) g_main.controller->NotifyParentWindowPositionChanged();
        return 0;
    case WM_GETMINMAXINFO: {
        int dpi = GetDpiForWindow(window);
        reinterpret_cast<MINMAXINFO *>(l)->ptMinTrackSize = {MulDiv(620, dpi, 96), MulDiv(440, dpi, 96)};
        return 0;
    }
    case WM_DPICHANGED: {
        RECT *r = reinterpret_cast<RECT *>(l);
        SetWindowPos(window, nullptr, r->left, r->top, r->right - r->left, r->bottom - r->top, SWP_NOZORDER | SWP_NOACTIVATE);
        return 0;
    }
    case WM_SETTINGCHANGE:
        apply_theme(window);
        refresh_tray();
        return 0;
    case WM_CLOSE:  // keeps running in the tray
        save_placement();
        show(g_main, false);
        return 0;
    case WM_ENDSESSION:
        if (w) save_placement();
        return 0;
    case WM_DESTROY: {
        if (IsWindowVisible(window)) save_placement();
        NOTIFYICONDATAW data = tray_data();
        Shell_NotifyIconW(NIM_DELETE, &data);
        PostQuitMessage(0);
        return 0;
    }
    }
    return DefWindowProcW(window, message, w, l);
}

LRESULT CALLBACK panel_proc(HWND window, UINT message, WPARAM w, LPARAM l) {
    switch (message) {
    case WM_ACTIVATE: if (LOWORD(w) == WA_INACTIVE) hide_panel(); return 0;
    case WM_SIZE: fit(g_panel); return 0;
    case WM_CLOSE: hide_panel(); return 0;
    }
    return DefWindowProcW(window, message, w, l);
}

void run(bool show_window, std::promise<void> ready) {
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    Gdiplus::GdiplusStartupInput input;
    ULONG_PTR gdiplus;
    Gdiplus::GdiplusStartup(&gdiplus, &input, nullptr);
    SetCurrentProcessExplicitAppUserModelID(L"AgentScope");
    g_open_message = RegisterWindowMessageW(L"AgentScope.Open");
    g_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");

    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSEXW type{sizeof type};
    type.hInstance = instance;
    type.hIcon = LoadIconW(instance, MAKEINTRESOURCEW(1));
    type.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    type.hbrBackground = CreateSolidBrush(surface());
    type.lpfnWndProc = main_proc;
    type.lpszClassName = kMainClass;
    RegisterClassExW(&type);
    type.lpfnWndProc = panel_proc;
    type.lpszClassName = kPanelClass;
    RegisterClassExW(&type);

    int dpi = GetDpiForSystem();
    g_main.window = CreateWindowExW(0, kMainClass, L"AgentScope", WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT,
        MulDiv(1180, dpi, 96), MulDiv(780, dpi, 96), nullptr, nullptr, instance, nullptr);
    g_panel.window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_TOPMOST, kPanelClass, L"AgentScope", WS_POPUP, 0, 0,
        MulDiv(340, dpi, 96), MulDiv(520, dpi, 96), nullptr, nullptr, instance, nullptr);
    apply_theme(g_main.window);
    int round = 2;
    DwmSetWindowAttribute(g_panel.window, 33 /* DWMWA_WINDOW_CORNER_PREFERENCE */, &round, sizeof round);
    restore_placement();
    refresh_tray();
    ready.set_value();
    if (show_window) open_main();

    MSG message;
    while (GetMessageW(&message, nullptr, 0, 0) > 0) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    if (g_main.controller) g_main.controller->Close();
    if (g_panel.controller) g_panel.controller->Close();
    if (g_on_quit) g_on_quit();
}

}  // namespace

bool as_ui_activate_existing(void) {
    HWND window = FindWindowW(kMainClass, nullptr);
    if (!window) return false;
    DWORD process = 0;
    GetWindowThreadProcessId(window, &process);
    AllowSetForegroundWindow(process);
    DWORD_PTR result = 0;
    return SendMessageTimeoutW(window, RegisterWindowMessageW(L"AgentScope.Open"), 0, 0, SMTO_ABORTIFHUNG, 3000, &result) && result == 1;
}

void as_ui_start(const as_ui_options *options) {
    g_url = text(options->url);
    g_folder = text(options->data_folder);
    g_notify_finished = options->notify_finished;
    g_on_notify_finished = options->on_notify_finished;
    g_on_quit = options->on_quit;
    // Returns once the icon exists, so that no notification is lost at the start.
    std::promise<void> ready;
    std::future<void> started = ready.get_future();
    std::thread(run, options->show_window, std::move(ready)).detach();
    started.wait();
}

void as_ui_update(int32_t active, int32_t dot, const uint16_t *tooltip) {
    if (HWND window = g_main.window) {
        auto *update = new Update{active, dot, text(tooltip)};
        if (!PostMessageW(window, kUpdate, 0, reinterpret_cast<LPARAM>(update))) delete update;
    }
}

void as_ui_notify(const uint16_t *title, const uint16_t *body, const uint16_t *session, bool urgent) {
    if (HWND window = g_main.window) {
        auto *notice = new Notice{text(title), text(body), text(session), urgent};
        if (!PostMessageW(window, kNotify, 0, reinterpret_cast<LPARAM>(notice))) delete notice;
    }
}

void as_ui_error(const uint16_t *message) {
    MessageBoxW(nullptr, text(message).c_str(), L"AgentScope", MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND);
}
