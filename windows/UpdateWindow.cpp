#include "pch.h"
#include "UpdateWindow.h"
#include "GeneratedI18n.hpp"
#include "LauncherPolicy.h"

#include <shellscalingapi.h>

#include <winrt/Microsoft.UI.Windowing.h>
#include <winrt/Microsoft.UI.Xaml.Automation.h>
#include <winrt/Windows.UI.Text.h>

#include <thread>
#include <utility>

namespace winrt::RivetHost::implementation {
namespace {

namespace mx = winrt::Microsoft::UI::Xaml;
namespace mxc = winrt::Microsoft::UI::Xaml::Controls;
namespace mxa = winrt::Microsoft::UI::Xaml::Automation;

std::wstring to_wide(std::string const& utf8_text) {
  if (utf8_text.empty()) return {};
  auto const size = ::MultiByteToWideChar(CP_UTF8, 0, utf8_text.data(),
                                          static_cast<int>(utf8_text.size()),
                                          nullptr, 0);
  std::wstring result(static_cast<std::size_t>(size > 0 ? size : 0), L'\0');
  if (size > 0) {
    ::MultiByteToWideChar(CP_UTF8, 0, utf8_text.data(),
                          static_cast<int>(utf8_text.size()),
                          result.data(), size);
  }
  return result;
}

// "system" follows the OS UI language, same resolution as the launcher.
std::string effective_language(std::string const& language) {
  if (language != "system") return language;
  return ((::GetUserDefaultUILanguage() & 0x3FF) == 0x0004) ? "zh" : "en";
}

std::wstring translated(std::string const& language, std::string_view key) {
  std::string const effective = effective_language(language);
  for (auto const& row : rivet_app::kI18nTable) {
    if (row.key == key) {
      return to_wide(std::string(effective == "en" ? row.en : row.zh));
    }
  }
  return to_wide(std::string(key));
}

// Positional {0}/{1} substitution for the shared i18n frames.
std::wstring frame(std::wstring text, std::wstring const& v0,
                   std::wstring const& v1 = {}) {
  auto const at0 = text.find(L"{0}");
  if (at0 != std::wstring::npos) text.replace(at0, 3, v0);
  auto const at1 = text.find(L"{1}");
  if (at1 != std::wstring::npos) text.replace(at1, 3, v1);
  return text;
}

// Same human size ladder as the macOS panel (MB with one decimal, KB, B).
std::wstring size_label(std::int64_t bytes) {
  if (bytes >= 1024 * 1024) {
    wchar_t buffer[64]{};
    ::swprintf_s(buffer, L"%.1f MB",
                 static_cast<double>(bytes) / (1024.0 * 1024.0));
    return buffer;
  }
  if (bytes >= 1024) return std::to_wstring(bytes / 1024) + L" KB";
  return std::to_wstring(bytes) + L" B";
}

void position_update(HWND hwnd, HMONITOR monitor) {
  if (!hwnd) return;
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  if (!monitor || !::GetMonitorInfoW(monitor, &info)) {
    POINT cursor{};
    ::GetCursorPos(&cursor);
    monitor = ::MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
    if (!::GetMonitorInfoW(monitor, &info)) return;
  }
  auto const& work = info.rcWork;
  UINT dpi = 96, dpiY = 96;
  if (FAILED(::GetDpiForMonitor(monitor, MDT_EFFECTIVE_DPI, &dpi, &dpiY))) {
    dpi = ::GetDpiForWindow(hwnd);
  }
  RECT chrome{};
  auto const style = static_cast<DWORD>(::GetWindowLongPtrW(hwnd, GWL_STYLE));
  auto const ex_style = static_cast<DWORD>(::GetWindowLongPtrW(hwnd, GWL_EXSTYLE));
  ::AdjustWindowRectExForDpi(&chrome, style, FALSE, ex_style, dpi);
  auto const frame = launcher::fit_update(
      work.left, work.top, work.right - work.left, work.bottom - work.top,
      dpi, chrome.right - chrome.left, chrome.bottom - chrome.top);
  auto place = [&] {
    ::SetWindowPos(hwnd, nullptr, frame.x, frame.y, frame.width, frame.height,
                   SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOOWNERZORDER);
  };
  // A cross-monitor move can synchronously apply WM_DPICHANGED's suggested
  // rectangle. Finish at the target size before revealing the window.
  auto const old_dpi = ::GetDpiForWindow(hwnd);
  place();
  if (old_dpi != ::GetDpiForWindow(hwnd)) place();
}

void set_automation_id(mx::FrameworkElement const& element, wchar_t const* id) {
  mxa::AutomationProperties::SetAutomationId(element, id);
}

}  // namespace

UpdateWindow::UpdateWindow(std::shared_ptr<rivet_app::API> api,
                           InstallHandoff handoff)
    : api_(std::move(api)), handoff_(std::move(handoff)) {}

void UpdateWindow::EnsureWindow() {
  if (window_ != nullptr) return;

  title_ = mxc::TextBlock{};
  title_.FontSize(15);
  title_.FontWeight(winrt::Windows::UI::Text::FontWeights::SemiBold());
  title_.TextAlignment(mx::TextAlignment::Center);
  title_.TextWrapping(mx::TextWrapping::Wrap);

  status_ = mxc::TextBlock{};
  status_.TextAlignment(mx::TextAlignment::Center);
  status_.TextWrapping(mx::TextWrapping::Wrap);
  status_.IsTextSelectionEnabled(true);
  status_.Opacity(0.85);
  set_automation_id(status_, L"fulcrum-update-status");

  ring_ = mxc::ProgressRing{};
  ring_.IsActive(false);
  ring_.Width(32);
  ring_.Height(32);
  ring_.HorizontalAlignment(mx::HorizontalAlignment::Center);

  bar_ = mxc::ProgressBar{};
  bar_.Minimum(0);
  bar_.Maximum(100);
  set_automation_id(bar_, L"fulcrum-update-progress");

  auto const make_button = [](wchar_t const* id) {
    mxc::Button button;
    mxc::TextBlock text;
    text.TextWrapping(mx::TextWrapping::Wrap);
    text.TextAlignment(mx::TextAlignment::Center);
    button.Content(text);
    set_automation_id(button, id);
    return button;
  };
  check_ = make_button(L"fulcrum-update-check");
  close_ = make_button(L"fulcrum-update-close");
  download_ = make_button(L"fulcrum-update-download");
  install_ = make_button(L"fulcrum-update-install");
  retry_ = make_button(L"fulcrum-update-retry");

  auto weak = weak_from_this();
  check_.Click([weak](auto const&, auto const&) {
    if (auto self = weak.lock()) self->StartCheck();
  });
  close_.Click([weak](auto const&, auto const&) {
    if (auto self = weak.lock()) self->Dismiss();
  });
  download_.Click([weak](auto const&, auto const&) {
    if (auto self = weak.lock()) self->StartDownload();
  });
  install_.Click([weak](auto const&, auto const&) {
    if (auto self = weak.lock()) self->StartInstall();
  });
  retry_.Click([weak](auto const&, auto const&) {
    if (auto self = weak.lock()) self->StartCheck();
  });

  // Only one primary action is visible at a time. Reserve Close's width
  // first so larger system text can wrap in the remaining column.
  auto buttons = mxc::Grid{};
  buttons.ColumnDefinitions().Append(mxc::ColumnDefinition{});
  auto tail = mxc::ColumnDefinition{};
  tail.Width({0, mx::GridUnitType::Auto});
  buttons.ColumnDefinitions().Append(tail);
  mxc::Grid::SetColumn(close_, 1);
  for (auto const& button : {download_, install_, retry_}) {
    button.Margin({0, 0, 8, 0});
  }
  buttons.HorizontalAlignment(mx::HorizontalAlignment::Center);
  buttons.Children().Append(check_);
  buttons.Children().Append(download_);
  buttons.Children().Append(install_);
  buttons.Children().Append(retry_);
  buttons.Children().Append(close_);

  auto panel = mxc::StackPanel{};
  panel.Spacing(12);
  panel.VerticalAlignment(mx::VerticalAlignment::Center);
  panel.Children().Append(title_);
  panel.Children().Append(ring_);
  panel.Children().Append(status_);
  panel.Children().Append(bar_);
  auto body = mxc::ScrollViewer{};
  body.HorizontalScrollMode(mxc::ScrollMode::Disabled);
  body.HorizontalScrollBarVisibility(mxc::ScrollBarVisibility::Disabled);
  body.VerticalScrollBarVisibility(mxc::ScrollBarVisibility::Auto);
  body.VerticalContentAlignment(mx::VerticalAlignment::Center);
  body.Content(panel);
  set_automation_id(body, L"fulcrum-update-body");

  auto content = mxc::Grid{};
  content.Padding({24, 16, 24, 16});
  content.RowSpacing(12);
  content.RowDefinitions().Append(mxc::RowDefinition{});
  auto actions = mxc::RowDefinition{};
  actions.Height({0, mx::GridUnitType::Auto});
  content.RowDefinitions().Append(actions);
  mxc::Grid::SetRow(buttons, 1);
  content.Children().Append(body);
  content.Children().Append(buttons);

  window_ = mx::Window{};
  window_.Title(L"Fulcrum");
  window_.Content(content);
  try {
    (void)rivet::system::ApplyAppIcon(window_);
  } catch (...) {
    // The icon is optional; never lose the update surface.
  }
  // Close hides, it does not destroy: a verified download keeps running
  // and every entry point can bring the same window back (macOS semantics).
  try {
    window_.AppWindow().Closing(
        [weak](winrt::Microsoft::UI::Windowing::AppWindow const&,
               winrt::Microsoft::UI::Windowing::AppWindowClosingEventArgs const&
                   args) {
          auto self = weak.lock();
          // QuitApplication (and the install handoff) marks the window
          // closable before Application.Exit; a veto here would keep the
          // whole process alive after an explicit quit.
          if (self != nullptr && self->allow_close_.load()) return;
          args.Cancel(true);
          if (self != nullptr) self->Dismiss();
        });
  } catch (...) {
  }

  poll_ = window_.DispatcherQueue().CreateTimer();
  poll_.Interval(std::chrono::milliseconds{700});
  poll_.Tick([weak](auto const&, auto const&) {
    if (auto self = weak.lock()) self->OnPollTick();
  });
}

void UpdateWindow::Show(HMONITOR monitor) {
  EnsureWindow();
  Paint();
  auto const hwnd = rivet::system::NativeWindowHandle(window_);
  if (hwnd && (::IsIconic(hwnd) || ::IsZoomed(hwnd))) ::ShowWindow(hwnd, SW_RESTORE);
  position_update(hwnd, monitor);
  try {
    window_.AppWindow().Show();
  } catch (...) {
  }
  window_.Activate();
  if (hwnd) {
    ::SetForegroundWindow(hwnd);
  }
}

void UpdateWindow::ShowAndCheck(HMONITOR monitor) {
  Show(monitor);
  if (phase_ == Phase::downloading || phase_ == Phase::checking) return;
  StartCheck();
}

void UpdateWindow::PresentAvailable(std::wstring version,
                                    std::int64_t size_bytes) {
  if (phase_ == Phase::downloading || phase_ == Phase::checking) return;
  available_version_ = std::move(version);
  available_size_ = size_bytes;
  error_.clear();
  phase_ = Phase::available;
  Show();
}

void UpdateWindow::PresentCompletedCheckForAcceptance(bool long_error) {
  check_generation_.fetch_add(1);
  error_ = long_error ? L"Update check failed: " + std::wstring(2048, L'x') : L"";
  phase_ = long_error ? Phase::failed : Phase::up_to_date;
  Show();
}

void UpdateWindow::Dismiss() {
  // A dismissed check must not repaint or reopen the window; a download
  // is a verified transaction and keeps running (macOS dismissPanel).
  check_generation_.fetch_add(1);
  if (phase_ != Phase::downloading) {
    phase_ = Phase::idle;
  }
  try {
    window_.AppWindow().Hide();
  } catch (...) {
  }
}

void UpdateWindow::AllowClose() {
  // Called by MainWindow::QuitApplication before Application.Exit so the
  // hide-on-close veto does not block the shutdown of the whole host.
  allow_close_.store(true);
  StopPoll();
}

void UpdateWindow::CloseForQuit() {
  if (window_ != nullptr) {
    window_.Close();
  }
}

void UpdateWindow::RefreshLanguage(std::string const& language) {
  language_ = language.empty() ? "system" : language;
  if (window_ != nullptr) Paint();
}

void UpdateWindow::Paint() {
  if (window_ == nullptr) return;
  auto const tr = [this](std::string_view key) {
    return translated(language_, key);
  };
  auto const show = [](mx::UIElement const& element, bool visible) {
    element.Visibility(visible ? mx::Visibility::Visible
                               : mx::Visibility::Collapsed);
  };
  auto const label = [&](mxc::Button const& button, std::string_view key) {
    button.Content().as<mxc::TextBlock>().Text(tr(key));
  };
  label(check_, "updateCheckNow");
  label(close_, "updateClose");
  label(download_, "updateDownload");
  label(install_, "updateQuitAndInstall");
  label(retry_, "updateRetry");

  show(title_, phase_ == Phase::available);
  show(ring_, phase_ == Phase::checking);
  ring_.IsActive(phase_ == Phase::checking);
  show(bar_, phase_ == Phase::downloading);
  show(check_, phase_ == Phase::idle);
  show(download_, phase_ == Phase::available);
  show(install_, phase_ == Phase::downloaded);
  show(retry_, phase_ == Phase::failed);
  show(close_, phase_ != Phase::idle);
  show(status_, phase_ != Phase::idle);

  switch (phase_) {
    case Phase::idle:
      status_.Text(L"");
      break;
    case Phase::checking:
      status_.Text(tr("updateChecking"));
      break;
    case Phase::up_to_date:
      status_.Text(tr("updateUpToDate"));
      break;
    case Phase::available:
      title_.Text(tr("updateAvailableTitle"));
      status_.Text(frame(tr("updateAvailableBody"), available_version_,
                         size_label(available_size_)));
      break;
    case Phase::downloading:
      bar_.Value(static_cast<double>(percent_));
      status_.Text(frame(tr("updateDownloadPercent"),
                         std::to_wstring(percent_)));
      break;
    case Phase::downloaded:
      status_.Text(tr("update.downloaded"));
      break;
    case Phase::failed:
      status_.Text(error_);
      break;
  }
}

void UpdateWindow::StartCheck() {
  if (api_ == nullptr) return;
  auto const generation = check_generation_.fetch_add(1) + 1;
  phase_ = Phase::checking;
  error_.clear();
  Paint();
  auto weak = weak_from_this();
  auto api = api_;
  auto dispatcher = window_.DispatcherQueue();
  std::string const lang = language_;
  std::thread([weak, api, dispatcher, generation, lang]() mutable {
    Phase phase = Phase::failed;
    std::wstring version;
    std::int64_t size = 0;
    std::wstring error;
    try {
      auto const check = api->update_check(true).get();
      if (check.status == "available") {
        phase = Phase::available;
        version = to_wide(check.available_version.value_or("?"));
        size = check.size_bytes.value_or(0);
      } else if (check.status == "up-to-date") {
        phase = Phase::up_to_date;
      } else if (check.status == "throttled") {
        error = translated(lang, "update.check-throttled");
      } else {
        error = frame(translated(lang, "update.check-failed"),
                      to_wide(check.error.value_or("check failed")));
      }
    } catch (std::exception const& e) {
      error = frame(translated(lang, "update.check-failed"),
                    to_wide(e.what()));
    } catch (...) {
      error = frame(translated(lang, "update.check-failed"),
                    translated(lang, "updateUnknownError"));
    }
    dispatcher.TryEnqueue([weak, generation, phase, version, size, error] {
      auto self = weak.lock();
      if (!self || self->check_generation_.load() != generation) return;
      self->phase_ = phase;
      self->available_version_ = version;
      self->available_size_ = size;
      self->error_ = error;
      self->Paint();
    });
  }).detach();
}

void UpdateWindow::StartDownload() {
  if (api_ == nullptr || phase_ != Phase::available) return;
  phase_ = Phase::downloading;
  percent_ = 0;
  error_.clear();
  Paint();
  poll_.Start();
  auto weak = weak_from_this();
  auto api = api_;
  // The backend download thread owns the transfer; failures surface
  // through update-state, never through this call's return.
  std::thread([weak, api]() mutable {
    try {
      api->update_download().get();
    } catch (...) {
    }
  }).detach();
}

void UpdateWindow::OnPollTick() {
  if (api_ == nullptr || polling_.exchange(true)) return;
  auto weak = weak_from_this();
  auto api = api_;
  auto dispatcher = window_.DispatcherQueue();
  std::string const lang = language_;
  std::thread([weak, api, dispatcher, lang]() mutable {
    std::string phase;
    int percent = 0;
    std::wstring message;
    bool read_ok = false;
    try {
      auto const state = api->update_state().get();
      phase = state.phase;
      percent = static_cast<int>(state.percent);
      message = to_wide(state.message.value_or(""));
      read_ok = true;
    } catch (...) {
    }
    dispatcher.TryEnqueue([weak, phase, percent, message, read_ok, lang] {
      auto self = weak.lock();
      if (!self) return;
      self->polling_.store(false, std::memory_order_release);
      if (self->phase_ != Phase::downloading) {
        self->StopPoll();
        return;
      }
      if (!read_ok) {
        self->StopPoll();
        self->phase_ = Phase::failed;
        self->error_ = translated(lang, "update.download-failed");
        self->Paint();
        return;
      }
      if (phase == "downloading") {
        self->percent_ = percent < 0 ? 0 : (percent > 100 ? 100 : percent);
        self->Paint();
        return;
      }
      self->StopPoll();
      if (phase == "downloaded") {
        self->percent_ = 100;
        self->phase_ = Phase::downloaded;
      } else if (phase == "error") {
        self->phase_ = Phase::failed;
        self->error_ = message.empty()
                           ? translated(lang, "update.download-failed")
                           : message;
      } else {
        // The transfer left downloading without a result (superseded or
        // never started): surface a retryable failure, never a dead panel.
        self->phase_ = Phase::failed;
        self->error_ = translated(lang, "update.download-failed");
      }
      self->Paint();
    });
  }).detach();
}

void UpdateWindow::StopPoll() {
  if (poll_ != nullptr) poll_.Stop();
}

void UpdateWindow::StartInstall() {
  if (api_ == nullptr || phase_ != Phase::downloaded) return;
  install_.IsEnabled(false);
  auto weak = weak_from_this();
  auto api = api_;
  auto dispatcher = window_.DispatcherQueue();
  std::string const lang = language_;
  std::thread([weak, api, dispatcher, lang]() mutable {
    std::wstring path;
    std::wstring version;
    std::wstring error;
    try {
      auto const status = api->run_action("update.install", "").get();
      if (status == "quit-and-install") {
        auto const state = api->update_state().get();
        if (state.downloaded_path && !state.downloaded_path->empty()) {
          path = to_wide(*state.downloaded_path);
        }
        if (state.available_version) version = to_wide(*state.available_version);
        if (path.empty() || version.empty()) {
          error = frame(translated(lang, "update.install-failed"),
                        translated(lang, "updateUnknownError"));
        }
      } else {
        // No verified installable update (development copy, portable
        // tarball): the backend hands back a human-readable explanation.
        error = to_wide(status);
      }
    } catch (std::exception const& e) {
      error = frame(translated(lang, "update.install-failed"),
                    to_wide(e.what()));
    } catch (...) {
      error = frame(translated(lang, "update.install-failed"),
                    translated(lang, "updateUnknownError"));
    }
    dispatcher.TryEnqueue([weak, path, version, error, lang] {
      auto self = weak.lock();
      if (!self) return;
      if (!error.empty()) {
        self->install_.IsEnabled(true);
        self->phase_ = Phase::failed;
        self->error_ = error;
        self->Paint();
        return;
      }
      // The handoff launches the verified MSI and quits the app; a
      // returned error means the running version is unaffected.
      std::wstring handoff_error;
      if (self->handoff_) handoff_error = self->handoff_(path, version);
      if (!handoff_error.empty()) {
        self->install_.IsEnabled(true);
        self->phase_ = Phase::failed;
        self->error_ = frame(translated(lang, "update.install-failed"),
                             handoff_error);
        self->Paint();
      }
    });
  }).detach();
}

}  // namespace winrt::RivetHost::implementation