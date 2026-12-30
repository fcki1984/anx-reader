#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <sddl.h>

#include <algorithm>
#include <string>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr UINT kOpenFilesMessage = WM_APP + 0x241;
constexpr wchar_t kWindowClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";

std::wstring CurrentUserSid() {
  HANDLE token = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return {};
  DWORD bytes = 0;
  GetTokenInformation(token, TokenUser, nullptr, 0, &bytes);
  std::vector<unsigned char> buffer(bytes);
  const bool ok = bytes != 0 &&
                  GetTokenInformation(token, TokenUser, buffer.data(), bytes,
                                      &bytes);
  CloseHandle(token);
  if (!ok) return {};
  LPWSTR sid = nullptr;
  if (!ConvertSidToStringSidW(
          reinterpret_cast<TOKEN_USER*>(buffer.data())->User.Sid, &sid)) {
    return {};
  }
  std::wstring result(sid);
  LocalFree(sid);
  std::replace(result.begin(), result.end(), L'-', L'_');
  return result;
}

struct WindowSearch {
  HWND window = nullptr;
};

BOOL CALLBACK FindReaderWindow(HWND window, LPARAM parameter) {
  auto* search = reinterpret_cast<WindowSearch*>(parameter);
  wchar_t class_name[128]{};
  if (!GetClassNameW(window, class_name, ARRAYSIZE(class_name)) ||
      wcscmp(class_name, kWindowClass) != 0) {
    return TRUE;
  }
  DWORD pid = 0;
  GetWindowThreadProcessId(window, &pid);
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!process) return TRUE;
  wchar_t path[MAX_PATH]{};
  DWORD size = ARRAYSIZE(path);
  const bool queried = QueryFullProcessImageNameW(process, 0, path, &size);
  CloseHandle(process);
  if (!queried) return TRUE;
  const std::wstring image(path, size);
  const size_t separator = image.find_last_of(L"\\/");
  const std::wstring name = separator == std::wstring::npos
                                ? image
                                : image.substr(separator + 1);
  const bool matches = _wcsicmp(name.c_str(), L"anx_reader.exe") == 0;
  if (matches) {
    search->window = window;
    return FALSE;
  }
  return TRUE;
}

HWND FindReaderWindow() {
  WindowSearch search;
  EnumWindows(FindReaderWindow, reinterpret_cast<LPARAM>(&search));
  return search.window;
}

void Activate(HWND window) {
  if (IsIconic(window)) ShowWindow(window, SW_RESTORE);
  else ShowWindow(window, SW_SHOW);
  BringWindowToTop(window);
  SetForegroundWindow(window);
}

bool ForwardToExistingInstance(const std::vector<std::string>& arguments) {
  HWND window = nullptr;
  for (int attempt = 0; attempt < 200 && !window; ++attempt) {
    window = FindReaderWindow();
    if (!window) Sleep(50);
  }
  if (!window) return false;
  Activate(window);

  std::vector<wchar_t> payload;
  for (const auto& argument : arguments) {
    if (argument.empty()) continue;
    const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                          argument.data(),
                                          static_cast<int>(argument.size()),
                                          nullptr, 0);
    if (count <= 0 || count > 32768 || payload.size() + count + 2 > 262144) {
      return false;
    }
    const size_t start = payload.size();
    payload.resize(start + count + 1);
    MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, argument.data(),
                        static_cast<int>(argument.size()), payload.data() + start,
                        count);
    payload[start + count] = L'\0';
  }
  payload.push_back(L'\0');
  if (payload.size() < 2) payload.push_back(L'\0');
  COPYDATASTRUCT data{};
  data.dwData = kOpenFilesMessage;
  data.cbData = static_cast<DWORD>(payload.size() * sizeof(wchar_t));
  data.lpData = payload.data();
  HWND sender = CreateWindowExW(0, L"STATIC", L"", 0, 0, 0, 0, 0,
                               HWND_MESSAGE, nullptr, GetModuleHandle(nullptr),
                               nullptr);
  if (!sender) return false;
  DWORD_PTR response = FALSE;
  const LRESULT sent = SendMessageTimeoutW(
      window, WM_COPYDATA, reinterpret_cast<WPARAM>(sender),
      reinterpret_cast<LPARAM>(&data), SMTO_ABORTIFHUNG | SMTO_BLOCK, 5000,
      &response);
  DestroyWindow(sender);
  return sent != 0 && response == TRUE;
}

int RunReader() {
  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"anx_reader", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg{};
  BOOL status;
  while ((status = ::GetMessage(&msg, nullptr, 0, 0)) > 0) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  // window_manager may post WM_QUIT without destroying the HWND. Release
  // Flutter plugins while the window and its COM apartment are still alive.
  window.Destroy();
  return status < 0 ? EXIT_FAILURE : EXIT_SUCCESS;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  if (FAILED(::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) {
    return EXIT_FAILURE;
  }
  // The workspace code always chooses a per-library WebView2 directory.
  // Ignore a parent process override that would merge those profiles.
  SetEnvironmentVariableW(L"WEBVIEW2_USER_DATA_FOLDER", nullptr);
  const auto arguments = GetCommandLineArguments();
  const std::wstring sid = CurrentUserSid();
  if (sid.empty()) {
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  const std::wstring mutex_name = L"Global\\AnxReaderSingleInstance_" + sid;
  HANDLE instance_mutex = CreateMutexW(nullptr, TRUE, mutex_name.c_str());
  if (!instance_mutex) {
    ::CoUninitialize();
    return EXIT_FAILURE;
  }
  if (GetLastError() == ERROR_ALREADY_EXISTS) {
    const bool forwarded = ForwardToExistingInstance(arguments);
    CloseHandle(instance_mutex);
    ::CoUninitialize();
    return forwarded ? EXIT_SUCCESS : EXIT_FAILURE;
  }
  const int result = RunReader();
  CloseHandle(instance_mutex);
  ::CoUninitialize();
  return result;
}
