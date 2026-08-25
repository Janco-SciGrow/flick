import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:flick_cli/src/apk.dart';
import 'package:flick_cli/src/commands.dart';
import 'package:flick_cli/src/flutter_env.dart';

Future<void> main(List<String> args) async {
  final runner = CommandRunner<int>(
    'flick',
    'Self-hosted code push for Flutter on Android.',
  )
    ..addCommand(KeygenCommand())
    ..addCommand(TokenCommand())
    ..addCommand(InitCommand())
    ..addCommand(CreateAppCommand())
    ..addCommand(ReleaseCommand())
    ..addCommand(PatchCommand())
    ..addCommand(PromoteCommand())
    ..addCommand(StatusCommand())
    ..addCommand(SimulateCommand())
    ..addCommand(GcCommand());

  try {
    exitCode = await runner.run(args) ?? 0;
  } on UsageException catch (e) {
    stderr.writeln(e);
    exitCode = 64;
  } on FlickCliException catch (e) {
    stderr.writeln('error: ${e.message}');
    exitCode = 1;
  } on FlickArtifactException catch (e) {
    stderr.writeln('error: ${e.message}');
    exitCode = 1;
  }
}
