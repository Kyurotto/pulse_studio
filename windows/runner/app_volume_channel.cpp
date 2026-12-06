#include "app_volume_channel.h"
#include "win32_window.h"

#include <audiopolicy.h>
#include <mmdeviceapi.h>
#include <windows.h>
#include <wrl/client.h>

#include <algorithm>
#include <memory>
#include <mutex>

using Microsoft::WRL::ComPtr;

namespace {

using EncodableValue = flutter::EncodableValue;
using EncodableMap = flutter::EncodableMap;

EncodableValue MakeVolumeMap(float volume, bool muted) {
  return EncodableValue(EncodableMap{
      {EncodableValue("volume"), EncodableValue(volume)},
      {EncodableValue("muted"), EncodableValue(muted)},
  });
}

}  // namespace

class AppVolumeChannel::Impl {
 public:
  explicit Impl(flutter::BinaryMessenger* messenger, Win32Window* window)
      : method_channel_(
            std::make_unique<flutter::MethodChannel<EncodableValue>>(
                messenger, "com.example.music/app_volume",
                &flutter::StandardMethodCodec::GetInstance())),
        window_(window) {
    // The Flutter platform thread may or may not have COM initialized. Treat a
    // mode mismatch (RPC_E_CHANGED_MODE) as "already initialized" and skip the
    // matching CoUninitialize.
    com_initialized_ =
        SUCCEEDED(::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED));

    method_channel_->SetMethodCallHandler(
        [this](const auto& call, auto result) {
          HandleMethod(call, std::move(result));
        });
  }

  ~Impl() {
    std::lock_guard<std::recursive_mutex> lock(mutex_);
    ReleaseSessionLocked();
    if (com_initialized_) ::CoUninitialize();
  }

  Impl(const Impl&) = delete;
  Impl& operator=(const Impl&) = delete;

 private:
  void HandleMethod(
      const flutter::MethodCall<EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
    if (call.method_name() == "getVolume") {
      float volume = 1.0f;
      BOOL muted = FALSE;
      if (!Read(&volume, &muted)) {
        result->Success(EncodableValue(EncodableMap{}));
        return;
      }
      result->Success(MakeVolumeMap(std::clamp(volume, 0.0f, 1.0f),
                                    muted != FALSE));
      return;
    }

    if (call.method_name() == "setVolume") {
      const auto* args = std::get_if<EncodableMap>(call.arguments());
      if (!args) {
        result->Error("invalid_arguments", "Expected a map");
        return;
      }
      const auto it = args->find(EncodableValue("volume"));
      const auto* volume =
          it == args->end() ? nullptr : std::get_if<double>(&it->second);
      if (!volume) {
        result->Error("invalid_arguments", "volume must be a number");
        return;
      }
      result->Success(EncodableValue(
          WriteVolume(static_cast<float>(*volume))));
      return;
    }

    if (call.method_name() == "setMuted") {
      const auto* args = std::get_if<EncodableMap>(call.arguments());
      if (!args) {
        result->Error("invalid_arguments", "Expected a map");
        return;
      }
      const auto it = args->find(EncodableValue("muted"));
      const auto* muted =
          it == args->end() ? nullptr : std::get_if<bool>(&it->second);
      if (!muted) {
        result->Error("invalid_arguments", "muted must be a bool");
        return;
      }
      result->Success(EncodableValue(WriteMuted(*muted)));
      return;
    }

    if (call.method_name() == "setWindowTheme") {
      const auto* args = std::get_if<EncodableMap>(call.arguments());
      if (!args) {
        result->Error("invalid_arguments", "Expected a map");
        return;
      }
      const auto it = args->find(EncodableValue("dark"));
      const auto* dark = it == args->end() ? nullptr
                                           : std::get_if<bool>(&it->second);
      if (!dark) {
        result->Error("invalid_arguments", "dark must be a bool");
        return;
      }
      if (window_) window_->SetDarkMode(*dark);
      result->Success();
      return;
    }

    result->NotImplemented();
  }

  bool Read(float* volume, BOOL* muted) {
    std::lock_guard<std::recursive_mutex> lock(mutex_);
    if (!EnsureSessionLocked() || !session_volume_) return false;
    return SUCCEEDED(session_volume_->GetMasterVolume(volume)) &&
           SUCCEEDED(session_volume_->GetMute(muted));
  }

  bool WriteVolume(float volume) {
    std::lock_guard<std::recursive_mutex> lock(mutex_);
    if (!EnsureSessionLocked() || !session_volume_) return false;
    return SUCCEEDED(session_volume_->SetMasterVolume(
        std::clamp(volume, 0.0f, 1.0f), nullptr));
  }

  bool WriteMuted(bool muted) {
    std::lock_guard<std::recursive_mutex> lock(mutex_);
    if (!EnsureSessionLocked() || !session_volume_) return false;
    return SUCCEEDED(
        session_volume_->SetMute(muted ? TRUE : FALSE, nullptr));
  }

  // Finds this process's WASAPI session. The AudioSessionKeepalive thread
  // keeps a session alive from launch, so it should exist even before playback
  // starts. The cached session is reacquired if the endpoint invalidated it.
  bool EnsureSessionLocked() {
    if (session_volume_) {
      AudioSessionState state = AudioSessionStateInactive;
      if (session_control_ &&
          SUCCEEDED(session_control_->GetState(&state)) &&
          state != AudioSessionStateExpired) {
        return true;
      }
      ReleaseSessionLocked();
    }

    ComPtr<IMMDeviceEnumerator> enumerator;
    ComPtr<IMMDevice> device;
    ComPtr<IAudioSessionManager2> manager;
    ComPtr<IAudioSessionEnumerator> sessions;
    if (FAILED(::CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                                  CLSCTX_ALL, IID_PPV_ARGS(&enumerator))) ||
        !enumerator ||
        FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device)) ||
        !device ||
        FAILED(device->Activate(
            __uuidof(IAudioSessionManager2), CLSCTX_ALL, nullptr,
            reinterpret_cast<void**>(manager.GetAddressOf()))) ||
        !manager || FAILED(manager->GetSessionEnumerator(&sessions)) ||
        !sessions) {
      return false;
    }

    int count = 0;
    if (FAILED(sessions->GetCount(&count))) return false;

    const DWORD pid = ::GetCurrentProcessId();
    for (int i = 0; i < count; ++i) {
      ComPtr<IAudioSessionControl> control;
      if (FAILED(sessions->GetSession(i, &control)) || !control) continue;

      ComPtr<IAudioSessionControl2> control2;
      DWORD session_pid = 0;
      if (FAILED(control.As(&control2)) || !control2 ||
          FAILED(control2->GetProcessId(&session_pid)) ||
          session_pid != pid) {
        continue;
      }

      AudioSessionState state = AudioSessionStateExpired;
      if (FAILED(control->GetState(&state)) ||
          state == AudioSessionStateExpired) {
        continue;
      }

      ComPtr<ISimpleAudioVolume> volume;
      if (FAILED(control.As(&volume)) || !volume) continue;

      session_control_ = control;
      session_volume_ = volume;
      return true;
    }
    return false;
  }

  void ReleaseSessionLocked() {
    session_control_.Reset();
    session_volume_.Reset();
  }

  std::unique_ptr<flutter::MethodChannel<EncodableValue>> method_channel_;
  Win32Window* window_;
  ComPtr<IAudioSessionControl> session_control_;
  ComPtr<ISimpleAudioVolume> session_volume_;
  std::recursive_mutex mutex_;
  bool com_initialized_ = false;
};

AppVolumeChannel::AppVolumeChannel(flutter::BinaryMessenger* messenger,
                                   Win32Window* window)
    : impl_(std::make_unique<Impl>(messenger, window)) {}

AppVolumeChannel::~AppVolumeChannel() = default;
