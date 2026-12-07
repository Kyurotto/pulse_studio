#include "system_tray.h"

#include <shellapi.h>

#include <cwchar>

#include "resource.h"

namespace {

constexpr UINT kTrayIconId = 1;

constexpr UINT kMenuOpen = 1;
constexpr UINT kMenuPlayPause = 2;
constexpr UINT kMenuNext = 3;
constexpr UINT kMenuPrevious = 4;
constexpr UINT kMenuExit = 5;

}  // namespace

SystemTray::~SystemTray() { Destroy(); }

bool SystemTray::Create(HWND owner, ActionCallback action_callback) {
  if (owner_ != nullptr) return added_;
  owner_ = owner;
  action_callback_ = std::move(action_callback);

  icon_ = static_cast<HICON>(::LoadImageW(
      ::GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON,
      ::GetSystemMetrics(SM_CXSMICON), ::GetSystemMetrics(SM_CYSMICON),
      LR_DEFAULTCOLOR));
  if (icon_ == nullptr) {
    icon_ = ::LoadIconW(::GetModuleHandleW(nullptr),
                        MAKEINTRESOURCEW(IDI_APP_ICON));
  }
  return AddIcon();
}

void SystemTray::Destroy() {
  if (added_ && owner_ != nullptr) {
    NOTIFYICONDATAW data{};
    data.cbSize = sizeof(data);
    data.hWnd = owner_;
    data.uID = kTrayIconId;
    ::Shell_NotifyIconW(NIM_DELETE, &data);
    added_ = false;
  }
  if (icon_ != nullptr) {
    ::DestroyIcon(icon_);
    icon_ = nullptr;
  }
  owner_ = nullptr;
  action_callback_ = nullptr;
}

void SystemTray::SetPlaying(bool playing) {
  if (playing_ == playing) return;
  playing_ = playing;
  UpdateTooltip();
}

void SystemTray::ShowBalloon(const std::wstring& title,
                             const std::wstring& message) {
  if (!added_ || owner_ == nullptr) return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = owner_;
  data.uID = kTrayIconId;
  data.uFlags = NIF_INFO;
  data.dwInfoFlags = NIIF_INFO;
  wcsncpy_s(data.szInfoTitle, title.c_str(), _TRUNCATE);
  wcsncpy_s(data.szInfo, message.c_str(), _TRUNCATE);
  ::Shell_NotifyIconW(NIM_MODIFY, &data);
}

void SystemTray::OnTaskbarCreated() {
  added_ = false;
  AddIcon();
}

void SystemTray::HandleMessage(WPARAM, LPARAM lparam) {
  switch (static_cast<UINT>(lparam)) {
    case WM_LBUTTONUP:
    case WM_LBUTTONDBLCLK:
      Dispatch("open");
      break;
    case WM_RBUTTONUP:
    case WM_CONTEXTMENU:
      ShowContextMenu();
      break;
    default:
      break;
  }
}

bool SystemTray::AddIcon() {
  if (added_ || owner_ == nullptr || icon_ == nullptr) return false;

  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = owner_;
  data.uID = kTrayIconId;
  data.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  data.uCallbackMessage = kMessage;
  data.hIcon = icon_;
  BuildTooltip(data.szTip, sizeof(data.szTip) / sizeof(data.szTip[0]));

  added_ = ::Shell_NotifyIconW(NIM_ADD, &data) != FALSE;
  return added_;
}

void SystemTray::UpdateTooltip() {
  if (!added_ || owner_ == nullptr) return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = owner_;
  data.uID = kTrayIconId;
  data.uFlags = NIF_TIP;
  BuildTooltip(data.szTip, sizeof(data.szTip) / sizeof(data.szTip[0]));
  ::Shell_NotifyIconW(NIM_MODIFY, &data);
}

void SystemTray::ShowContextMenu() {
  if (owner_ == nullptr) return;

  HMENU menu = ::CreatePopupMenu();
  if (menu == nullptr) return;

  ::AppendMenuW(menu, MF_STRING, kMenuOpen, L"Open Pulse Studio");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuPlayPause,
                playing_ ? L"Pause" : L"Play");
  ::AppendMenuW(menu, MF_STRING, kMenuNext, L"Next Track");
  ::AppendMenuW(menu, MF_STRING, kMenuPrevious, L"Previous Track");
  ::AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  ::AppendMenuW(menu, MF_STRING, kMenuExit, L"Exit");

  POINT cursor{};
  ::GetCursorPos(&cursor);
  // The menu needs its owner in the foreground or it will not dismiss when the
  // user clicks elsewhere.
  ::SetForegroundWindow(owner_);
  const UINT command =
      ::TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                       cursor.x, cursor.y, 0, owner_, nullptr);
  ::PostMessageW(owner_, WM_NULL, 0, 0);

  ::DestroyMenu(menu);

  switch (command) {
    case kMenuOpen:
      Dispatch("open");
      break;
    case kMenuPlayPause:
      Dispatch("play_pause");
      break;
    case kMenuNext:
      Dispatch("next");
      break;
    case kMenuPrevious:
      Dispatch("previous");
      break;
    case kMenuExit:
      Dispatch("exit");
      break;
    default:
      break;
  }
}

void SystemTray::Dispatch(const char* action) const {
  if (action_callback_) action_callback_(action);
}

void SystemTray::BuildTooltip(wchar_t* buffer, size_t length) const {
  if (buffer == nullptr || length == 0) return;
  const wchar_t* state = playing_ ? L" - Playing" : L" - Paused";
  buffer[0] = L'\0';
  wcsncpy_s(buffer, length, L"Pulse Studio", _TRUNCATE);
  wcsncat_s(buffer, length, state, _TRUNCATE);
}
