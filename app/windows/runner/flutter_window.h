#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <windows.h>
#include <shellapi.h>

#include <memory>
#include <string>
#include <vector>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // M8c: Kodama keeps working without its window (channel "kodama/background", lib/core/platform/background.dart):
  // closing the window hides it while dubbing; a notification-area (tray) icon with each job's progress, Open
  // Kodama, Pause all, Quit Kodama.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> background_channel_;
  bool keep_on_close_ = false;
  bool tray_visible_ = false;
  bool tray_added_ = false;
  bool can_pause_ = false;
  std::wstring tray_title_;
  std::vector<std::wstring> tray_lines_;
  NOTIFYICONDATAW tray_ = {};

  void RegisterBackground();
  void RefreshTray();
  void ShowTrayMenu();
  void ShowKodama();
  void HideKodama();
  void SendAction(const char* action);
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
