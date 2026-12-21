#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <memory>
#include <string>

#include "app_volume_channel.h"
#include "audio_session_keepalive.h"
#include "system_tray.h"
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
  // Hides the window to the notification area without tearing down Flutter.
  void HideToTray();
  // Restores and focuses the window from the tray.
  void RestoreFromTray();
  // Tells Dart whether the main window is currently visible.
  void NotifyTrayVisibility(bool visible);
  // Bridges a tray menu action to Dart.
  void OnTrayAction(const std::string& action);

  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // Keeps a silent WASAPI session open so Pulse Studio appears in Windows
  // Volume Mixer immediately on launch.
  AudioSessionKeepalive audio_session_keepalive_;
  std::unique_ptr<AppVolumeChannel> app_volume_channel_;

  // Windows notification-area icon and its Dart bridge.
  std::unique_ptr<SystemTray> system_tray_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      system_tray_channel_;

  // Re-registered by Explorer when the taskbar restarts.
  UINT taskbar_created_message_ = 0;

  // Posted by a second launch to restore this window from the tray.
  UINT show_window_message_ = 0;

  // Set once Dart has finished its exit cleanup and the window may close.
  bool force_quit_ = false;

  // Only show the "still running" balloon on the first close.
  bool tray_hint_shown_ = false;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
