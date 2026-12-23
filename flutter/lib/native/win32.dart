import 'dart:ffi' hide Size;

import 'package:ffi/ffi.dart';

import 'package:win32/win32.dart' as win32;

/// Get windows target build number.
///
/// [Note]
/// Please use this function wrapped with `Platform.isWindows`.
int getWindowsTargetBuildNumber_() {
  final rtlGetVersion = DynamicLibrary.open('ntdll.dll').lookupFunction<
      Void Function(Pointer<win32.OSVERSIONINFOEX>),
      void Function(Pointer<win32.OSVERSIONINFOEX>)>('RtlGetVersion');
  final osVersionInfo = _getOSVERSIONINFOEXPointer();
  rtlGetVersion(osVersionInfo);
  int buildNumber = osVersionInfo.ref.dwBuildNumber;
  calloc.free(osVersionInfo);
  return buildNumber;
}

/// Get Windows OS version pointer
///
/// [Note]
/// Please use this function wrapped with `Platform.isWindows`.
Pointer<win32.OSVERSIONINFOEX> _getOSVERSIONINFOEXPointer() {
  final pointer = calloc<win32.OSVERSIONINFOEX>();
  pointer.ref
    ..dwOSVersionInfoSize = sizeOf<win32.OSVERSIONINFOEX>()
    ..dwBuildNumber = 0
    ..dwMajorVersion = 0
    ..dwMinorVersion = 0
    ..dwPlatformId = 0
    ..szCSDVersion = ''
    ..wServicePackMajor = 0
    ..wServicePackMinor = 0
    ..wSuiteMask = 0
    ..wProductType = 0
    ..wReserved = 0;
  return pointer;
}

/// Queries the current process token without requesting additional privileges.
/// Returns null when the token cannot be queried.
bool? currentWindowsProcessElevated_() {
  try {
    return using<bool?>((arena) {
      final token = arena<IntPtr>();
      if (win32.OpenProcessToken(win32.GetCurrentProcess(),
              win32.TOKEN_ACCESS_MASK.TOKEN_QUERY, token) == 0) {
        return null;
      }
      try {
        // TOKEN_ELEVATION consists of a single DWORD (TokenIsElevated).
        final elevation = arena<Uint32>();
        final size = arena<Uint32>();
        if (win32.GetTokenInformation(
                token.value,
                win32.TOKEN_INFORMATION_CLASS.TokenElevation,
                elevation,
                sizeOf<Uint32>(),
                size) == 0 ||
            size.value != sizeOf<Uint32>()) {
          return null;
        }
        return elevation.value != 0;
      } finally {
        win32.CloseHandle(token.value);
      }
    });
  } catch (_) {
    return null;
  }
}
