#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // A second launch while the app is hidden to the tray should reopen the
  // existing window instead of starting another process (and tray icon).
  // Hold mutex ownership for the whole process lifetime so a retrying launch
  // can be elected as the successor instead of treating an existing handle as
  // proof that another instance will create a window.
  HANDLE single_instance =
      ::CreateMutexW(nullptr, TRUE, L"Local\\PulseStudioSingleInstance");
  if (single_instance == nullptr) {
    return EXIT_FAILURE;
  }
  bool is_owner = ::GetLastError() != ERROR_ALREADY_EXISTS;
  if (!is_owner) {
    const UINT show_message =
        ::RegisterWindowMessageW(L"PulseStudioShowWindow");
    // Retry briefly in case the existing instance is still creating its window
    // or tearing down right before releasing its mutex ownership. One waiter
    // acquires ownership (`WAIT_ABANDONED`) and continues startup.
    const ULONGLONG deadline = ::GetTickCount64() + 5000;
    while (::GetTickCount64() < deadline) {
      if (HWND existing =
              ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"Pulse Studio")) {
        if (show_message != 0 &&
            ::PostMessageW(existing, show_message, 0, 0) != 0) {
          ::CloseHandle(single_instance);
          return EXIT_SUCCESS;
        }
      }
      const DWORD mutex_wait = ::WaitForSingleObject(single_instance, 100);
      if (mutex_wait == WAIT_OBJECT_0 || mutex_wait == WAIT_ABANDONED) {
        is_owner = true;
        break;
      }
    }
    if (!is_owner) {
      // Another instance is still active but could not be signaled.
      ::CloseHandle(single_instance);
      return EXIT_FAILURE;
    }
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"Pulse Studio", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  if (single_instance != nullptr) {
    ::ReleaseMutex(single_instance);
    ::CloseHandle(single_instance);
  }
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
