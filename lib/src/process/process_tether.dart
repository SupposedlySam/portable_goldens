import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:portable_goldens/src/process/process_runner.dart';

/// Runs processes that cannot outlive the process that started them.
///
/// A baseline build runs `flutter test` as a child of a test process, and a
/// test process can be killed mid-build: by a runner that gives up on it, an
/// agent stopping a run, a CI timeout. An ordinary child is left running, its
/// parent is init, and nobody waits for it. One was found on 2026-12-08 after
/// seven days (#10): a later build had swept its checkout away as a killed
/// build's leftovers, and the orphan hung in the deleted folder instead of
/// failing.
///
/// So each process runs under a watchdog, a small Dart program run by the
/// SDK's own `dart`. It passes the process's output and exit code through,
/// and it reads its stdin, which this process holds open and never writes.
/// However this process ends, a SIGKILL included, the OS closes that pipe;
/// the watchdog reads its end and stops the process with every process under
/// it. A grandchild matters: a setup step is a shell, and `flutter test` has
/// a frontend server and a `flutter_tester` of its own.
///
/// The process that starts a build is not always the one that dies. When
/// `flutter test` itself is killed, its `flutter_tester` processes outlive
/// it, and a build under one of them kept running (measured on 2026-12-10,
/// with `project_management/repro10.sh` in mode `tool`). So a tether can
/// also be given the pid of a process to run only while: the watchdog reads
/// its start time once and checks every [_pollSeconds] seconds that a
/// process with that pid and start time is still there, and stops its
/// process when it is not. Checking the pid alone would be fooled by a
/// reused one. On Windows, which has no `ps`, it checks the pid alone.
///
/// Rejected: a shell wrapper on POSIX and a PowerShell one on Windows. That
/// is two programs, and the second quotes arguments in a way of its own,
/// which has mangled this package's commands on Windows before (see
/// `Shell.windows`). The watchdog is one program on every OS, and the
/// arguments reach the process through Dart's own `Process.start`, as they
/// did before. Its start costs about 0.2 s, against minutes for a build's
/// processes (measured at a load average of 80).
///
/// Not covered: a watchdog killed on its own by SIGKILL, which leaves its
/// process running; on POSIX, a process that has left the tree, by `setsid`
/// or daemonizing; and on a system whose `ps` lacks `-A -o pid= -o ppid=`,
/// such as BusyBox, the processes under the first one.
final class ProcessTether {
  new _(this._dart, this._watchdog, this._whileRunning);

  /// The name the temporary folder of each [use] starts with.
  static const folderPrefix = 'portable_goldens_tether';

  /// Runs [body] with a [ProcessRunner] whose processes run under a
  /// watchdog, started with [dart]: the SDK's `dart` executable.
  ///
  /// The watchdog is written into a temporary folder that is removed when
  /// [body] ends. A process killed before then leaves that folder, a few
  /// kilobytes in the system temp folder, as the hooks folder of a
  /// `ThrowawayCheckout` is left.
  ///
  /// With [whileRunning], the processes are also stopped once the process
  /// with that pid has ended, though this one has not.
  static Future<T> use<T>(
    String dart,
    Future<T> Function(ProcessRunner run) body, {
    int? whileRunning,
  }) async {
    final folder = Directory.systemTemp.createTempSync(folderPrefix);
    try {
      final watchdog = File(
        '${folder.path}${Platform.pathSeparator}watchdog.dart',
      )..writeAsStringSync(_watchdogSource);
      return await body(ProcessTether._(dart, watchdog.path, whileRunning).run);
    } finally {
      folder.deleteSync(recursive: true);
    }
  }

  final String _dart;
  final String _watchdog;
  final int? _whileRunning;

  /// Runs [executable] as `Process.run` does, under the watchdog.
  ///
  /// The result's stdout, stderr and exit code are the process's, and an
  /// executable that cannot be started throws [ProcessException], as with
  /// `Process.run`. Two differences: the result's pid is the watchdog's, and
  /// a process killed by a signal exits 128 plus the signal's number, as a
  /// shell reports it, where `Process.run` gives the signal's negated number.
  Future<ProcessResult> run(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String>? environment,
    bool includeParentEnvironment = true,
    Encoding? stdoutEncoding = systemEncoding,
  }) async {
    final watchdog = await Process.start(
      _dart,
      // `dart <file>` prints nothing of its own (measured), so the output is
      // the process's alone. `--suppress-analytics` is refused there.
      [_watchdog, '${_whileRunning ?? '-'}', executable, ...arguments],
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: includeParentEnvironment,
    );
    // Never written, and closed only once the watchdog is done: its end of
    // the pipe closing early is what tells the watchdog this process died.
    final hold = watchdog.stdin;
    final out = _collect(watchdog.stdout);
    final err = _collect(watchdog.stderr);
    final code = await watchdog.exitCode;
    hold.close().ignore();
    final stderrText = systemEncoding.decode(await err);
    if (code == _unstartableExit && stderrText.startsWith(_unstartableMark)) {
      final [errorCode, ...message] = stderrText
          .substring(_unstartableMark.length)
          .split('\n');
      throw ProcessException(
        executable,
        arguments,
        message.join('\n'),
        int.tryParse(errorCode) ?? 0,
      );
    }
    final stdoutBytes = await out;
    return ProcessResult(
      watchdog.pid,
      code,
      stdoutEncoding == null ? stdoutBytes : stdoutEncoding.decode(stdoutBytes),
      stderrText,
    );
  }

  static Future<Uint8List> _collect(Stream<List<int>> stream) async {
    final bytes = BytesBuilder(copy: false);
    await stream.forEach(bytes.add);
    return bytes.takeBytes();
  }

  // What the watchdog exits with, after [_unstartableMark], the error code and
  // the message on stderr, when it could not start the process.
  static const _unstartableExit = 250;
  static const _unstartableMark = 'portable_goldens watchdog: unstartable ';

  // How often the watchdog checks the process it runs only while.
  static const _pollSeconds = 5;

  // The watchdog. Self-contained, `dart:` libraries only: it runs where no
  // package configuration may exist yet, such as a checkout before its
  // `pub get`.
  static const _watchdogSource =
      '''
// The watchdog of portable_goldens' ProcessTether
// (lib/src/process/process_tether.dart), which says why it exists.
//
//   dart watchdog.dart <pid|-> <executable> <argument>...
//
// Runs the executable, passes its output and exit code through, and stops it
// and every process under it when this program's stdin closes, or when the
// process with <pid>, if one is given, has ended.
import 'dart:async';
import 'dart:io';

Future<void> main(List<String> args) async {
  final [whileRunning, executable, ...arguments] = args;
  final Process child;
  try {
    child = await Process.start(executable, arguments);
  } on ProcessException catch (e) {
    stderr.write('$_unstartableMark\${e.errorCode}\\n\${e.message}');
    await stderr.flush();
    exit($_unstartableExit);
  }

  var stopping = false;
  Future<void> stop() async {
    if (stopping) return;
    stopping = true;
    final tree = await _tree(child.pid);
    _signal(tree, ProcessSignal.sigterm);
    // `flutter test` stops its own children on SIGTERM (measured); what
    // ignores it is killed.
    await child.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _signal(tree, ProcessSignal.sigkill);
        return -1;
      },
    );
    exit(143);
  }

  // The parent holds stdin open and never writes it: its end closes only
  // when the parent dies, however it dies.
  stdin.listen((_) {}, onDone: stop, onError: (Object _) => stop());
  if (!Platform.isWindows) {
    for (final signal in [ProcessSignal.sigterm, ProcessSignal.sighup]) {
      signal.watch().listen((_) => stop());
    }
  }

  if (int.tryParse(whileRunning) case final pid?) {
    final started = await _startOf(pid);
    // Unreadable, as without `ps`: nothing to compare, so no checks.
    if (started == '') {
      stop();
    } else if (started != null) {
      Timer.periodic(const Duration(seconds: $_pollSeconds), (_) async {
        if (await _startOf(pid) != started) stop();
      });
    }
  }

  // A write that fails means the parent is gone, too.
  void Function(List<int>) into(IOSink sink) => (data) {
    try {
      sink.add(data);
    } on Object {
      stop();
    }
  };
  stdout.done.catchError((Object _) => stop());
  stderr.done.catchError((Object _) => stop());
  final piped = [
    child.stdout.listen(into(stdout)).asFuture<void>(),
    child.stderr.listen(into(stderr)).asFuture<void>(),
  ];

  final code = await child.exitCode;
  await Future.wait(piped);
  if (stopping) return;
  try {
    await stdout.flush();
    await stderr.flush();
  } on Object {
    // The parent stopped reading; nobody is left to tell.
  }
  exit(code < 0 ? 128 - code : code);
}

// [root] and every process under it, parents first. Windows' taskkill finds
// them itself; elsewhere, `ps`. Only [root] when `ps` cannot say.
Future<List<int>> _tree(int root) async {
  if (Platform.isWindows) return [root];
  final children = <int, List<int>>{};
  try {
    final listed = await Process.run('ps', ['-A', '-o', 'pid=', '-o', 'ppid=']);
    for (final line in '\${listed.stdout}'.split('\\n')) {
      final fields = line.trim().split(RegExp(r'\\s+'));
      if (fields.length != 2) continue;
      final [pid, parent] = fields.map(int.tryParse).toList();
      if (pid != null && parent != null) {
        (children[parent] ??= []).add(pid);
      }
    }
  } on ProcessException {
    // No `ps`: the root alone.
  }
  final tree = [root];
  for (var i = 0; i < tree.length; i++) {
    tree.addAll(children[tree[i]] ?? const []);
  }
  return tree;
}

// When the process with [pid] started, as `ps` says it; on Windows, its pid
// when it runs. Empty when no such process runs, null when nobody can say.
Future<String?> _startOf(int pid) async {
  try {
    if (Platform.isWindows) {
      final listed = await Process.run(
        'tasklist', ['/FI', 'PID eq \$pid', '/NH', '/FO', 'CSV'],
      );
      if (listed.exitCode != 0) return null;
      return '\${listed.stdout}'.contains('"\$pid"') ? '\$pid' : '';
    }
    final listed = await Process.run('ps', ['-o', 'lstart=', '-p', '\$pid']);
    // `ps -p` exits 1 when no process has the pid.
    return listed.exitCode == 0 ? '\${listed.stdout}'.trim() : '';
  } on ProcessException {
    return null;
  }
}

void _signal(List<int> tree, ProcessSignal signal) {
  if (Platform.isWindows) {
    Process.runSync('taskkill', ['/pid', '\${tree.first}', '/t', '/f']);
    return;
  }
  for (final pid in tree) {
    Process.killPid(pid, signal);
  }
}
''';
}
