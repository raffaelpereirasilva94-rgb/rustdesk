#ifndef RUNNER_MR_CLIENT_STARTUP_H_
#define RUNNER_MR_CLIENT_STARTUP_H_

#ifdef MRDESK_CLIENT_RELEASE
#include <windows.h>
#include <string>

#pragma comment(lib, "Advapi32.lib")

namespace mr_client_startup {

inline constexpr char kLaunchArg[] = "--mrdesk-client-autostart";
inline constexpr wchar_t kLaunchSuffix[] = L"\" --mrdesk-client-autostart";
inline constexpr wchar_t kRunKey[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
inline constexpr wchar_t kValueName[] = L"MRDesk-Cliente";

// Only the original portable distribution executable, not the unpacked runner.
inline bool IsPortablePath(const std::wstring& path) {
  if (path.size() < 4 || path[1] != L':' || path[2] != L'\\' ||
      path.find(L'"') != std::wstring::npos) {
    return false;
  }
  const auto separator = path.find_last_of(L'\\');
  return separator != std::wstring::npos &&
      _wcsicmp(path.substr(separator + 1).c_str(), L"MRDesk-Cliente.exe") == 0;
}

inline std::wstring PortablePath() {
  wchar_t path[MAX_PATH]{};
  const DWORD length = GetEnvironmentVariableW(
      L"MRDESK_CLIENT_PORTABLE_PATH", path, MAX_PATH);
  if (!length || length >= MAX_PATH || !IsPortablePath(path) ||
      GetDriveTypeW(std::wstring(path).substr(0, 3).c_str()) != DRIVE_FIXED) return {};
  const DWORD attributes = GetFileAttributesW(path);
  if (attributes == INVALID_FILE_ATTRIBUTES ||
      (attributes & FILE_ATTRIBUTE_DIRECTORY)) return {};
  wchar_t current[MAX_PATH]{};
  const DWORD current_length = GetModuleFileNameW(nullptr, current, MAX_PATH);
  if (!current_length || current_length >= MAX_PATH ||
      _wcsicmp(path, current) == 0) return {};
  if (std::wstring(path).size() + std::wstring(kLaunchSuffix).size() + 1 >= MAX_PATH) {
    return {};
  }
  return path;
}

inline std::wstring Command() {
  const auto path = PortablePath();
  return path.empty() ? std::wstring() : L"\"" + path + kLaunchSuffix;
}

inline bool IsOurEntry(const std::wstring& command) {
  const std::wstring suffix(kLaunchSuffix);
  return command.size() > suffix.size() + 1 && command.front() == L'"' &&
      command.compare(command.size() - suffix.size(), suffix.size(), suffix) == 0 &&
      IsPortablePath(command.substr(1, command.size() - suffix.size() - 1));
}

inline std::string GetStatus() {
  const auto expected = Command();
  wchar_t value[MAX_PATH]{};
  DWORD bytes = static_cast<DWORD>(sizeof(value));
  const LSTATUS status = RegGetValueW(HKEY_CURRENT_USER, kRunKey, kValueName,
      RRF_RT_REG_SZ | RRF_NOEXPAND, nullptr, value, &bytes);
  if (status == ERROR_FILE_NOT_FOUND) {
    return expected.empty() ? "unavailable" : "disabled";
  }
  if (status == ERROR_MORE_DATA || status == ERROR_UNSUPPORTED_TYPE) {
    return "conflict";
  }
  if (status != ERROR_SUCCESS) return "unavailable";
  const std::wstring existing(value);
  if (!IsOurEntry(existing)) return "conflict";
  return !expected.empty() && _wcsicmp(existing.c_str(), expected.c_str()) == 0
      ? "enabled" : "stale";
}

inline bool SetEnabled(bool enabled) {
  const auto state = GetStatus();
  if (enabled ? state != "disabled" : (state != "enabled" && state != "stale")) {
    return false;
  }
  HKEY key = nullptr;
  const LSTATUS opened = enabled
      ? RegCreateKeyExW(HKEY_CURRENT_USER, kRunKey, 0, nullptr,
                        REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, nullptr, &key, nullptr)
      : RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_SET_VALUE, &key);
  if (opened != ERROR_SUCCESS) return false;
  LSTATUS status = ERROR_INVALID_DATA;
  if (enabled) {
    const auto command = Command();
    if (!command.empty()) {
      status = RegSetValueExW(key, kValueName, 0, REG_SZ,
          reinterpret_cast<const BYTE*>(command.c_str()),
          static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t)));
    }
  } else {
    status = RegDeleteValueW(key, kValueName);
  }
  RegCloseKey(key);
  if (status != ERROR_SUCCESS) return false;
  const auto after = GetStatus();
  return enabled ? after == "enabled" :
      (after == "disabled" || after == "unavailable");
}

}  // namespace mr_client_startup
#endif
#endif
