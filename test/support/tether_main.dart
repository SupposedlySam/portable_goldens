// A parent that `test/process_tether_test.dart` kills while its child runs.
//
//   dart tether_main.dart <tethered|plain> <dart> <sleeper> <pid file>
//
// It runs `sleeper_main.dart`, which starts a child of its own, either
// through a ProcessTether, as a build does, or with a plain `Process.run`, as
// builds did before #10.
import 'dart:io';

import 'package:portable_goldens/src/process/process_tether.dart';

Future<void> main(List<String> args) async {
  final [mode, dart, sleeper, pidFile] = args;
  final arguments = [sleeper, pidFile, dart];
  switch (mode) {
    case 'tethered':
      await ProcessTether.use(dart, (run) => run(dart, arguments));
    case 'plain':
      await Process.run(dart, arguments);
    default:
      throw ArgumentError.value(mode, 'mode');
  }
}
