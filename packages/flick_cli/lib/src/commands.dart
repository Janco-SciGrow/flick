import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:crypto/crypto.dart';
import 'package:flick_protocol/flick_protocol.dart';
import 'package:path/path.dart' as p;

import 'api_client.dart';
import 'apk.dart';
import 'flutter_env.dart';
import 'project.dart';

/// Options every project-aware command shares.
///
/// Everything here resolves in the same order: explicit flag, then environment,
/// then `flick.yaml`. Once a project is set up, day-to-day commands need no
/// flags at all.
mixin _ProjectOptions on Command<int> {
  FlickProjectConfig? _cached;

  void addProjectOptions({bool includeKey = true}) {
    argParser
      ..addOption('project', defaultsTo: '.', help: 'Flutter project directory.')
      ..addOption('app-id', help: 'Overrides app_id from flick.yaml.')
      ..addOption('server', help: 'Server URL the CLI talks to.', valueHelp: 'url')
      ..addOption('token', help: 'Admin bearer token.', valueHelp: 'token');
    if (includeKey) {
      argParser.addOption('key', help: 'Path to the signing key file.', valueHelp: 'path');
    }
  }

  String get projectDir => argResults!['project'] as String? ?? '.';

  FlickProjectConfig? get configOrNull =>
      _cached ??= FlickProjectConfig.load(projectDir);

  FlickProjectConfig get config {
    final c = configOrNull;
    if (c == null) {
      throw FlickCliException(
        'no flick.yaml in $projectDir.\n'
        'Run `flick release` (it sets everything up) or `flick init` first.',
      );
    }
    return c;
  }

  String get appId =>
      (argResults!['app-id'] as String?) ?? config.appId;

  String get adminUrl {
    final flag = argResults!['server'] as String? ??
        Platform.environment['FLICK_SERVER_URL'];
    if (flag != null && flag.isNotEmpty) return flag;
    final c = configOrNull;
    if (c != null) return c.adminUrl;
    throw FlickCliException(
      'no server URL. Pass --server, set FLICK_SERVER_URL, or add admin_url to '
      'flick.yaml.',
    );
  }

  String get adminToken {
    final v =
        argResults!['token'] as String? ?? Platform.environment['FLICK_ADMIN_TOKEN'];
    if (v == null || v.isEmpty) {
      throw FlickCliException(
        'no admin token. Pass --token or set FLICK_ADMIN_TOKEN.',
      );
    }
    return v;
  }

  FlickApiClient client() => FlickApiClient(baseUrl: adminUrl, adminToken: adminToken);

  String get keyPath {
    final flag = argResults!.options.contains('key')
        ? argResults!['key'] as String?
        : null;
    final name = flag ??
        Platform.environment['FLICK_KEY_FILE'] ??
        configOrNull?.keyFile ??
        'flick-keys.json';
    return p.isAbsolute(name) ? name : p.join(projectDir, name);
  }

  FlickKeyPair loadKeys() {
    final file = File(keyPath);
    if (!file.existsSync()) {
      throw FlickCliException(
        'signing key not found at ${file.path}. Run `flick release` (it creates '
        'one) or `flick keygen`.',
      );
    }
    return FlickKeyPair.fromJson(
      jsonDecode(file.readAsStringSync()) as Map<String, dynamic>,
    );
  }

  /// Brings the project to a working state: config, key, plugin wiring, and a
  /// registered app on the server. Idempotent — a no-op on every run after the
  /// first, printing nothing.
  Future<FlickProjectConfig> bootstrap({required bool quiet}) async {
    final project = FlickProject(projectDir)..ensureIsFlutterProject();
    final steps = <SetupStep>[];
    var created = false;

    var cfg = configOrNull;
    if (cfg == null) {
      created = true;
      final admin = adminUrl;
      final device = (argResults!.options.contains('device-url')
              ? argResults!['device-url'] as String?
              : null) ??
          deviceUrlFor(admin);
      cfg = FlickProjectConfig(
        appId: (argResults!['app-id'] as String?) ?? project.detectAppId(),
        serverUrl: device,
        adminUrl: admin,
      );
      cfg.save(projectDir);
      _cached = cfg;
      steps.add(SetupStep('wrote flick.yaml (app_id: ${cfg.appId})'));
      if (device != admin) {
        steps.add(SetupStep(
          'app will use $device',
          warning: 'derived from $admin — correct for an emulator; use your LAN IP '
              'for a physical device',
        ));
      }
    }

    final keyFile = File(keyPath);
    if (!keyFile.existsSync()) {
      final keys = generateKeyPair();
      keyFile.parent.createSync(recursive: true);
      keyFile.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(keys.toJson()),
      );
      steps.add(SetupStep(
        'generated a signing key at ${p.relative(keyFile.path, from: projectDir)}',
        warning: 'keep it secret and back it up — losing it means no shipped build '
            'can ever accept a patch again',
      ));
    }
    final keys = loadKeys();

    final dep = project.ensureDependency();
    if (dep != null) steps.add(dep);

    final manifest = project.ensureAndroidManifest(cfg, keys.publicKeySpkiBase64);
    if (manifest != null) steps.add(manifest);

    final dart = project.ensureDartWiring();
    if (dart != null) steps.add(dart);

    final ignore = project.ensureGitignore(cfg.keyFile);
    if (ignore != null) steps.add(ignore);

    if (dep != null) {
      steps.add(const SetupStep('ran flutter pub get'));
      await project.pubGet();
    }

    // Upsert, so the server always holds the public key this project signs with.
    final api = client();
    try {
      await api.createApp(
        id: cfg.appId,
        name: cfg.appId,
        publicKeySpkiBase64: keys.publicKeySpkiBase64,
      );
      if (created) steps.add(SetupStep('registered ${cfg.appId} with the server'));
    } finally {
      api.close();
    }

    if (steps.isNotEmpty && !quiet) {
      stdout.writeln('Setting up:');
      for (final s in steps) {
        stdout.writeln('  · ${s.summary}');
        if (s.warning != null) stdout.writeln('    ! ${s.warning}');
      }
      stdout.writeln('');
    }
    return cfg;
  }
}

class KeygenCommand extends Command<int> {
  KeygenCommand() {
    argParser
      ..addOption('out', abbr: 'o', defaultsTo: 'flick-keys.json')
      ..addFlag('force', negatable: false, help: 'Overwrite an existing key file.');
  }

  @override
  String get name => 'keygen';

  @override
  String get description =>
      'Generate the ECDSA P-256 signing key used to sign patch manifests.';

  @override
  int run() {
    final out = File(argResults!['out'] as String);
    if (out.existsSync() && !(argResults!['force'] as bool)) {
      // Overwriting the key silently would brick every installed app: they
      // verify against the old public key and would reject all future patches.
      throw FlickCliException(
        '${out.path} already exists. Rotating this key means every already-shipped '
        'build stops accepting patches until it is replaced through the store. '
        'Pass --force if that is really what you want.',
      );
    }
    final keys = generateKeyPair();
    out.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(keys.toJson()));

    stdout
      ..writeln('Wrote private signing key to ${out.path}')
      ..writeln('KEEP THIS FILE SECRET. Anyone holding it can push code to your users,')
      ..writeln('and losing it means no shipped build can ever accept a patch again.')
      ..writeln('')
      ..writeln('Public key (flick release wires this into your manifest for you):')
      ..writeln('  ${keys.publicKeySpkiBase64}');
    return 0;
  }
}

class TokenCommand extends Command<int> {
  @override
  String get name => 'token';

  @override
  String get description => 'Generate a random admin token for FLICK_ADMIN_TOKENS.';

  @override
  int run() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(32, (_) => rnd.nextInt(256));
    stdout.writeln(base64Url.encode(bytes).replaceAll('=', ''));
    return 0;
  }
}

class InitCommand extends Command<int> with _ProjectOptions {
  InitCommand() {
    addProjectOptions();
    argParser.addOption('device-url',
        help: 'URL the app uses. Defaults to a guess based on --server.');
  }

  @override
  String get name => 'init';

  @override
  String get description =>
      'Set up code push in this project (also done automatically by `flick release`).';

  @override
  Future<int> run() async {
    final cfg = await bootstrap(quiet: false);
    stdout
      ..writeln('${cfg.appId} is ready.')
      ..writeln('Next: flick release');
    return 0;
  }
}

class CreateAppCommand extends Command<int> with _ProjectOptions {
  CreateAppCommand() {
    addProjectOptions();
    argParser.addOption('name', help: 'Human-readable name.');
  }

  @override
  String get name => 'create-app';

  @override
  String get description => 'Register an app with the server.';

  @override
  Future<int> run() async {
    final id = appId;
    final keys = loadKeys();
    final api = client();
    try {
      await api.createApp(
        id: id,
        name: argResults!['name'] as String? ?? id,
        publicKeySpkiBase64: keys.publicKeySpkiBase64,
      );
      stdout.writeln('Registered $id.');
      return 0;
    } finally {
      api.close();
    }
  }
}

class ReleaseCommand extends Command<int> with _ProjectOptions {
  ReleaseCommand() {
    addProjectOptions();
    argParser
      ..addOption('artifact', help: 'Path to an already-built release APK or AAB.')
      ..addOption('release-version',
          help: 'versionName+versionCode. Defaults to the pubspec version.')
      ..addOption('device-url',
          help: 'URL the app uses. Defaults to a guess based on --server.')
      ..addFlag('no-build',
          negatable: false, help: 'Use an existing build instead of running one.')
      ..addFlag('force',
          negatable: false,
          help: 'Replace the baseline of an existing release. Only safe if that '
              'build never reached a device.')
      ..addOption('build-target',
          defaultsTo: 'apk', allowed: ['apk', 'appbundle'], help: 'What to build.');
  }

  @override
  String get name => 'release';

  @override
  String get description =>
      'Set up if needed, build, and record the store build patches will target.';

  @override
  Future<int> run() async {
    final cfg = await bootstrap(quiet: false);
    final releaseVersion = argResults!['release-version'] as String? ??
        releaseVersionFromPubspec(projectDir);

    final env = await FlutterEnv.detect();
    stdout.writeln('Flutter ${env.frameworkVersion} (engine ${env.engineRevision})');

    if (!(argResults!['no-build'] as bool)) {
      await runFlutterBuild(
        projectDir: projectDir,
        target: argResults!['build-target'] as String,
        releaseVersion: releaseVersion,
      );
    }

    final artifactPath = argResults!['artifact'] as String? ??
        defaultReleaseApk(projectDir) ??
        (throw FlickCliException(
          'no release artifact found. Drop --no-build, or pass --artifact.',
        ));

    stdout.writeln('Reading $artifactPath');
    final artifact = AndroidArtifact.open(artifactPath);
    final snapshots = artifact.snapshots();
    final fingerprint = artifact.fingerprint();

    final api = client();
    try {
      final baselines = <String, dynamic>{};
      for (final s in snapshots) {
        stdout.writeln('  ${s.abi.padRight(12)} ${_mb(s.size)}  ${s.sha256Hex}');
        await api.uploadArtifact(s.sha256Hex, s.bytes);
        baselines[s.abi] = {
          'arch': s.abi,
          'sha256': s.sha256Hex,
          'size': s.size,
          'artifactId': s.sha256Hex,
        };
      }

      // The per-entry fingerprint is stored as an ordinary artifact so a later
      // `flick patch` can say exactly which file changed.
      final detail = Uint8List.fromList(
        utf8.encode(jsonEncode({'entries': fingerprint.entries})),
      );
      final detailId = sha256.convert(detail).toString();
      await api.uploadArtifact(detailId, detail);

      await api.createRelease(
        appId: cfg.appId,
        releaseVersion: releaseVersion,
        engineRevision: env.engineRevision,
        flutterVersion: env.frameworkVersion,
        nativeFingerprint: fingerprint.digest,
        nativeFingerprintArtifactId: detailId,
        baselines: baselines,
        force: argResults!['force'] as bool,
      );

      stdout
        ..writeln('')
        ..writeln('Release $releaseVersion recorded for ${cfg.appId}.')
        ..writeln('Install this exact build, then ship fixes with `flick patch`:')
        ..writeln('  $artifactPath')
        ..writeln('')
        ..writeln('Patches for this release must be built with '
            'Flutter ${env.frameworkVersion}.');
      return 0;
    } finally {
      api.close();
    }
  }
}

class PatchCommand extends Command<int> with _ProjectOptions {
  PatchCommand() {
    addProjectOptions();
    argParser
      ..addOption('artifact', help: 'Path to an already-built release APK or AAB.')
      ..addOption('release-version',
          help: 'Release to patch. Defaults to the pubspec version.')
      ..addOption('channel', help: 'Overrides the channel from flick.yaml.')
      ..addOption('rollout',
          defaultsTo: '100',
          help: 'Percent of devices served immediately. Use 0 to stage silently.')
      ..addOption('notes', defaultsTo: '')
      ..addFlag('no-build',
          negatable: false, help: 'Use an existing build instead of running one.')
      ..addOption('build-target', defaultsTo: 'apk', allowed: ['apk', 'appbundle'])
      ..addFlag('force',
          negatable: false,
          help: 'Ship even though non-Dart parts of the app changed.');
  }

  @override
  String get name => 'patch';

  @override
  String get description => 'Build, diff and publish a Dart-only patch.';

  @override
  Future<int> run() async {
    final cfg = await bootstrap(quiet: true);
    final releaseVersion = argResults!['release-version'] as String? ??
        releaseVersionFromPubspec(projectDir);
    final rollout = int.parse(argResults!['rollout'] as String);
    final channel = argResults!['channel'] as String? ?? cfg.channel;

    final env = await FlutterEnv.detect();
    final api = client();
    try {
      final releaseInfo = await api.getRelease(cfg.appId, releaseVersion);
      if (releaseInfo == null) {
        throw FlickCliException(
          'no release $releaseVersion for ${cfg.appId}.\n'
          'Run `flick release` from the commit you shipped to devices first.',
        );
      }
      final release = releaseInfo['release'] as Map<String, dynamic>;
      final existingPatches =
          (releaseInfo['patches'] as List).cast<Map<String, dynamic>>();

      // A snapshot from a different engine will be rejected by the Dart VM at
      // load time, so catch it here rather than on a million devices.
      final releaseEngine = release['engineRevision'] as String;
      if (releaseEngine.isNotEmpty && releaseEngine != env.engineRevision) {
        throw FlickCliException(
          'engine mismatch.\n'
          '  release $releaseVersion was built with engine $releaseEngine\n'
          '  you are running                        engine ${env.engineRevision}\n'
          'Check out the Flutter version you shipped with and try again.',
        );
      }

      if (!(argResults!['no-build'] as bool)) {
        await runFlutterBuild(
          projectDir: projectDir,
          target: argResults!['build-target'] as String,
          releaseVersion: releaseVersion,
        );
      }

      final artifactPath = argResults!['artifact'] as String? ??
          defaultReleaseApk(projectDir) ??
          (throw FlickCliException('no artifact found. Drop --no-build, or pass '
              '--artifact.'));

      stdout.writeln('Reading $artifactPath');
      final artifact = AndroidArtifact.open(artifactPath);
      final fingerprint = artifact.fingerprint();

      await _checkNonDartChanges(
        api: api,
        release: release,
        fingerprint: fingerprint,
        force: argResults!['force'] as bool,
      );

      final baselines = (release['baselines'] as Map<String, dynamic>);
      final patchNumber = existingPatches.isEmpty
          ? 1
          : existingPatches
                  .map((p) => (p['number'] as num).toInt())
                  .reduce((a, b) => a > b ? a : b) +
              1;

      final keys = loadKeys();
      final artifacts = <String, dynamic>{};

      for (final snapshot in artifact.snapshots()) {
        final baseline = baselines[snapshot.abi] as Map<String, dynamic>?;
        if (baseline == null) {
          stdout.writeln('  ${snapshot.abi}: no baseline in the release, skipping');
          continue;
        }
        if (baseline['sha256'] == snapshot.sha256Hex) {
          stdout.writeln('  ${snapshot.abi}: identical to the release, skipping');
          continue;
        }

        final base = await api.downloadBaseline(
          appId: cfg.appId,
          releaseVersion: releaseVersion,
          arch: snapshot.abi,
        );

        final delta = createDelta(base: base, target: snapshot.bytes);
        final fullGz = Uint8List.fromList(gzip.encode(snapshot.bytes));

        final useDelta = delta.bytes.length < fullGz.length;
        final payload = useDelta ? delta.bytes : fullGz;
        final type = useDelta ? ArtifactType.delta : ArtifactType.full;

        // Prove the patch reconstructs the exact snapshot before anyone
        // downloads it. Cheap here, catastrophic in the field.
        if (useDelta) {
          final rebuilt = applyDelta(base: base, delta: payload);
          if (sha256.convert(rebuilt).toString() != snapshot.sha256Hex) {
            throw FlickCliException(
              'internal error: delta for ${snapshot.abi} did not reproduce the '
              'snapshot. Refusing to upload.',
            );
          }
        }

        stdout.writeln('  ${snapshot.abi.padRight(12)} ${type.name} '
            '${_mb(payload.length)} '
            '(${(payload.length / snapshot.size * 100).toStringAsFixed(1)}% of '
            '${_mb(snapshot.size)})');

        final manifest = PatchManifest(
          appId: cfg.appId,
          arch: snapshot.abi,
          releaseVersion: releaseVersion,
          patchNumber: patchNumber,
          artifactType: type,
          artifactSize: payload.length,
          artifactSha256: sha256.convert(payload).toString(),
          baseSha256: baseline['sha256'] as String,
          resultSha256: snapshot.sha256Hex,
          engineRevision: env.engineRevision,
          issuedAt: DateTime.now().toUtc(),
        );
        final manifestJson = jsonEncode(manifest.toJson());
        final signature = signBytes(
          privateKeyHex: keys.privateKeyHex,
          message: Uint8List.fromList(utf8.encode(manifestJson)),
        );

        await api.uploadArtifact(manifest.artifactSha256, payload);
        artifacts[snapshot.abi] = {
          'arch': snapshot.abi,
          'artifactId': manifest.artifactSha256,
          'manifestJson': manifestJson,
          'signatureBase64': base64.encode(signature),
        };
      }

      if (artifacts.isEmpty) {
        stdout.writeln('Nothing to patch: the Dart code is identical to the release.');
        return 0;
      }

      await api.createPatch(
        appId: cfg.appId,
        releaseVersion: releaseVersion,
        artifacts: artifacts,
        channel: channel,
        rolloutPercent: rollout,
        notes: argResults!['notes'] as String,
        number: patchNumber,
      );

      stdout.writeln('');
      if (rollout >= 100) {
        stdout
          ..writeln('Patch $patchNumber is LIVE for everyone on $channel.')
          ..writeln('Devices pick it up on their next check and run it after the '
              'next full restart.');
      } else if (rollout == 0) {
        stdout
          ..writeln('Patch $patchNumber uploaded but serving nobody.')
          ..writeln('  flick promote --patch $patchNumber --rollout 100');
      } else {
        stdout
          ..writeln('Patch $patchNumber is live for $rollout% of $channel.')
          ..writeln('  flick promote --patch $patchNumber --rollout 100');
      }
      return 0;
    } finally {
      api.close();
    }
  }

  /// Compares the rebuilt artifact against the release for changes a Dart-only
  /// patch cannot deliver. This is the mistake everyone makes once: tweak an
  /// image or add a plugin, ship a patch, and wonder why nothing changed.
  Future<void> _checkNonDartChanges({
    required FlickApiClient api,
    required Map<String, dynamic> release,
    required NativeFingerprint fingerprint,
    required bool force,
  }) async {
    final expected = release['nativeFingerprint'] as String? ?? '';
    if (expected.isEmpty || expected == fingerprint.digest) return;

    var diff = const FingerprintDiff(blocking: [], benign: []);
    final detailId = release['nativeFingerprintArtifactId'] as String? ?? '';
    if (detailId.isNotEmpty) {
      try {
        final raw = await api.downloadArtifactBytes(detailId);
        final entries =
            (jsonDecode(utf8.decode(raw)) as Map<String, dynamic>)['entries'];
        diff = FingerprintDiff.between(
          NativeFingerprint(
            digest: expected,
            entries: (entries as Map<String, dynamic>).cast<String, String>(),
          ),
          fingerprint,
        );
      } catch (_) {
        // Detail is a nicety; fall through to the coarse warning below.
      }
    }

    stdout.writeln('');
    stdout.writeln('Non-Dart parts of this build differ from the release:');
    for (final line in [...diff.blocking, ...diff.benign].take(40)) {
      stdout.writeln('  $line');
    }
    final total = diff.blocking.length + diff.benign.length;
    if (total > 40) stdout.writeln('  ... and ${total - 40} more');
    if (total == 0) {
      stdout.writeln('  (no per-entry detail available for this release)');
    }

    if (diff.hasBlocking || total == 0) {
      if (!force) {
        throw FlickCliException(
          '\nA patch replaces Dart code only. Assets, native libraries, the '
          'Android manifest and compiled Java/Kotlin all come from the store '
          'build and will NOT change.\n'
          'Ship a new store release, or pass --force if you are certain the '
          'listed changes do not matter.',
        );
      }
      stdout.writeln('\n--force given: shipping anyway.');
    } else {
      stdout.writeln('\nNone of these affect runtime behaviour; continuing.');
    }
  }
}

class PromoteCommand extends Command<int> with _ProjectOptions {
  PromoteCommand() {
    addProjectOptions(includeKey: false);
    argParser
      ..addOption('release-version',
          help: 'Defaults to the pubspec version of the current directory.')
      ..addOption('patch', mandatory: true)
      ..addOption('rollout', help: 'Percent of devices, 0-100.')
      ..addOption('channel')
      ..addFlag('halt', negatable: false, help: 'Stop serving this patch.')
      ..addFlag('resume', negatable: false, help: 'Undo a halt.');
  }

  @override
  String get name => 'promote';

  @override
  String get description => 'Change a patch rollout, channel, or halt state.';

  @override
  Future<int> run() async {
    final releaseVersion = argResults!['release-version'] as String? ??
        releaseVersionFromPubspec(projectDir);
    final api = client();
    try {
      final rolloutArg = argResults!['rollout'] as String?;
      final result = await api.setRollout(
        appId: appId,
        releaseVersion: releaseVersion,
        patchNumber: int.parse(argResults!['patch'] as String),
        rolloutPercent: rolloutArg == null ? null : int.parse(rolloutArg),
        channel: argResults!['channel'] as String?,
        halted: (argResults!['halt'] as bool)
            ? true
            : ((argResults!['resume'] as bool) ? false : null),
      );
      final patch = result['patch'] as Map<String, dynamic>;
      stdout.writeln('Patch ${patch['number']}: ${patch['rolloutPercent']}% of '
          '${patch['channel']}${(patch['halted'] as bool) ? ' (HALTED)' : ''}');
      return 0;
    } finally {
      api.close();
    }
  }
}

class StatusCommand extends Command<int> with _ProjectOptions {
  StatusCommand() {
    addProjectOptions(includeKey: false);
    argParser.addOption('release-version',
        help: 'Defaults to the pubspec version of the current directory.');
  }

  @override
  String get name => 'status';

  @override
  String get description => 'Show patches and their health for a release.';

  @override
  Future<int> run() async {
    final releaseVersion = argResults!['release-version'] as String? ??
        releaseVersionFromPubspec(projectDir);
    final api = client();
    try {
      final info = await api.getRelease(appId, releaseVersion);
      if (info == null) {
        stdout.writeln('No release $releaseVersion. Run `flick release` first.');
        return 1;
      }
      final release = info['release'] as Map<String, dynamic>;
      stdout
        ..writeln('Release $releaseVersion')
        ..writeln('  flutter ${release['flutterVersion']} '
            '(engine ${release['engineRevision']})')
        ..writeln('  ABIs: ${(release['baselines'] as Map).keys.join(', ')}')
        ..writeln('');

      final patches = (info['patches'] as List).cast<Map<String, dynamic>>();
      if (patches.isEmpty) {
        stdout.writeln('  no patches');
        return 0;
      }
      stdout.writeln('  #   channel   rollout  state     installs  boots(ok/fail)');
      for (final patch in patches) {
        final stats = patch['stats'] as Map<String, dynamic>;
        final state = (patch['halted'] as bool) ? 'HALTED' : 'serving';
        stdout.writeln('  ${'${patch['number']}'.padRight(4)}'
            '${(patch['channel'] as String).padRight(10)}'
            '${'${patch['rolloutPercent']}%'.padRight(9)}'
            '${state.padRight(10)}'
            '${'${stats['installed']}'.padRight(10)}'
            '${stats['bootSucceeded']}/${stats['bootFailed']}');
        if (patch['halted'] as bool && (patch['haltReason'] as String).isNotEmpty) {
          stdout.writeln('        ${patch['haltReason']}');
        }
      }
      return 0;
    } finally {
      api.close();
    }
  }
}

class SimulateCommand extends Command<int> with _ProjectOptions {
  SimulateCommand() {
    addProjectOptions();
    argParser
      ..addOption('release-version',
          help: 'Defaults to the pubspec version of the current directory.')
      ..addOption('arch', defaultsTo: 'arm64-v8a', allowed: kSupportedAbis)
      ..addOption('channel')
      ..addOption('device-id',
          defaultsTo: 'simulated-device',
          help: 'Change this to land in a different rollout bucket.')
      ..addOption('current-patch',
          defaultsTo: '0', help: 'Patch number the pretend device is already on.');
  }

  @override
  String get name => 'simulate';

  @override
  String get description =>
      'Act as a device: check, verify the signature, download and apply a patch.';

  @override
  Future<int> run() async {
    final arch = argResults!['arch'] as String;
    final releaseVersion = argResults!['release-version'] as String? ??
        releaseVersionFromPubspec(projectDir);
    final keys = loadKeys();
    final api = client();

    try {
      // A real device reads its baseline out of the installed APK. Pulling the
      // release baseline is equivalent and does not need a device attached.
      stdout.writeln('Fetching the release baseline for $arch...');
      final base = await api.downloadBaseline(
        appId: appId,
        releaseVersion: releaseVersion,
        arch: arch,
      );
      final baseSha = sha256.convert(base).toString();
      stdout.writeln('  baseline ${_mb(base.length)}  $baseSha');

      final response = await api.check({
        'appId': appId,
        'arch': arch,
        'releaseVersion': releaseVersion,
        'currentPatchNumber': int.parse(argResults!['current-patch'] as String),
        'channel': argResults!['channel'] as String? ?? config.channel,
        'deviceId': argResults!['device-id'] as String,
        'baseSha256': baseSha,
        'engineRevision': '',
      });

      if (response['patchAvailable'] != true) {
        final reason = response['reason'] as String?;
        stdout.writeln('\nNo patch offered${reason == null ? '' : ': $reason'}.');
        stdout.writeln('If you expected one, check the rollout with `flick status`.');
        return 0;
      }

      final manifestJson = response['manifest'] as String;
      final signatureB64 = response['signature'] as String;
      final artifactUrl = response['artifactUrl'] as String;

      // Step 1 on-device: is this manifest really from the key that owns the app?
      final signatureOk = verifyBytes(
        publicKeySpkiBase64: keys.publicKeySpkiBase64,
        message: Uint8List.fromList(utf8.encode(manifestJson)),
        derSignature: base64.decode(signatureB64),
      );
      stdout.writeln('\nsignature      ${signatureOk ? 'VALID' : 'INVALID'}');
      if (!signatureOk) {
        stdout.writeln('\nThe app would reject this patch: the server is serving '
            'manifests signed by a different key than ${config.keyFile}.');
        return 1;
      }

      final manifest =
          PatchManifest.fromJson(jsonDecode(manifestJson) as Map<String, dynamic>);
      stdout
        ..writeln('patch          ${manifest.patchNumber}')
        ..writeln('type           ${manifest.artifactType.name}')
        ..writeln('size           ${_mb(manifest.artifactSize)}')
        ..writeln('url            $artifactUrl');

      if (manifest.baseSha256 != baseSha) {
        stdout.writeln('\nbaseline       MISMATCH — the app would reject this patch');
        return 1;
      }
      stdout.writeln('baseline       matches');

      final artifact = await api.downloadArtifactBytes(artifactUrl.split('/').last);
      if (sha256.convert(artifact).toString() != manifest.artifactSha256) {
        stdout.writeln('download       DIGEST MISMATCH');
        return 1;
      }
      stdout.writeln('download       ${_mb(artifact.length)} verified');

      final result = manifest.artifactType == ArtifactType.delta
          ? applyDelta(base: base, delta: artifact)
          : Uint8List.fromList(gzip.decode(artifact));
      if (sha256.convert(result).toString() != manifest.resultSha256) {
        stdout.writeln('apply          RESULT MISMATCH');
        return 1;
      }
      stdout
        ..writeln('apply          ${_mb(result.length)} reconstructed, digest matches')
        ..writeln('')
        ..writeln('A real device would install patch ${manifest.patchNumber} '
            'and use it on the next cold start.');
      return 0;
    } finally {
      api.close();
    }
  }
}

class GcCommand extends Command<int> with _ProjectOptions {
  GcCommand() {
    addProjectOptions(includeKey: false);
  }

  @override
  String get name => 'gc';

  @override
  String get description => 'Delete artifacts no release or patch references.';

  @override
  Future<int> run() async {
    final api = client();
    try {
      final r = await api.gc();
      stdout.writeln('Removed ${r['removed']} artifacts, ${r['live']} still referenced.');
      return 0;
    } finally {
      api.close();
    }
  }
}

String _mb(int bytes) => bytes < 1024 * 1024
    ? '${(bytes / 1024).toStringAsFixed(1)} KB'
    : '${(bytes / 1024 / 1024).toStringAsFixed(2)} MB';
