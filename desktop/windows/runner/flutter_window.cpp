#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <sapi.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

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
  flutter::MethodChannel<> window_channel(
      flutter_controller_->engine()->messenger(), "satellite_station/window",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel.SetMethodCallHandler(
      [this](const flutter::MethodCall<>& call,
             std::unique_ptr<flutter::MethodResult<>> result) {
        if (call.method_name() != "setTitle") {
          result->NotImplemented();
          return;
        }
        const auto* title = std::get_if<std::string>(call.arguments());
        if (!title) {
          result->Error("invalid_title", "Expected a window title string.");
          return;
        }
        const int length = MultiByteToWideChar(CP_UTF8, 0, title->c_str(), -1,
                                                nullptr, 0);
        std::wstring wide_title(length, L'\0');
        if (length > 0 &&
            MultiByteToWideChar(CP_UTF8, 0, title->c_str(), -1,
                                wide_title.data(), length)) {
          SetWindowTextW(GetHandle(), wide_title.c_str());
        }
        result->Success();
      });
  flutter::MethodChannel<> announcements_channel(
      flutter_controller_->engine()->messenger(),
      "satellite_station/announcements",
      &flutter::StandardMethodCodec::GetInstance());
  announcements_channel.SetMethodCallHandler(
      [this](const flutter::MethodCall<>& call,
             std::unique_ptr<flutter::MethodResult<>> result) {
        if (call.method_name() != "speak") {
          result->NotImplemented();
          return;
        }
        const auto* message = std::get_if<std::string>(call.arguments());
        if (!message) {
          result->Error("invalid_message", "Expected text to announce.");
          return;
        }
        const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                                message->c_str(), -1,
                                                nullptr, 0);
        std::wstring speech(length, L'\0');
        if (!length ||
            !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                 message->c_str(), -1, speech.data(), length)) {
          result->Error("invalid_message", "Could not decode the announcement.");
          return;
        }
        if ((!voice_ && FAILED(CoCreateInstance(__uuidof(SpVoice), nullptr,
                                                CLSCTX_INPROC_SERVER,
                                                IID_PPV_ARGS(&voice_)))) ||
            FAILED(voice_->Speak(speech.c_str(), SPF_ASYNC | SPF_IS_NOT_XML,
                                 nullptr))) {
          result->Error("speech_unavailable", "Windows speech is unavailable.");
          return;
        }
        result->Success();
      });
  flutter::MethodChannel<> dde_channel(
      flutter_controller_->engine()->messenger(), "satellite_station/dde",
      &flutter::StandardMethodCodec::GetInstance());
  dde_channel.SetMethodCallHandler(
      [this](const flutter::MethodCall<>& call,
             std::unique_ptr<flutter::MethodResult<>> result) {
        if (call.method_name() == "stop") {
          dde_.Stop();
          result->Success();
        } else if (call.method_name() == "publish") {
          const auto* text = std::get_if<std::string>(call.arguments());
          if (!text || text->size() > 512 || !dde_.Publish(*text)) {
            result->Error("dde_unavailable", "The Windows DDE server is unavailable.");
            return;
          }
          result->Success();
        } else {
          result->NotImplemented();
        }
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
  dde_.Stop();
  if (voice_) {
    voice_->Release();
    voice_ = nullptr;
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
