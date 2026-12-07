#ifndef RUNNER_SYSTEM_TRAY_H_
#define RUNNER_SYSTEM_TRAY_H_

#include <windows.h>

#include <functional>
#include <string>

// Owns the Windows notification-area icon and its right-click menu.
//
// The tray lives on the runner's UI thread. Actions are surfaced to the host
// window through a callback so this class stays independent of Flutter.
class SystemTray {
 public:
  // Posted to the owner window when the user interacts with the icon.
  static constexpr UINT kMessage = WM_APP + 1;

  // Receives "open", "play_pause", "next", "previous" and "exit".
  using ActionCallback = std::function<void(const std::string&)>;

  SystemTray() = default;
  ~SystemTray();

  SystemTray(const SystemTray&) = delete;
  SystemTray& operator=(const SystemTray&) = delete;

  // Creates the icon owned by |owner|. Returns false if the icon could not be
  // added (for example, when no shell is available).
  bool Create(HWND owner, ActionCallback action_callback);

  // Removes the icon. Safe to call more than once.
  void Destroy();

  // Updates the menu label and tooltip between Play and Pause.
  void SetPlaying(bool playing);

  // Shows a one-shot balloon; used for the first close-to-tray hint.
  void ShowBalloon(const std::wstring& title, const std::wstring& message);

  // Re-adds the icon after Windows Explorer restarts.
  void OnTaskbarCreated();

  // Handles the icon's callback message.
  void HandleMessage(WPARAM wparam, LPARAM lparam);

 private:
  bool AddIcon();
  void UpdateTooltip();
  void ShowContextMenu();
  void Dispatch(const char* action) const;
  void BuildTooltip(wchar_t* buffer, size_t length) const;

  HWND owner_ = nullptr;
  HICON icon_ = nullptr;
  bool added_ = false;
  bool playing_ = false;
  ActionCallback action_callback_;
};

#endif  // RUNNER_SYSTEM_TRAY_H_
