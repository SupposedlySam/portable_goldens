import 'dart:convert';
import 'dart:io';

import 'package:portable_goldens/src/store/build_failure.dart';

/// The record of the last build of one commit's baselines that failed,
/// `<commit>/<unit>.failed`: the failure, and the `flutter test` run it
/// failed in.
final class FailureRecord {
  /// The record kept in [file].
  const new(this.file);

  /// `<commit>/<unit>.failed`.
  final File file;

  /// Records [failure], which the test run [run] names saw; [run] is null
  /// outside one, such as in `prepare`, and where the OS would not say.
  ///
  /// Written and read under the build's lock, so not atomically: a temporary
  /// file beside it, left by a process killed mid-write, would be one that
  /// `prune` cannot tell the unit of (`CommitBaselines.unitOf`).
  void write(BuildFailure failure, {String? run}) =>
      file.writeAsStringSync(jsonEncode({...failure.toJson(), _run: ?run}));

  /// The failure recorded, or null when there is none. A record that cannot
  /// be read counts as none, so the build runs again.
  RecordedFailure? read() {
    try {
      final at = file.lastModifiedSync();
      if (jsonDecode(file.readAsStringSync())
          case final Map<String, Object?> json) {
        return RecordedFailure(
          BuildFailure.fromJson(json),
          at: at,
          run: switch (json[_run]) {
            final String run => run,
            _ => null,
          },
        );
      }
    } on FileSystemException {
      // None, or removed while read.
    } on FormatException {
      // Not a record, such as one an older version wrote half of.
    }
    return null;
  }

  /// Removes the record, as a build that finished does.
  void clear() {
    if (file.existsSync()) file.deleteSync();
  }

  static const _run = 'run';
}

/// A failed build, as its [FailureRecord] has it.
final class RecordedFailure {
  /// [failure], recorded [at], in the test run [run] names.
  const new(this.failure, {required this.at, this.run});

  /// What failed, with its command and output.
  final BuildFailure failure;

  /// When it was recorded.
  final DateTime at;

  /// The `flutter test` run it failed in, or null when it failed outside
  /// one, or the OS would not say which.
  final String? run;

  /// Whether this failure answers a build about to start, so that the build
  /// is not run again: it was recorded after [since], while the caller
  /// waited for the lock, or in the same `flutter test` run as the caller,
  /// whose run [currentRun] names.
  ///
  /// The second is why a failed build fails every later test file of the
  /// run at once (#8). `flutter test` runs each test file in a process of
  /// its own, so a later file starts after the record and, by [since] alone,
  /// built the commit again: for minutes each, one after another under the
  /// lock, while the files waiting behind them hit the test timeout. A new
  /// run, or `prepare`, has another run or none, and builds again, so a
  /// passing failure, such as an offline `pub get`, does not stick.
  ///
  /// [currentRun] is asked only when the time does not decide, since on
  /// Windows the asking starts PowerShell.
  bool answers({
    required DateTime since,
    required String? Function() currentRun,
  }) {
    if (at.isAfter(since)) return true;
    final run = this.run;
    return run != null && run == currentRun();
  }
}
