#include "flutter_window.h"

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <optional>
#include <string>
#include <variant>

#include "flutter/generated_plugin_registrant.h"

#ifdef PULSE_MANUAL_FIREBASE_PLUGINS
// Only compiled when windows/CMakeLists.txt had to add the Firebase plugins
// itself because the generated plugin list omitted them.
#include <cloud_firestore/cloud_firestore_plugin_c_api.h>
#include <firebase_auth/firebase_auth_plugin_c_api.h>
#include <firebase_core/firebase_core_plugin_c_api.h>
#endif

using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

// Deferred quit: destroying the window from inside a Dart->native method call
// would tear down the engine while it is still on the stack.
constexpr UINT kQuitMessage = WM_APP + 2;

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  audio_session_keepalive_.Start();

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
#ifdef PULSE_MANUAL_FIREBASE_PLUGINS
  // Fallback for Flutter tool versions that omit the Firebase plugins from
  // generated_plugin_registrant.cc (see windows/CMakeLists.txt). Without this
  // Firebase never initializes and every playlist import stays local-only.
  FirebaseCorePluginCApiRegisterWithRegistrar(
      flutter_controller_->engine()->GetRegistrarForPlugin(
          "FirebaseCorePluginCApi"));
  CloudFirestorePluginCApiRegisterWithRegistrar(
      flutter_controller_->engine()->GetRegistrarForPlugin(
          "CloudFirestorePluginCApi"));
  FirebaseAuthPluginCApiRegisterWithRegistrar(
      flutter_controller_->engine()->GetRegistrarForPlugin(
          "FirebaseAuthPluginCApi"));
#endif
  app_volume_channel_ = std::make_unique<AppVolumeChannel>(
      flutter_controller_->engine()->messenger(), this);

  // Register the notification-area icon before the first frame so a closed
  // window can hide into an already-visible tray entry.
  taskbar_created_message_ = ::RegisterWindowMessageW(L"TaskbarCreated");
  show_window_message_ = ::RegisterWindowMessageW(L"PulseStudioShowWindow");

  system_tray_channel_ =
      std::make_unique<flutter::MethodChannel<EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.example.music/system_tray",
          &flutter::StandardMethodCodec::GetInstance());
  system_tray_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        if (call.method_name() == "setPlaying") {
          if (system_tray_ != nullptr) {
            const auto* arguments = std::get_if<EncodableMap>(call.arguments());
            bool playing = false;
            if (arguments != nullptr) {
              const auto it = arguments->find(EncodableValue("playing"));
              if (it != arguments->end()) {
                const auto* value = std::get_if<bool>(&it->second);
                if (value != nullptr) {
                  playing = *value;
                }
              }
            }
            system_tray_->SetPlaying(playing);
          }
          result->Success();
          return;
        }
        if (call.method_name() == "exit") {
          // Dart has already stopped playback and flushed state. Defer the
          // destroy until this method call returns to the engine.
          result->Success();
          force_quit_ = true;
          if (GetHandle() != nullptr) {
            ::PostMessage(GetHandle(), kQuitMessage, 0, 0);
          }
          return;
        }
        result->NotImplemented();
      });

  system_tray_ = std::make_unique<SystemTray>();
  system_tray_->Create(GetHandle(), [this](const std::string& action) {
    OnTrayAction(action);
  });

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
  audio_session_keepalive_.Stop();

  if (system_tray_ != nullptr) {
    system_tray_->Destroy();
    system_tray_.reset();
  }
  system_tray_channel_.reset();

  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::HideToTray() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr || !::IsWindowVisible(hwnd)) {
    return;
  }

  // Hiding the window removes its taskbar button but leaves the Flutter engine
  // and the audio players running.
  ::ShowWindow(hwnd, SW_HIDE);

  if (!tray_hint_shown_ && system_tray_ != nullptr) {
    tray_hint_shown_ = true;
    system_tray_->ShowBalloon(
        L"Pulse Studio",
        L"Still playing. Click the tray icon to reopen.");
  }

  NotifyTrayVisibility(false);
}

void FlutterWindow::RestoreFromTray() {
  HWND hwnd = GetHandle();
  if (hwnd == nullptr) {
    return;
  }

  ::ShowWindow(hwnd, SW_SHOW);
  ::ShowWindow(hwnd, SW_RESTORE);
  ::SetForegroundWindow(hwnd);

  if (flutter_controller_) {
    flutter_controller_->ForceRedraw();
  }

  NotifyTrayVisibility(true);
}

void FlutterWindow::NotifyTrayVisibility(bool visible) {
  if (!system_tray_channel_) {
    return;
  }
  system_tray_channel_->InvokeMethod(
      "onVisibilityChanged",
      std::make_unique<EncodableValue>(visible));
}

void FlutterWindow::OnTrayAction(const std::string& action) {
  if (action == "open") {
    RestoreFromTray();
    return;
  }

  if (system_tray_channel_) {
    system_tray_channel_->InvokeMethod(
        "onTrayAction",
        std::make_unique<EncodableValue>(action));
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (show_window_message_ != 0 && message == show_window_message_) {
    RestoreFromTray();
    return 0;
  }

  // The close button hides to the tray instead of quitting. Only the tray's
  // Exit action (force_quit_) is allowed to destroy the window.
  if (message == WM_CLOSE && !force_quit_) {
    HideToTray();
    return 0;
  }

  if (message == kQuitMessage) {
    force_quit_ = true;
    ::DestroyWindow(hwnd);
    return 0;
  }

  // Remove the tray icon while the window handle is still valid.
  if (message == WM_DESTROY && system_tray_ != nullptr) {
    system_tray_->Destroy();
    system_tray_.reset();
  }

  if (system_tray_ != nullptr && message == SystemTray::kMessage) {
    system_tray_->HandleMessage(wparam, lparam);
    return 0;
  }

  if (taskbar_created_message_ != 0 && message == taskbar_created_message_) {
    if (system_tray_ != nullptr) {
      system_tray_->OnTaskbarCreated();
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
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
