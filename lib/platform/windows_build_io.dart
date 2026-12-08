import 'dart:io';

/// Whether this process is actually running on Windows. A test can target
/// Windows from another host, which reports no build.
bool get hostReportsWindows => Platform.isWindows;

/// Whether this process is a `flutter test` run, which sets FLUTTER_TEST.
bool get hostIsTest => Platform.environment.containsKey('FLUTTER_TEST');

/// Whether this process runs headless (`BAOCODE_HEADLESS=1` or `true`): no
/// window animations, no semantics, tighter memory caches (see AppPlatform).
bool get hostIsHeadless {
  final value = Platform.environment['BAOCODE_HEADLESS']?.trim().toLowerCase();
  return value == '1' || value == 'true';
}

/// The OS build, from `Platform.operatingSystemVersion` (`Build 26100`).
/// Zero when it is not Windows, or the string has no build.
int get hostWindowsBuild {
  if (!Platform.isWindows) return 0;
  final match = RegExp(r'Build (\d+)')
      .firstMatch(Platform.operatingSystemVersion);
  return int.tryParse(match?.group(1) ?? '') ?? 0;
}
