#include "flutter_window.h"

#include <flutter/standard_method_codec.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"

namespace {

constexpr UINT kTrayMessage = WM_APP + 41;
constexpr UINT kTrayOpen = 1, kTrayPause = 2, kTrayQuit = 3;

std::wstring Widen(const std::string& s) {
  if (s.empty()) return std::wstring();
  int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
  std::wstring w(n, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), w.data(), n);
  return w;
}

const flutter::EncodableValue* Field(const flutter::EncodableMap& m, const char* key) {
  auto it = m.find(flutter::EncodableValue(std::string(key)));
  return it == m.end() ? nullptr : &it->second;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  RegisterBackground();
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (tray_added_) {
    Shell_NotifyIconW(NIM_DELETE, &tray_);
    tray_added_ = false;
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // M8c: before Flutter sees WM_CLOSE (its exit request): while dubbing, closing only hides the window.
  switch (message) {
    case WM_CLOSE:
      if (keep_on_close_) {
        HideKodama();
        return 0;
      }
      break;
    case kTrayMessage:
      switch (LOWORD(lparam)) {
        case WM_LBUTTONUP:
          ShowKodama();
          SendAction("open");
          return 0;
        case WM_RBUTTONUP:
        case WM_CONTEXTMENU:
          ShowTrayMenu();
          return 0;
      }
      return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

void FlutterWindow::RegisterBackground() {
  background_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "kodama/background",
      &flutter::StandardMethodCodec::GetInstance());
  background_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        const std::string& m = call.method_name();
        if (m == "keepOnClose") {
          if (const auto* v = std::get_if<bool>(call.arguments())) keep_on_close_ = *v;
          result->Success();
        } else if (m == "tray") {
          if (const auto* a = std::get_if<flutter::EncodableMap>(call.arguments())) {
            const auto* v = Field(*a, "visible");
            tray_visible_ = v && std::holds_alternative<bool>(*v) && std::get<bool>(*v);
            const auto* p = Field(*a, "canPause");
            can_pause_ = p && std::holds_alternative<bool>(*p) && std::get<bool>(*p);
            const auto* t = Field(*a, "title");
            tray_title_ = t && std::holds_alternative<std::string>(*t) ? Widen(std::get<std::string>(*t)) : L"";
            tray_lines_.clear();
            const auto* l = Field(*a, "lines");
            if (l && std::holds_alternative<flutter::EncodableList>(*l)) {
              for (const auto& e : std::get<flutter::EncodableList>(*l)) {
                if (std::holds_alternative<std::string>(e)) tray_lines_.push_back(Widen(std::get<std::string>(e)));
              }
            }
          }
          RefreshTray();
          result->Success();
        } else if (m == "show") {
          ShowKodama();
          result->Success();
        } else if (m == "hide") {
          HideKodama();
          result->Success();
        } else {
          result->NotImplemented();
        }
      });
}

void FlutterWindow::ShowKodama() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  ShowWindow(hwnd, IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  SetForegroundWindow(hwnd);
  RefreshTray();
}

void FlutterWindow::HideKodama() {
  HWND hwnd = GetHandle();
  if (hwnd) ShowWindow(hwnd, SW_HIDE);
  RefreshTray();
}

void FlutterWindow::SendAction(const char* action) {
  if (background_channel_) {
    background_channel_->InvokeMethod("action", std::make_unique<flutter::EncodableValue>(std::string(action)));
  }
}

void FlutterWindow::RefreshTray() {
  HWND hwnd = GetHandle();
  if (!hwnd) return;
  // shown while something is dubbing, and always while the window is hidden (the way back to Kodama)
  const bool show = tray_visible_ || !IsWindowVisible(hwnd);
  if (!show) {
    if (tray_added_) Shell_NotifyIconW(NIM_DELETE, &tray_);
    tray_added_ = false;
    return;
  }
  tray_.cbSize = sizeof(tray_);
  tray_.hWnd = hwnd;
  tray_.uID = 1;
  tray_.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  tray_.uCallbackMessage = kTrayMessage;
  tray_.hIcon = LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON));
  std::wstring tip = tray_title_.empty() ? L"Kodama" : L"Kodama \u00b7 " + tray_title_;
  if (!tray_lines_.empty()) tip += L"\n" + tray_lines_.front();
  wcsncpy_s(tray_.szTip, tip.c_str(), _TRUNCATE);
  Shell_NotifyIconW(tray_added_ ? NIM_MODIFY : NIM_ADD, &tray_);
  tray_added_ = true;
}

void FlutterWindow::ShowTrayMenu() {
  HWND hwnd = GetHandle();
  HMENU menu = CreatePopupMenu();
  if (!menu) return;
  if (tray_lines_.empty()) {
    AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, L"Nothing is dubbing");
  }
  for (const auto& l : tray_lines_) AppendMenuW(menu, MF_STRING | MF_GRAYED, 0, l.c_str());
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayOpen, L"Open Kodama");
  AppendMenuW(menu, MF_STRING | (can_pause_ ? 0 : MF_GRAYED), kTrayPause, L"Pause all");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayQuit, L"Quit Kodama");
  POINT pt;
  GetCursorPos(&pt);
  SetForegroundWindow(hwnd);  // the menu closes when the user clicks elsewhere
  const UINT cmd = TrackPopupMenu(menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY, pt.x, pt.y, 0, hwnd, nullptr);
  DestroyMenu(menu);
  PostMessage(hwnd, WM_NULL, 0, 0);
  switch (cmd) {
    case kTrayOpen:
      ShowKodama();
      SendAction("open");
      break;
    case kTrayPause:
      SendAction("pauseAll");
      break;
    case kTrayQuit:
      SendAction("quit");
      break;
  }
}
