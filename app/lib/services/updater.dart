// Installing an update the engine has downloaded and verified.
//
// On Linux and Windows the engine swaps the new build into place and the
// app starts again. On Android the verified APK is handed to the system's
// installer (android/.../Updater.kt), which replaces the app; the first
// time, Android asks the user to allow kMessage to install apps.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../core_bridge/engine.dart';

/// Launch argument of a copy started by an update: the copy that started it
/// is still exiting, so it waits a moment for the data folder.
const afterUpdateArg = '--after-update';

class Updater {
  Updater(this.engine, {MethodChannel? channel, this.relaunch = _relaunch, this.quit})
      : _channel = channel ?? const MethodChannel('kmessage/update');

  final Engine engine;
  final MethodChannel _channel;

  /// Starts the app again (replaced in tests).
  final Future<void> Function() relaunch;

  /// Stops this copy cleanly once the new one is in place (the desktop
  /// shell's quit: the engine is shut down first).
  final Future<void> Function()? quit;

  /// Installs the update described by [info]. Returns a message for the
  /// user if it couldn't be done; null if it is under way.
  Future<String?> install(UpdateInfo info, {bool? android}) async {
    if (!info.downloaded) return 'There is no update ready to install.';
    try {
      if (android ?? Platform.isAndroid) {
        final why = await _channel.invokeMethod<String>('install', {'path': info.filePath});
        return (why == null || why.isEmpty) ? null : why;
      }
      await engine.applyUpdate();
      await relaunch();
      await quit?.call();
      return null;
    } on EngineException catch (e) {
      return e.message;
    } on PlatformException catch (e) {
      return e.message ?? 'The update couldn’t be installed.';
    } catch (e) {
      debugPrint('update failed: $e');
      return 'The update couldn’t be installed.';
    }
  }

  /// Starts the installed program as a process of its own, so it outlives
  /// this one.
  static Future<void> _relaunch() async {
    // The new copy waits for this one to let go of the data folder.
    await Process.start(Platform.resolvedExecutable, const [afterUpdateArg], mode: ProcessStartMode.detached);
  }
}
