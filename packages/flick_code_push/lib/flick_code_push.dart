import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Outcome of an update check.
enum FlickUpdateStatus {
  /// Code push is not configured, or was initialised too late to work.
  disabled,

  /// No newer patch is being served to this device.
  upToDate,

  /// A patch was downloaded, verified and staged. It takes effect on the next
  /// cold start; the running process cannot swap its snapshot safely.
  installed,

  /// Something went wrong. The app keeps running whatever it booted with.
  failed,
}

@immutable
class FlickUpdateResult {
  const FlickUpdateResult({required this.status, this.patchNumber, this.reason});

  final FlickUpdateStatus status;
  final int? patchNumber;
  final String? reason;

  bool get requiresRestart => status == FlickUpdateStatus.installed;

  @override
  String toString() => switch (status) {
        FlickUpdateStatus.disabled => 'FlickUpdateResult(disabled)',
        FlickUpdateStatus.upToDate => 'FlickUpdateResult(upToDate)',
        FlickUpdateStatus.installed =>
          'FlickUpdateResult(installed patch $patchNumber, restart to apply)',
        FlickUpdateStatus.failed => 'FlickUpdateResult(failed: $reason)',
      };
}

/// Dart-side control surface for self-hosted code push.
///
/// Configuration lives in the Android manifest, not here: the updater has to
/// choose a snapshot before the Dart VM exists, so by the time this class can
/// run, that decision has already been made.
class FlickCodePush {
  FlickCodePush._();

  static const MethodChannel _channel = MethodChannel('dev.flick/code_push');

  /// True when the plugin is active. False on iOS, on desktop, in debug builds,
  /// and when the manifest meta-data is missing.
  static Future<bool> get isEnabled async =>
      await _invoke<bool>('isEnabled') ?? false;

  /// The patch this process is running, or 0 for the unmodified store build.
  static Future<int> get currentPatchNumber async =>
      await _invoke<int>('currentPatchNumber') ?? 0;

  /// Asks the server for a newer patch, then downloads, verifies and stages it.
  ///
  /// Safe to call whenever you like; it is a no-op when nothing is being served.
  static Future<FlickUpdateResult> checkForUpdate() async {
    final raw = await _invoke<Map<Object?, Object?>>('checkForUpdate');
    if (raw == null) {
      return const FlickUpdateResult(status: FlickUpdateStatus.disabled);
    }
    final status = switch (raw['status'] as String?) {
      'upToDate' => FlickUpdateStatus.upToDate,
      'installed' => FlickUpdateStatus.installed,
      'failed' => FlickUpdateStatus.failed,
      _ => FlickUpdateStatus.disabled,
    };
    return FlickUpdateResult(
      status: status,
      patchNumber: raw['patchNumber'] as int?,
      reason: raw['reason'] as String?,
    );
  }

  /// Confirms that the running patch is healthy.
  ///
  /// A newly installed patch is on probation: if the app is launched twice
  /// without this call landing, the updater assumes the patch is what is
  /// breaking startup and rolls back to the previous good snapshot. Call it once
  /// the app has genuinely reached a usable state — see [confirmAfterFirstFrame]
  /// for the easy version.
  static Future<void> markBootSuccessful() => _invoke<void>('markBootSuccessful');

  /// Reports a successful boot once the first frame has rendered.
  ///
  /// Call right after `runApp`. Rendering a frame is a much better health signal
  /// than reaching `main()`, because a patch that breaks widget build or a
  /// startup service will still reach `main()` and would otherwise be marked
  /// good just before it crashes.
  static void confirmAfterFirstFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      markBootSuccessful();
    });
  }

  static Future<T?> _invoke<T>(String method) async {
    if (defaultTargetPlatform != TargetPlatform.android) return null;
    try {
      return await _channel.invokeMethod<T>(method);
    } on MissingPluginException {
      // Debug/profile builds and hot restart have no native side attached.
      return null;
    } on PlatformException catch (e) {
      debugPrint('flick: $method failed: ${e.message}');
      return null;
    }
  }
}
