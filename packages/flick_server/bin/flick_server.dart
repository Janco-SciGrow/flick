import 'dart:io';

import 'package:flick_server/src/api.dart';
import 'package:flick_server/src/artifacts.dart';
import 'package:flick_server/src/config.dart';
import 'package:flick_server/src/store.dart';
import 'package:shelf/shelf_io.dart' as io;

Future<void> main(List<String> args) async {
  final ServerConfig config;
  try {
    config = ServerConfig.fromEnvironment();
  } on StateError catch (e) {
    stderr.writeln(e.message);
    exitCode = 64;
    return;
  }

  final store = await MetadataStore.open(config.dataDir);
  final artifacts = ArtifactStore(config.artifactDir);
  await artifacts.init();

  final api = FlickApi(config: config, store: store, artifacts: artifacts);
  final server = await io.serve(api.handler, config.host, config.port);
  server.autoCompress = true;

  stdout.writeln('flick-server listening on http://${server.address.host}:${server.port}');
  stdout.writeln('  data dir        ${config.dataDir.absolute.path}');
  stdout.writeln('  public base url ${config.publicBaseUrl}');
  stdout.writeln('  admin tokens    ${config.adminTokens.length} configured');
  stdout.writeln('  auto-halt       >${(config.autoHaltFailureRate * 100).round()}% '
      'boot failures over ${config.autoHaltMinSample} boots');

  // Metadata is flushed lazily; make sure a clean shutdown does not lose the
  // last few telemetry events or a just-uploaded patch.
  Future<void> shutdown(ProcessSignal signal) async {
    stdout.writeln('\nreceived $signal, flushing metadata...');
    await server.close(force: false);
    await store.close();
    exit(0);
  }

  ProcessSignal.sigint.watch().listen(shutdown);
  if (!Platform.isWindows) {
    ProcessSignal.sigterm.watch().listen(shutdown);
  }
}
