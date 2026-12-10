import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/src/machine/flutter_sdk.dart';
import 'package:portable_goldens/src/process/process_runner.dart';
import 'package:portable_goldens/src/process/process_tether.dart';

void main() {
  final dart = FlutterSdk.current()!.dart;
  late Directory scratch;

  setUp(
    () => scratch = Directory.systemTemp.createTempSync(
      'portable_goldens_tether',
    ),
  );
  tearDown(() => scratch.deleteSync(recursive: true));

  // A Dart program written into the scratch folder.
  String script(String name, String source) => (File(
    '${scratch.path}${Platform.pathSeparator}$name',
  )..writeAsStringSync(source)).path;

  group('runs a process as Process.run does', () {
    test('its stdout, stderr and exit code, in the working directory and '
        'with exactly the environment given', () async {
      final program = script('speak.dart', r'''
import 'dart:io';
void main() {
  stdout.write('out ${Directory.current.path} ${Platform.environment['TETHER_PROBE']}');
  stderr.write('err ${Platform.environment.containsKey('TETHER_ABSENT')}');
  exitCode = 3;
}
''');
      final environment = {
        ...Platform.environment,
        'TETHER_PROBE': 'probe value',
      }..remove('TETHER_ABSENT');
      Future<ProcessResult> via(ProcessRunner run) => run(
        dart,
        [program],
        workingDirectory: scratch.path,
        environment: environment,
        includeParentEnvironment: false,
      );

      final plain = await via(Process.run);
      final tethered = await ProcessTether.use(dart, via);

      // The control: what the plain run said is what this test expects, so
      // the comparison below is between two real answers.
      expect(plain.exitCode, 3);
      expect(plain.stdout, contains('probe value'));
      expect(tethered.exitCode, plain.exitCode);
      expect(tethered.stdout, plain.stdout);
      expect(tethered.stderr, plain.stderr);
    });

    test('its stdout as bytes when no encoding is given', () async {
      final program = script('bytes.dart', '''
import 'dart:io';
void main() => stdout.add([0, 255, 10, 128]);
''');

      final result = await ProcessTether.use(
        dart,
        (run) => run(dart, [program], stdoutEncoding: null),
      );

      expect(result.stdout, [0, 255, 10, 128]);
    });

    test('throws ProcessException for an executable that cannot be started, '
        'as Process.run does', () async {
      final missing = '${scratch.path}${Platform.pathSeparator}no_such_tool';

      await expectLater(
        Process.run(missing, const []),
        throwsA(isA<ProcessException>()),
      );
      await expectLater(
        ProcessTether.use(dart, (run) => run(missing, const [])),
        throwsA(
          isA<ProcessException>().having(
            (e) => e.executable,
            'executable',
            missing,
          ),
        ),
      );
    });

    test('removes its watchdog script when done', () async {
      final before = _tetherFolders();
      await ProcessTether.use(dart, (run) => run(dart, ['--version']));
      expect(_tetherFolders(), before);
    });
  });

  group('when the process that started it dies', () {
    final started = <int>[];
    tearDown(() {
      // Nothing this group started outlives it, whatever it asserted.
      for (final pid in started) {
        Process.killPid(pid, ProcessSignal.sigkill);
      }
      started.clear();
    });

    // Starts `tether_main.dart` in [mode], waits for the child and its own
    // child to say they run, then kills the parent outright: no handler of
    // its own runs, as when a test runner or an agent kills a test process.
    // Returns the pids of the two it left.
    Future<List<int>> killParentOf(String mode) async {
      final pidFile = File('${scratch.path}/$mode.pids');
      final parent = await Process.start(dart, [
        '--packages=.dart_tool/package_config.json',
        'test/support/tether_main.dart',
        mode,
        dart,
        'test/support/sleeper_main.dart',
        pidFile.path,
      ]);
      started.add(parent.pid);
      final said = StringBuffer();
      parent.stdout.transform(utf8.decoder).listen(said.write);
      parent.stderr.transform(utf8.decoder).listen(said.write);
      for (var i = 0; i < 3000 && !pidFile.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(
        pidFile.existsSync(),
        isTrue,
        reason: 'the child never ran: $said',
      );
      final pids = pidFile
          .readAsStringSync()
          .split(' ')
          .map(int.parse)
          .toList();
      started.addAll(pids);
      expect(pids.map(_isRunning), [true, true], reason: 'both ran');

      expect(Process.killPid(parent.pid, ProcessSignal.sigkill), isTrue);
      await parent.exitCode;
      return pids;
    }

    test('a plain Process.run leaves its child and grandchild running: '
        'the orphan of #10', () async {
      final pids = await killParentOf('plain');

      await Future<void>.delayed(const Duration(seconds: 3));

      expect(pids.map(_isRunning), [true, true]);
    });

    test('a tethered run stops its child and grandchild', () async {
      final pids = await killParentOf('tethered');

      for (var i = 0; i < 150 && pids.any(_isRunning); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      expect(pids.map(_isRunning), [false, false]);
    });

    test('a run while another process runs stops its child and grandchild '
        'when that process dies, though the parent lives on: the '
        '`flutter_tester` a killed `flutter test` leaves (#10)', () async {
      // The process run only while: a sleeper of its own, its leaf at once.
      final runnerFile = File('${scratch.path}/runner.pids');
      final runner = await Process.start(dart, [
        'test/support/sleeper_main.dart',
        runnerFile.path,
        dart,
      ]);
      started.add(runner.pid);
      final pidFile = File('${scratch.path}/tethered.pids');
      final ran = ProcessTether.use(
        dart,
        (run) =>
            run(dart, ['test/support/sleeper_main.dart', pidFile.path, dart]),
        whileRunning: runner.pid,
      );
      for (var i = 0; i < 3000 && !pidFile.existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final pids = pidFile
          .readAsStringSync()
          .split(' ')
          .map(int.parse)
          .toList();
      started
        ..addAll(pids)
        ..addAll(runnerFile.readAsStringSync().split(' ').map(int.parse));
      expect(pids.map(_isRunning), [true, true], reason: 'both ran');

      // Its checks are seconds apart: alive through one, the control.
      await Future<void>.delayed(const Duration(seconds: 6));
      expect(pids.map(_isRunning), [true, true], reason: 'runner alive');

      expect(Process.killPid(runner.pid, ProcessSignal.sigkill), isTrue);
      await runner.exitCode;
      for (var i = 0; i < 150 && pids.any(_isRunning); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }

      expect(pids.map(_isRunning), [false, false]);
      expect((await ran).exitCode, isNot(0));
    }, timeout: const Timeout(Duration(minutes: 1)));
  });
}

// Whether a process with [pid] runs: asked of the OS, not of a handle.
bool _isRunning(int pid) {
  if (Platform.isWindows) {
    final listed =
        Process.runSync('tasklist', ['/FI', 'PID eq $pid', '/NH']).stdout
            as String;
    return RegExp('\\b$pid\\b').hasMatch(listed);
  }
  final state = Process.runSync('ps', ['-o', 'stat=', '-p', '$pid']);
  // A zombie has exited; only its parent has not read its status yet.
  return state.exitCode == 0 && !'${state.stdout}'.trim().startsWith('Z');
}

// The folders tethers make in the system temp folder.
Set<String> _tetherFolders() => {
  for (final entity in Directory.systemTemp.listSync())
    if (entity is Directory &&
        entity.path
            .split(Platform.pathSeparator)
            .last
            .startsWith(ProcessTether.folderPrefix))
      entity.path,
};
