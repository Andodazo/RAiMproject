#include "flutter_window.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

namespace {
// The shell decides whether to add a taskbar button when a window is shown.
void SetTaskbarVisibility(HWND window, bool visible) {
  const auto style = GetWindowLongPtr(window, GWL_EXSTYLE);
  const auto next = visible ? (style & ~WS_EX_TOOLWINDOW)
                            : ((style & ~WS_EX_APPWINDOW) | WS_EX_TOOLWINDOW);
  if (style == next) return;

  const bool shown = IsWindowVisible(window);
  if (shown) ShowWindow(window, SW_HIDE);
  SetWindowLongPtr(window, GWL_EXSTYLE, next);
  SetWindowPos(window, nullptr, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                   SWP_FRAMECHANGED);
  if (shown) ShowWindow(window, SW_SHOWNOACTIVATE);
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  // Keep the splash off the taskbar while Dart checks the saved session.
  SetTaskbarVisibility(GetHandle(), false);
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

  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "raim_window",
          &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        HWND window = GetHandle();
        if (window == nullptr) {
          result->Error("window_unavailable", "Windows window handle is null.");
          return;
        }

        if (call.method_name() == "setTaskbarVisible") {
          const auto* visible = call.arguments()
                                    ? std::get_if<bool>(call.arguments())
                                    : nullptr;
          if (!visible) {
            result->Error("invalid_argument", "Expected a boolean.");
            return;
          }
          SetTaskbarVisibility(window, *visible);
          result->Success();
          return;
        }
        if (call.method_name() != "activate") {
          result->NotImplemented();
          return;
        }

        // Restore the app if it is minimized, then ask Windows to make it the
        // foreground window. This is intentionally small and only used after
        // the user completed browser-based authentication.
        ::ShowWindow(window, SW_RESTORE);
        ::BringWindowToTop(window);
        ::SetForegroundWindow(window);
        ::SetFocus(window);

        result->Success();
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
  if (window_channel_) {
    window_channel_->SetMethodCallHandler(nullptr);
    window_channel_ = nullptr;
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
