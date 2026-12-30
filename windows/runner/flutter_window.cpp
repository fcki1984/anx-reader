#include "flutter_window.h"

#include <algorithm>
#include <optional>
#include <sddl.h>

#include "flutter/generated_plugin_registrant.h"
#include "utils.h"

namespace {

constexpr UINT kOpenFilesMessage = WM_APP + 0x241;
constexpr size_t kMaxForwardedFiles = 128;
constexpr size_t kMaxForwardedBytes = 1024 * 1024;

bool SameUserProcess(DWORD pid) {
  HANDLE sender = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  HANDLE sender_token = nullptr;
  HANDLE current_token = nullptr;
  if (!sender || !OpenProcessToken(sender, TOKEN_QUERY, &sender_token) ||
      !OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &current_token)) {
    if (current_token) CloseHandle(current_token);
    if (sender_token) CloseHandle(sender_token);
    if (sender) CloseHandle(sender);
    return false;
  }
  DWORD sender_bytes = 0;
  DWORD current_bytes = 0;
  GetTokenInformation(sender_token, TokenUser, nullptr, 0, &sender_bytes);
  GetTokenInformation(current_token, TokenUser, nullptr, 0, &current_bytes);
  std::vector<unsigned char> sender_data(sender_bytes);
  std::vector<unsigned char> current_data(current_bytes);
  const bool valid = sender_bytes && current_bytes &&
                     GetTokenInformation(sender_token, TokenUser,
                                         sender_data.data(), sender_bytes,
                                         &sender_bytes) &&
                     GetTokenInformation(current_token, TokenUser,
                                         current_data.data(), current_bytes,
                                         &current_bytes) &&
                     EqualSid(
                         reinterpret_cast<TOKEN_USER*>(sender_data.data())->User.Sid,
                         reinterpret_cast<TOKEN_USER*>(current_data.data())->User.Sid);
  CloseHandle(current_token);
  CloseHandle(sender_token);
  CloseHandle(sender);
  return valid;
}

bool TrustedSender(HWND sender) {
  DWORD pid = 0;
  if (!sender || !IsWindow(sender) || GetWindowThreadProcessId(sender, &pid) == 0 ||
      pid == 0 || !SameUserProcess(pid)) {
    return false;
  }
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!process) return false;
  wchar_t path[MAX_PATH]{};
  DWORD size = ARRAYSIZE(path);
  const bool queried = QueryFullProcessImageNameW(process, 0, path, &size);
  CloseHandle(process);
  if (!queried) return false;
  const std::wstring image(path, size);
  const size_t separator = image.find_last_of(L"\\/");
  const std::wstring name = separator == std::wstring::npos
                                ? image
                                : image.substr(separator + 1);
  const bool matches = _wcsicmp(name.c_str(), L"anx_reader.exe") == 0;
  return matches;
}

bool DecodeFileList(const COPYDATASTRUCT* data,
                    std::vector<std::wstring>* files) {
  if (!data || data->dwData != kOpenFilesMessage ||
      data->cbData < 2 * sizeof(wchar_t) ||
      data->cbData > kMaxForwardedBytes ||
      data->cbData % sizeof(wchar_t) != 0 || data->lpData == nullptr) {
    return false;
  }
  const auto* payload = static_cast<const wchar_t*>(data->lpData);
  const size_t count = data->cbData / sizeof(wchar_t);
  if (payload[count - 1] != L'\0' || payload[count - 2] != L'\0') {
    return false;
  }
  size_t offset = 0;
  std::vector<std::wstring> decoded;
  while (offset + 1 < count && payload[offset] != L'\0') {
    size_t end = offset;
    while (end < count && payload[end] != L'\0') ++end;
    if (end == count || end == offset || end - offset > 32768 ||
        decoded.size() >= kMaxForwardedFiles) {
      return false;
    }
    decoded.emplace_back(payload + offset, end - offset);
    offset = end + 1;
  }
  if (offset >= count || payload[offset] != L'\0') return false;
  *files = std::move(decoded);
  return true;
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::QueueFiles(const std::vector<std::wstring>& files) {
  if (files.empty()) return true;
  if (files.size() + pending_files_.size() > kMaxForwardedFiles) return false;
  pending_files_.insert(pending_files_.end(), files.begin(), files.end());
  // Dart registers the handler before its initial drain. Later launches
  // notify it here, without periodic platform calls while reading.
  if (file_events_channel_ && file_listener_ready_) {
    file_events_channel_->InvokeMethod("filesAvailable", nullptr);
  }
  return true;
}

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
  file_events_channel_ = std::make_unique<
      flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(),
      "com.anxcye.anx_reader/windows_file_events",
      &flutter::StandardMethodCodec::GetInstance());
  file_events_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() != "takePending") {
          result->NotImplemented();
          return;
        }
        file_listener_ready_ = true;
        auto files = std::move(pending_files_);
        pending_files_.clear();
        flutter::EncodableList encoded;
        encoded.reserve(files.size());
        for (const auto& file : files) {
          encoded.emplace_back(Utf8FromUtf16(file.c_str()));
        }
        result->Success(flutter::EncodableValue(std::move(encoded)));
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
  file_listener_ready_ = false;
  file_events_channel_.reset();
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
    case WM_COPYDATA: {
      if (!TrustedSender(reinterpret_cast<HWND>(wparam))) return FALSE;
      std::vector<std::wstring> files;
      if (!DecodeFileList(reinterpret_cast<const COPYDATASTRUCT*>(lparam),
                          &files)) {
        return FALSE;
      }
      return QueueFiles(files) ? TRUE : FALSE;
    }

    case WM_FONTCHANGE:
      if (flutter_controller_) {
        flutter_controller_->engine()->ReloadSystemFonts();
      }
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
