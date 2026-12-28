#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <memory>
#ifdef MRDESK_CLIENT_RELEASE
#include <flutter/method_channel.h>
#endif

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

#ifdef MRDESK_CLIENT_RELEASE
  void EnableClientStartup(bool autostart) {
    client_startup_enabled_ = true;
    client_autostart_ = autostart;
  }
#endif

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
#ifdef MRDESK_CLIENT_RELEASE
  bool UpdatePanelCorners(HWND hwnd);
  bool panel_corners_ = false;
  int panel_width_ = 0;
  int panel_height_ = 0;
  int panel_diameter_ = 0;
  bool AddClientTrayIcon();
  void RemoveClientTrayIcon();
  void ShowClientWindow();
  bool client_startup_enabled_ = false;
  bool client_autostart_ = false;
  bool client_tray_added_ = false;
  UINT taskbar_created_ = 0;
  std::unique_ptr<flutter::MethodChannel<>> client_startup_channel_;
#endif

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Whether the engine has generated its first frame. Note that a generated
  // frame is not necessarily presented: the resize synchronization may reject
  // it (see kForceRedrawTimerId in the .cpp file).
  bool first_frame_rendered_ = false;

  // Number of force-redraw attempts made so far.
  UINT force_redraw_tries_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
