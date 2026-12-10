import 'dart:io';

import 'package:portable_goldens/src/store/build_failure.dart';
import 'package:portable_goldens/src/store/completion_marker.dart';
import 'package:portable_goldens/src/store/exclusive_lock.dart';
import 'package:portable_goldens/src/store/failure_record.dart';
import 'package:portable_goldens/src/store/file_entries.dart';
import 'package:portable_goldens/src/store/last_use.dart';

/// One commit's baselines for one package, on this machine: a folder that
/// is complete or absent, never half there.
final class CommitBaselines {
  /// The baselines of [commit] for [unit], kept in [commitDir].
  const new(this.commitDir, this.commit, this.unit);

  /// `<root>/<key id>/<commit>`: every package's baselines of [commit].
  final Directory commitDir;

  /// The commit rendered.
  final String commit;

  /// The package rendered, as `PackageLocation.unit` names it.
  final String unit;

  /// The finished folder: `<commit>/<unit>`.
  Directory get dir => Directory('${commitDir.path}/$unit');

  /// The record of the last failed build: `<commit>/<unit>.failed`.
  File get failureRecord => File('${commitDir.path}/$unit.failed');

  FailureRecord get _failures => FailureRecord(failureRecord);

  static String? _outsideAnyRun() => null;

  File get _lockFile => File('${commitDir.path}/$unit.lock');

  String get _tempPrefix => '.$unit$_temp';

  static const _temp = '.tmp-';
  static const _failed = '.failed';
  static const _lock = '.lock';

  /// The unit an entry of a commit folder named [name] belongs to, or null
  /// when no build wrote it: the inverse of the names above.
  ///
  /// A unit's folder is `<unit>`, a temporary folder or checkout
  /// `.<unit>.tmp-<pid>-<time>[-checkout]`, and its files `<unit>.failed`
  /// and `<unit>.lock`. A unit is a package's folder, which may have a dot
  /// in it, so the suffix decides, not the first dot.
  static String? unitOf(String name, {required bool isDirectory}) {
    if (isDirectory) {
      if (!name.startsWith('.')) return name;
      final temp = name.lastIndexOf(_temp);
      return temp > 1 ? name.substring(1, temp) : null;
    }
    for (final suffix in const [_failed, _lock]) {
      if (name.endsWith(suffix) && name.length > suffix.length) {
        return name.substring(0, name.length - suffix.length);
      }
    }
    return null;
  }

  /// Everything of [unit] in [commitDir]: its folder, its records, and what
  /// builds killed before their cleanup left.
  List<FileSystemEntity> get entries => [
    for (final entity in entriesOf(commitDir))
      if (unitOf(nameOf(entity), isDirectory: entity is Directory) == unit)
        entity,
  ];

  /// When the baselines were last used: the marker's modification time,
  /// which [baseline] and a finished build set. Without a marker, the
  /// newest of [entries], such as the last failed build; null when there is
  /// nothing.
  DateTime? get lastUsed {
    if (modifiedAt(markerFile) case final used?) return used;
    DateTime? newest;
    for (final entity in entries) {
      if (modifiedAt(entity) case final time?
          when newest == null || time.isAfter(newest)) {
        newest = time;
      }
    }
    return newest;
  }

  /// Removes everything of [unit] here, holding its lock, and [commitDir]
  /// when nothing else is left in it. Returns false, removing nothing, when
  /// a build holds the lock.
  ///
  /// The lock file goes last, once it has been given back. Windows cannot
  /// delete a file that is open, so deleting it while held failed there
  /// with "being used by another process" and `prune` removed nothing (CI,
  /// 2026-11-25). When the delete fails because another build has opened
  /// the lock since, the file stays for that build, and the next `prune`
  /// takes it. On POSIX the delete can still remove a lock that a build has
  /// just taken. That build then holds a lock nobody else can see, so
  /// another may build beside it. That costs a duplicate build, never a
  /// wrong baseline, since each builds into its own temporary folder and
  /// renames it into place ([fill]). Throws [FileSystemException] when
  /// anything but the lock file cannot be removed.
  Future<bool> remove() async {
    if (!commitDir.existsSync()) return true;
    // The lock is skipped by name: a listing on Windows joins with `\` and
    // [_lockFile] with `/`, so comparing paths deleted the held lock there.
    final lock = nameOf(_lockFile);
    final removed = await ExclusiveLock(_lockFile).tryHold(() async {
      for (final entity in entries) {
        if (entity is! File || nameOf(entity) != lock) {
          entity.deleteSync(recursive: true);
        }
      }
    });
    if (!removed) return false;
    for (final emptied in [_lockFile, commitDir]) {
      try {
        emptied.deleteSync();
      } on FileSystemException {
        // The lock: another build opened it. The folder: another unit's
        // baselines, or that lock, are in it still.
      }
    }
    return true;
  }

  /// The marker of the finished build, or null when there is none.
  CompletionMarker? get marker => CompletionMarker.read(dir);

  /// Whether the baselines were built to the end.
  bool get isComplete => marker != null;

  /// The command that built them, for a message; null when not built.
  String? get command => marker?.command;

  /// The baseline of the package-relative [path], or null when there is
  /// none: only an image the marker lists, since anything else in the folder
  /// was not written by the build the marker records.
  ///
  /// Finding one records that the baselines are in use ([recordUse] on the
  /// marker), which keeps `prune` from removing them.
  File? baseline(String path) {
    if (!(marker?.files.contains(path) ?? false)) return null;
    final file = File('${dir.path}/$path');
    if (!file.existsSync()) return null;
    recordUse(markerFile);
    return file;
  }

  /// The marker's file, `<commit>/<unit>/.complete`, whose modification time
  /// is when the baselines were last used.
  File get markerFile => CompletionMarker.fileIn(dir);

  /// Fills the folder with what [build] writes into the temporary folder it
  /// is handed, then renames it into place.
  ///
  /// Two test processes, or two worktrees, can want the same baselines at
  /// once; `flutter test` runs test files in parallel processes, so this is
  /// the normal case, not a race in theory. Two things make it safe:
  ///
  /// - **A lock** on `<unit>.lock` ([ExclusiveLock]). The second process
  ///   waits, then finds the folder complete and builds nothing.
  /// - **Build, mark, then rename.** The images and the `.complete` marker
  ///   go into `.<unit>.tmp-<pid>-<time>` and that folder is renamed to
  ///   `<unit>`, one atomic step; a reader sees no folder or a complete one.
  ///   This holds even where the lock does not, such as a cache on a network
  ///   share.
  ///
  /// A build that failed is not run again, and its [BuildFailure] is
  /// rethrown, when it failed while this one waited for the lock, or in the
  /// same `flutter test` run, which [run] names
  /// ([RecordedFailure.answers]). [run] is asked only then; by default
  /// there is none, as in `prepare`, where every call tries again.
  ///
  /// With [replacingNarrowed], a folder a narrowed build finished
  /// ([CompletionMarker.narrowed]) counts as not there, and is replaced the
  /// same way: [build] is then the full build, asked for because a golden of
  /// the commit was not among what the narrowed one wrote.
  Future<void> fill(
    Future<Built> Function(Directory into) build, {
    bool replacingNarrowed = false,
    String? Function() run = _outsideAnyRun,
  }) async {
    bool done() => switch (marker) {
      null => false,
      final marker => !(replacingNarrowed && marker.narrowed),
    };
    if (done()) return;
    commitDir.createSync(recursive: true);
    final waitedFrom = DateTime.now();
    await ExclusiveLock(_lockFile).hold(() async {
      if (done()) return;
      if (_failures.read() case final recorded?
          when recorded.answers(since: waitedFrom, currentRun: run)) {
        throw recorded.failure;
      }
      _sweep();
      final temp = Directory(
        '${commitDir.path}/$_tempPrefix$pid-'
        '${DateTime.now().microsecondsSinceEpoch}',
      );
      try {
        temp.createSync(recursive: true);
        final Built built;
        try {
          built = await build(temp);
        } on BuildFailure catch (failure) {
          _failures.write(failure, run: run());
          rethrow;
        }
        CompletionMarker(
          commit: commit,
          unit: unit,
          command: built.command,
          files: built.files.toSet(),
          builtAt: DateTime.now(),
          narrowed: built.narrowed,
        ).writeTo(temp);
        _moveIntoPlace(temp, done);
        _failures.clear();
      } finally {
        if (temp.existsSync()) temp.deleteSync(recursive: true);
      }
    });
  }

  // Where the lock does not hold, another process may have finished first;
  // its folder is as good as this one and stays, as [done] says. A folder
  // without a marker is a build that stopped half way, and a narrowed one
  // that this build replaces is not [done]; either goes, so the rename can
  // take its name.
  void _moveIntoPlace(Directory temp, bool Function() done) {
    if (done()) return;
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    try {
      temp.renameSync(dir.path);
    } on FileSystemException {
      if (!done()) rethrow;
    }
  }

  // Deletes what builds of [unit] left in [commitDir] when they were killed
  // before their own cleanup: `.<unit>.tmp-*`, the temporary folder and the
  // checkout beside it. Called under the lock, so none of them is a build
  // still running here.
  //
  // Retracted: this said a build orphaned by a killed test process "may
  // still be running in one, and fails, which nothing is waiting for". It
  // did not fail: a `flutter test` whose checkout this deleted hung in the
  // deleted folder for seven days (#10). A build's processes now run under a
  // ProcessTether, which stops them when the test process dies, so none is
  // left running here to delete the folder from under.
  void _sweep() {
    for (final entity in entries) {
      if (entity is Directory && nameOf(entity).startsWith(_tempPrefix)) {
        try {
          entity.deleteSync(recursive: true);
        } on FileSystemException {
          // Another sweep got there first.
        }
      }
    }
  }
}
