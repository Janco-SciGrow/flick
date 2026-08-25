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
  /// **You normally do not need this.** The plugin already confirms
  /// automatically when the engine reports that Flutter has painted its first
  /// frame, which needs no app code at all.
  ///
  /// Call it yourself only when reaching the first frame is too weak a signal
  /// for your app — for example, confirm after a successful sign-in or after
  /// your data layer has loaded, so a patch that renders fine but breaks
  /// networking still gets rolled back. Doing so is additive: the automatic
  /// first-frame confirmation still applies.
  static Future<void> markBootSuccessful() => _invoke<void>('markBootSuccessful');

  /// Reports a successful boot once the first frame has rendered.
  ///
  /// **Redundant as of the automatic first-frame hook** — the plugin already
  /// does this natively, from the engine's own render callback, which is a
  /// stronger signal than a Dart post-frame callback because it fires only when
  /// pixels actually reached the surface.
  ///
  /// Kept because it is harmless (confirmation is idempotent) and because apps
  /// wired up before that hook existed still call it.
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
