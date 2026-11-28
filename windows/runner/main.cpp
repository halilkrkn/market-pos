#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <cstdlib>
#include <vector>

#include "flutter_window.h"
#include "utils.h"

namespace {

class ScopedHandle {
 public:
  explicit ScopedHandle(HANDLE handle = nullptr) : handle_(handle) {}
  ~ScopedHandle() { Reset(); }

  ScopedHandle(const ScopedHandle&) = delete;
  ScopedHandle& operator=(const ScopedHandle&) = delete;

  void Reset(HANDLE next = nullptr) {
    if (handle_ != nullptr && handle_ != INVALID_HANDLE_VALUE) {
      ::CloseHandle(handle_);
    }
    handle_ = next;
  }

  HANDLE Get() const { return handle_; }

 private:
  HANDLE handle_ = nullptr;
};

bool IsMultiInstanceAllowed() {
  wchar_t buffer[16]{};
  const DWORD len = ::GetEnvironmentVariableW(
      L"MMS_ALLOW_MULTI_INSTANCE", buffer,
      static_cast<DWORD>(sizeof(buffer) / sizeof(buffer[0])));
  return len == 1 && buffer[0] == L'1';
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  ScopedHandle instance_mutex;
  if (!IsMultiInstanceAllowed()) {
    instance_mutex.Reset(::CreateMutexW(
        nullptr, TRUE, L"Local\\MarketMMS_POS_SingleInstance_v1"));
    if (instance_mutex.Get() != nullptr &&
        ::GetLastError() == ERROR_ALREADY_EXISTS) {
      const UINT show_msg =
          ::RegisterWindowMessageW(L"MarketMMS_ShowExistingWindow");
      ::AllowSetForegroundWindow(ASFW_ANY);
      if (show_msg != 0) {
        HWND existing =
            ::FindWindowW(nullptr, L"Market Management System (MMS) - POS");
        if (existing != nullptr) {
          ::PostMessageW(existing, show_msg, 0, 0);
        } else {
          ::PostMessageW(HWND_BROADCAST, show_msg, 0, 0);
        }
      }
      instance_mutex.Reset();
      return EXIT_SUCCESS;
    }
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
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
  if (!window.Create(L"Market Management System (MMS) - POS", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
