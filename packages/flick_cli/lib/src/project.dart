import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'flutter_env.dart';

/// `flick.yaml` — the per-project config, so day-to-day commands need no flags.
class FlickProjectConfig {
  FlickProjectConfig({
    required this.appId,
    required this.serverUrl,
    required this.adminUrl,
    this.channel = 'stable',
    this.keyFile = 'flick-keys.json',
  });

  String appId;

  /// The URL the **app** talks to. Baked into the Android manifest, so it has to
  /// be reachable from the phone — never `localhost`.
  String serverUrl;

  /// The URL the **CLI** talks to. Usually localhost while you develop.
  String adminUrl;

  String channel;
  String keyFile;

  String render() => '''
# Flick code push configuration.
# Committed to source control; contains no secrets.

app_id: $appId

# Where the app checks for patches. Must be reachable from the device:
#   emulator        http://10.0.2.2:<port>
#   physical device http://<your-lan-ip>:<port>
#   production      https://updates.yourdomain.com
server_url: $serverUrl

# Where the CLI talks to the server. Usually localhost during development.
admin_url: $adminUrl

channel: $channel

# Private signing key. Keep it out of source control and back it up.
key_file: $keyFile
''';

  static FlickProjectConfig? load(String projectDir) {
    final file = File(p.join(projectDir, 'flick.yaml'));
    if (!file.existsSync()) return null;
    final doc = loadYaml(file.readAsStringSync());
    if (doc is! YamlMap) {
      throw FlickCliException('flick.yaml is not a YAML map');
    }
    final appId = doc['app_id'] as String?;
    final serverUrl = doc['server_url'] as String?;
    if (appId == null || serverUrl == null) {
      throw FlickCliException('flick.yaml needs both app_id and server_url');
    }
    return FlickProjectConfig(
      appId: appId,
      serverUrl: serverUrl,
      adminUrl: doc['admin_url'] as String? ?? serverUrl,
      channel: doc['channel'] as String? ?? 'stable',
      keyFile: doc['key_file'] as String? ?? 'flick-keys.json',
    );
  }

  void save(String projectDir) =>
      File(p.join(projectDir, 'flick.yaml')).writeAsStringSync(render());
}

/// One thing `flick release` changed on the way to a working setup.
class SetupStep {
  const SetupStep(this.summary, {this.warning});

  final String summary;
  final String? warning;
}

/// Reads and edits the host Flutter project so a first run needs no manual wiring.
class FlickProject {
  FlickProject(this.dir);

  final String dir;

  File get pubspec => File(p.join(dir, 'pubspec.yaml'));

  File get androidManifest =>
      File(p.join(dir, 'android', 'app', 'src', 'main', 'AndroidManifest.xml'));

  File get mainDart => File(p.join(dir, 'lib', 'main.dart'));

  void ensureIsFlutterProject() {
    if (!pubspec.existsSync()) {
      throw FlickCliException(
        'no pubspec.yaml in $dir — run this from your Flutter project directory.',
      );
    }
    if (!androidManifest.existsSync()) {
      throw FlickCliException(
        'no android/app/src/main/AndroidManifest.xml — this project has no Android '
        'platform. Run `flutter create --platforms=android .` first.',
      );
    }
  }

  /// Best guess at the app id, preferring the real Android applicationId so the
  /// value matches what is actually installed on devices.
  String detectAppId() {
    for (final name in ['build.gradle.kts', 'build.gradle']) {
      final f = File(p.join(dir, 'android', 'app', name));
      if (!f.existsSync()) continue;
      final text = f.readAsStringSync();
      final match = RegExp(r'''applicationId\s*=?\s*["']([^"']+)["']''').firstMatch(text);
      if (match != null) return match.group(1)!;
      final ns = RegExp(r'''namespace\s*=?\s*["']([^"']+)["']''').firstMatch(text);
      if (ns != null) return ns.group(1)!;
    }
    final doc = loadYaml(pubspec.readAsStringSync());
    final name = doc is YamlMap ? doc['name'] as String? : null;
    if (name != null) return 'com.example.$name';
    throw FlickCliException('could not determine an app id; set app_id in flick.yaml');
  }

  /// Adds `flick_code_push` to dependencies if it is missing.
  ///
  /// Returns null when nothing changed.
  SetupStep? ensureDependency() {
    var text = pubspec.readAsStringSync();
    if (text.contains('flick_code_push:')) return null;

    final pluginPath = _resolvePluginPath();
    final relative = p.relative(pluginPath, from: dir).replaceAll(r'\', '/');

    final anchor = RegExp(r'\ndependencies:\s*\n');
    final match = anchor.firstMatch(text);
    if (match == null) {
      throw FlickCliException(
        'could not find a `dependencies:` section in pubspec.yaml; add '
        'flick_code_push manually.',
      );
    }
    final insertion = '  flick_code_push:\n    path: $relative\n';
    text = text.replaceRange(match.end, match.end, insertion);
    pubspec.writeAsStringSync(text);
    return SetupStep('added flick_code_push to pubspec.yaml');
  }

  /// Finds the sibling `flick_code_push` package next to this CLI.
  ///
  /// Resolving through the package config works both for `dart run flick_cli:flick`
  /// and for a globally activated path install, where `Platform.script` points at
  /// a snapshot in the pub cache instead of the source tree.
  String _resolvePluginPath() {
    final override = Platform.environment['FLICK_PLUGIN_PATH'];
    if (override != null && override.isNotEmpty) return override;

    final uri = _resolvePackageUriSync(Uri.parse('package:flick_cli/flick_cli.dart'));
    if (uri != null && uri.scheme == 'file') {
      // .../flick_cli/lib/flick_cli.dart -> .../flick_cli -> .../packages
      final packagesDir = p.dirname(p.dirname(p.dirname(uri.toFilePath())));
      final candidate = p.join(packagesDir, 'flick_code_push');
      if (Directory(candidate).existsSync()) return candidate;
    }
    throw FlickCliException(
      'could not locate the flick_code_push package. Set FLICK_PLUGIN_PATH to its '
      'directory, or add it to pubspec.yaml yourself.',
    );
  }

  Uri? _resolvePackageUriSync(Uri packageUri) {
    // Isolate.resolvePackageUri is async; the sync mirror is good enough here and
    // keeps the setup path free of futures.
    try {
      return Isolate.resolvePackageUriSync(packageUri);
    } catch (_) {
      return null;
    }
  }

  /// Inserts or updates the `dev.flick.*` meta-data inside `<application>`.
  SetupStep? ensureAndroidManifest(FlickProjectConfig config, String publicKey) {
    var text = androidManifest.readAsStringSync();
    final existing = text.contains('dev.flick.appId');

    String upsert(String body, String name, String value) {
      final pattern = RegExp(
        '<meta-data\\s+android:name="${RegExp.escape(name)}"\\s+android:value="[^"]*"\\s*/>',
      );
      final replacement =
          '<meta-data android:name="$name" android:value="${_xmlEscape(value)}" />';
      if (pattern.hasMatch(body)) return body.replaceAll(pattern, replacement);
      return body;
    }

    if (existing) {
      text = upsert(text, 'dev.flick.appId', config.appId);
      text = upsert(text, 'dev.flick.serverUrl', config.serverUrl);
      text = upsert(text, 'dev.flick.publicKey', publicKey);
      text = upsert(text, 'dev.flick.channel', config.channel);
    } else {
      final close = text.lastIndexOf('</application>');
      if (close < 0) {
        throw FlickCliException('no </application> tag in AndroidManifest.xml');
      }
      final block = StringBuffer()
        ..writeln()
        ..writeln('        <!-- Flick code push. Read before Application.onCreate. -->')
        ..writeln('        <meta-data android:name="dev.flick.appId" '
            'android:value="${_xmlEscape(config.appId)}" />')
        ..writeln('        <meta-data android:name="dev.flick.serverUrl" '
            'android:value="${_xmlEscape(config.serverUrl)}" />')
        ..writeln('        <meta-data android:name="dev.flick.publicKey" '
            'android:value="${_xmlEscape(publicKey)}" />')
        ..writeln('        <meta-data android:name="dev.flick.channel" '
            'android:value="${_xmlEscape(config.channel)}" />');
      text = text.replaceRange(close, close, block.toString());
    }

    String? warning;
    // A plain-HTTP dev server is unreachable on Android 9+ without this opt-in,
    // and the failure is silent, so wire it up rather than let the first run fail.
    if (config.serverUrl.startsWith('http://') &&
        !text.contains('android:usesCleartextTraffic')) {
      text = text.replaceFirst('<application', '<application\n        android:usesCleartextTraffic="true"');
      warning = 'enabled usesCleartextTraffic for the plain-HTTP dev server — '
          'remove it before you ship';
    }

    final before = androidManifest.readAsStringSync();
    if (before == text) return null;
    androidManifest.writeAsStringSync(text);
    return SetupStep(
      existing ? 'updated dev.flick meta-data in AndroidManifest.xml'
               : 'added dev.flick meta-data to AndroidManifest.xml',
      warning: warning,
    );
  }

  /// Adds the import and the post-first-frame health call to `main()`.
  SetupStep? ensureDartWiring() {
    if (!mainDart.existsSync()) {
      return const SetupStep(
        'skipped lib/main.dart (not found)',
        warning: 'call FlickCodePush.confirmAfterFirstFrame() after runApp yourself, '
            'or every patch will be rolled back',
      );
    }
    var text = mainDart.readAsStringSync();
    if (text.contains('confirmAfterFirstFrame')) return null;

    const import = "import 'package:flick_code_push/flick_code_push.dart';";
    if (!text.contains(import)) {
      final imports = RegExp(r"^import .*;$", multiLine: true).allMatches(text).toList();
      if (imports.isEmpty) {
        text = '$import\n$text';
      } else {
        final last = imports.last;
        text = text.replaceRange(last.end, last.end, '\n$import');
      }
    }

    final runApp = RegExp(r'runApp\s*\([^;]*\);').firstMatch(text);
    if (runApp == null) {
      mainDart.writeAsStringSync(text);
      return const SetupStep(
        'added the flick_code_push import to lib/main.dart',
        warning: 'could not find a runApp(...) call — add '
            'FlickCodePush.confirmAfterFirstFrame() after it yourself, or every '
            'patch will be rolled back',
      );
    }
    const call = '\n\n  // Confirms the running patch is healthy once a frame has '
        'rendered.\n  // Without this, every patch is rolled back after two launches.\n'
        '  FlickCodePush.confirmAfterFirstFrame();';
    text = text.replaceRange(runApp.end, runApp.end, call);
    mainDart.writeAsStringSync(text);
    return const SetupStep('wired FlickCodePush.confirmAfterFirstFrame() into main()');
  }

  Future<void> pubGet() async {
    final result = await Process.run(
      Platform.isWindows ? 'flutter.bat' : 'flutter',
      ['pub', 'get'],
      workingDirectory: dir,
      runInShell: true,
    );
    if (result.exitCode != 0) {
      throw FlickCliException('flutter pub get failed:\n${result.stderr}');
    }
  }

  /// Adds the key file to .gitignore — it is a private signing key.
  SetupStep? ensureGitignore(String keyFile) {
    final f = File(p.join(dir, '.gitignore'));
    if (!f.existsSync()) return null;
    final text = f.readAsStringSync();
    if (text.contains(keyFile)) return null;
    f.writeAsStringSync(
      '$text\n# Flick signing key — never commit this.\n$keyFile\n',
    );
    return SetupStep('added $keyFile to .gitignore');
  }
}

String _xmlEscape(String v) => const HtmlEscape(HtmlEscapeMode.attribute).convert(v);

/// Guesses a device-reachable URL from the URL the CLI uses.
///
/// `localhost` means the phone itself once the manifest is on a device, which is
/// the single most common way a first run fails.
String deviceUrlFor(String adminUrl) {
  final uri = Uri.parse(adminUrl);
  if (uri.host == 'localhost' || uri.host == '127.0.0.1') {
    return uri.replace(host: '10.0.2.2').toString();
  }
  return adminUrl;
}
