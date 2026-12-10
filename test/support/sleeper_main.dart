// A process with a child of its own that both run until stopped:
// `test/process_tether_test.dart` checks that they outlive, or do not
// outlive, a parent killed under them.
//
//   dart sleeper_main.dart <pid file> <dart>   starts a leaf, records both pids
//   dart sleeper_main.dart leaf                 sleeps
//
// The pid file is written whole, by a rename, once the leaf has started, so
// a reader that sees it sees both pids.
import 'dart:io';

Future<void> main(List<String> args) async {
  if (args.first != 'leaf') {
    final leaf = await Process.start(args[1], [
      Platform.script.toFilePath(),
      'leaf',
    ]);
    File('${args[0]}.partial')
      ..writeAsStringSync('$pid ${leaf.pid}')
      ..renameSync(args[0]);
  }
  await Future<void>.delayed(const Duration(hours: 1));
}
