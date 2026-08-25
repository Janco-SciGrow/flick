import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

class FlutterEnv {
  const FlutterEnv({
    required this.frameworkVersion,
    required this.engineRevision,
    required this.dartSdkVersion,
  });

  final String frameworkVersion;

  /// The value that actually decides patch compatibility. A snapshot produced by
  /// a different engine will be rejected by the Dart VM at load time, so every
  /// release records this and every patch is checked against it.
  final String engineRevision;

  final String dartSdkVersion;

  static Future<FlutterEnv> detect() async {
    final result = await Process.run(
      Platform.isWindows ? 'flutter.bat' : 'flutter',
      ['--version', '--machine'],
      runInShell: true,
    );
    if (result.exitCode != 0) {
      throw FlickCliException(
        'could not run `flutter --version`. Is Flutter on your PATH?\n'
        '${result.stderr}',
      );
    }
    // `flutter --version --machine` can emit warnings before the JSON body.
    final text = result.stdout as String;
    final start = text.indexOf('{');
    if (start < 0) throw FlickCliException('unexpected flutter --version output');
    final json = jsonDecode(text.substring(start)) as Map<String, dynamic>;
    return FlutterEnv(
      frameworkVersion: json['frameworkVersion'] as String? ?? 'unknown',
      engineRevision: json['engineRevision'] as String? ?? '',
      dartSdkVersion: json['dartSdkVersion'] as String? ?? '',
    );
  }
}

/// Reads `version:` from the project's pubspec, which is what Flutter turns into
/// `versionName+versionCode` unless the build overrides it.
String releaseVersionFromPubspec(String projectDir) {
  final file = File(p.join(projectDir, 'pubspec.yaml'));
  if (!file.existsSync()) {
    throw FlickCliException(
      'no pubspec.yaml in $projectDir. Run this from your Flutter project, or '
      'pass --release-version explicitly.',
    );
  }
  final doc = loadYaml(file.readAsStringSync());
  final version = doc is YamlMap ? doc['version'] : null;
  if (version is! String || !version.contains('+')) {
    throw FlickCliException(
      'pubspec version "$version" is not of the form 1.2.3+4. Pass '
      '--release-version to be explicit.',
    );
  }
  return version;
}

/// Default location Flutter writes a release APK to.
String? defaultReleaseApk(String projectDir) {
  const candidates = [
    'build/app/outputs/flutter-apk/app-release.apk',
    'build/app/outputs/apk/release/app-release.apk',
    'build/app/outputs/bundle/release/app-release.aab',
  ];
  for (final c in candidates) {
    final f = File(p.join(projectDir, c));
    if (f.existsSync()) return f.path;
  }
  return null;
}

/// Runs `flutter build` with the version pinned, streaming output through.
Future<void> runFlutterBuild({
  required String projectDir,
  required String target, // 'apk' or 'appbundle'
  required String releaseVersion,
  List<String> extraArgs = const [],
}) async {
  final parts = releaseVersion.split('+');
  final args = [
    'build',
    target,
    '--release',
    '--build-name=${parts[0]}',
    '--build-number=${parts[1]}',
    ...extraArgs,
  ];
  stdout.writeln('\$ flutter ${args.join(' ')}');
  final proc = await Process.start(
    Platform.isWindows ? 'flutter.bat' : 'flutter',
    args,
    workingDirectory: projectDir,
    runInShell: true,
    mode: ProcessStartMode.inheritStdio,
  );
  final code = await proc.exitCode;
  if (code != 0) throw FlickCliException('flutter build failed with exit code $code');
}

class FlickCliException implements Exception {
  FlickCliException(this.message);

  final String message;

  @override
  String toString() => message;
}
