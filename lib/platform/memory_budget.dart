import 'dart:async';

import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';

import 'app_platform.dart';

/// What the app's own caches may hold, for its memory to stay within
/// 500MB whatever it shows.
///
/// Skia keeps the GPU's textures it is done with (scratch layers, glyph
/// atlases) up to a limit the engine sets from the window's size: 48 bytes
/// a pixel, some 150MB for a small window, 300MB for a big one, all of it
/// held as the app's for as long as it runs. Kept to [skiaCacheBytes], what
/// a frame uses is still there for the next: frames took no longer with
/// 32MB than with 1GB (tool/perf).
///
/// Headless (`BAOCODE_HEADLESS`, see [AppPlatform.isHeadless]) there is no
/// window to keep textures for, so both caches shrink to a few megabytes
/// and the image cache holds at most 50 pictures.
abstract final class MemoryBudget {
  static int _skiaCacheBytes = 32 << 20;

  static int get skiaCacheBytes =>
      AppPlatform.isHeadless ? 4 << 20 : _skiaCacheBytes;

  static set skiaCacheBytes(int value) => _skiaCacheBytes = value;

  /// Decoded images (pictures pasted in the chat, the browser's).
  static int _imageCacheBytes = 48 << 20;

  static int get imageCacheBytes =>
      AppPlatform.isHeadless ? 8 << 20 : _imageCacheBytes;

  static set imageCacheBytes(int value) => _imageCacheBytes = value;

  static void apply() {
    PaintingBinding.instance.imageCache.maximumSizeBytes = imageCacheBytes;
    // Headless holds few enough pictures to count them, not just weigh
    // them; elsewhere the default count stands.
    if (AppPlatform.isHeadless) {
      PaintingBinding.instance.imageCache.maximumSize = 50;
    }
    // Skia's (Impeller has no such cache, and ignores it).
    unawaited(
      SystemChannels.skia
          .invokeMethod<void>('Skia.setResourceCacheMaxBytes', skiaCacheBytes)
          .catchError((Object _) {}),
    );
  }
}
