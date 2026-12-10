import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:portable_goldens/src/build/setup_steps.dart';
import 'package:portable_goldens/src/compare/notices.dart';
import 'package:portable_goldens/src/git/committed_file.dart';
import 'package:portable_goldens/src/git/path_style.dart';
import 'package:portable_goldens/src/git/sha.dart';
import 'package:portable_goldens/src/process/test_run.dart';
import 'package:portable_goldens/src/report/golden_report.dart';
import 'package:portable_goldens/src/report/report_entry.dart';
import 'package:portable_goldens/src/session/fallback_reason.dart';
import 'package:portable_goldens/src/session/golden_baseline.dart';
import 'package:portable_goldens/src/session/machine_goldens.dart';
import 'package:portable_goldens/src/store/build_failure.dart';

/// The environment variable that makes a fallback fail: set to `1`, a
/// golden whose baseline falls back to the committed image fails, naming
/// why, and a comparator that cannot be installed throws.
///
/// For CI, where a fallback is nearly always a setup mistake (a shallow
/// checkout, a missing SDK), and the run would otherwise look as if it had
/// checked machine baselines. The build's own run is exempt: comparing with
/// the committed images there is the design.
const requireEnvironmentVariable = 'PORTABLE_GOLDENS_REQUIRE_MACHINE_BASELINES';

/// What a report entry names as the comparator that decided a golden, when
/// it was this one.
const portableGoldensDecider = 'portable_goldens';

/// Compares each golden exactly against this machine's baseline: the image
/// the commit that last changed the golden renders on this machine.
///
/// Install it from `test/flutter_test_config.dart`:
///
/// ```dart
/// Future<void> testExecutable(FutureOr<void> Function() testMain) async {
///   PortableGoldenComparator.install();
///   await testMain();
/// }
/// ```
///
/// The pixel comparison is `GoldenFileComparator.compareLists`, which passes
/// only when every pixel is equal: there is no tolerance. `--update-goldens`
/// writes the committed pngs, as `LocalFileComparator` does.
final class PortableGoldenComparator extends LocalFileComparator {
  /// A comparator for the test file at [testFile], resolving baselines with
  /// [goldens] and recording outcomes in [report].
  ///
  /// With [fallbacksTo], a golden whose baseline falls back to the committed
  /// image is compared by that comparator, and `--update-goldens` writes
  /// through it.
  new(
    super.testFile, {
    required this.goldens,
    required this.report,
    this.fallbacksTo,
  });

  /// Replaces the `LocalFileComparator` `flutter test` installed for this
  /// test file with one that compares against machine baselines.
  ///
  /// [packageDir] is the package under test, by default the current folder,
  /// which `flutter test` sets to the package's root. Every test file in the
  /// process shares one [MachineGoldens], so git is asked once.
  ///
  /// With [delegateFallbacks], a `LocalFileComparator` subclass in place
  /// (a project's own, with a tolerance, say) is wrapped rather than left
  /// alone: machine baselines decide wherever they apply, and every golden
  /// that falls back to the committed image goes to that comparator, as
  /// does `--update-goldens`. A plain `LocalFileComparator` is replaced
  /// either way.
  ///
  /// Installing again is a no-op. Any other comparator in place (another
  /// package's, a subclass without [delegateFallbacks], or one a test set)
  /// is left alone, and goldens compare with it, not with machine
  /// baselines: by default that is said once on stderr, since a suite that
  /// installs another comparator per test must still run; with [strict], or
  /// [requireEnvironmentVariable] set to `1`, it throws a [StateError], for
  /// a project that wants every golden machine-checked.
  ///
  /// [environment] is for tests; by default, this process's.
  static void install({
    String? packageDir,
    bool strict = false,
    bool delegateFallbacks = false,
    @visibleForTesting Map<String, String>? environment,
  }) {
    final env = environment ?? Platform.environment;
    switch (goldenFileComparator) {
      case PortableGoldenComparator():
        return;
      case final LocalFileComparator local
          when local.runtimeType == LocalFileComparator || delegateFallbacks:
        final dir = packageDir ?? Directory.current.path;
        final goldens = _shared[dir] ??= MachineGoldens(
          packageDir: dir,
          environment: env,
          run: currentRun,
          runner: currentRunner,
        );
        goldenFileComparator = PortableGoldenComparator(
          local.basedir.resolve('portable_goldens.dart'),
          goldens: goldens,
          report: GoldenReport(dir),
          // A plain one compares as this does without it.
          fallbacksTo: local.runtimeType == LocalFileComparator ? null : local,
        );
      case final other:
        final wrappable = other is LocalFileComparator
            ? ' `install(delegateFallbacks: true)` wraps it instead.'
            : '';
        final message =
            'not installed: goldenFileComparator is a ${other.runtimeType}, '
            'not the LocalFileComparator flutter test sets, so goldens '
            'compare with it and not with machine baselines.$wrappable';
        if (strict || _required(env)) {
          throw StateError('portable_goldens: $message');
        }
        Notices.process.once(message);
    }
  }

  static final _shared = <String, MachineGoldens>{};

  static bool _required(Map<String, String> environment) =>
      environment[requireEnvironmentVariable] == '1';

  /// Resolves each golden's baseline.
  final MachineGoldens goldens;

  /// Where outcomes are recorded for the `report` command.
  final GoldenReport report;

  /// The comparator a golden that falls back to the committed image goes
  /// to, and `--update-goldens` writes through; null when this compares
  /// those itself.
  final LocalFileComparator? fallbacksTo;

  @override
  Future<void> update(Uri golden, Uint8List imageBytes) =>
      fallbacksTo?.update(golden, imageBytes) ??
      super.update(golden, imageBytes);

  @override
  Uri getTestUri(Uri key, int? version) =>
      fallbacksTo?.getTestUri(key, version) ?? super.getTestUri(key, version);

  @override
  Future<bool> compare(Uint8List imageBytes, Uri golden) async {
    final path = _goldenPath(golden);
    final GoldenBaseline baseline;
    try {
      baseline = await goldens.baselineFor(path);
    } on BuildFailure catch (failure) {
      // Never a pass: a golden that could not be checked is not a match.
      throw FlutterError('Golden "$golden": $failure');
    } on SetupConfigError catch (error) {
      // Nor is one whose build would have skipped a step it was told to run.
      throw FlutterError('Golden "$golden": $error');
    }
    final inPackage = _inPackage(path);
    if (baseline case CommittedBaseline(:final reason)) {
      _requireMachineBaseline(golden, inPackage, reason);
      if (fallbacksTo case final other?) {
        return await _delegate(
          other,
          imageBytes,
          golden,
          path,
          inPackage,
          reason,
        );
      }
    }
    final (
      List<int> expected,
      String against,
      String? hint,
    ) = switch (baseline) {
      CommittedBaseline(:final reason) => (
        await _committed(golden, reason),
        _committedAgainst(reason),
        null,
      ),
      WorkingTreeBaseline() => (
        await getGoldenBytes(golden),
        'the png in the working tree, which differs from HEAD',
        null,
      ),
      MachineBaseline(:final file, :final commit, :final keyId) => (
        await file.readAsBytes(),
        "this machine's baseline, rendered from commit "
            '${shortSha(commit)} (machine $keyId): ${file.path}',
        _verifyHint(commit),
      ),
    };
    final fallback = switch (baseline) {
      CommittedBaseline(:final reason) => reason,
      _ => null,
    };
    // A checkout without Git LFS has the pointer where the png should be. It
    // is no image, so it is said, not compared: a compare would fail as if
    // the pixels differed, and `--update-goldens` would replace the pointer.
    if (LfsPointer.parse(expected) case final pointer?) {
      throw FlutterError(
        'Golden "$golden": $against is unknown here, because ${pointer.why}.',
      );
    }
    final result = await GoldenFileComparator.compareLists(
      imageBytes,
      expected,
    );
    if (!result.passed) {
      // Every kind of baseline records its failure, so `report` lists a
      // golden that failed against the committed image too.
      final error = await generateFailureOutput(result, golden, basedir);
      final diffs = _failureFiles(result, golden, '');
      result.dispose();
      _recordFailure(
        inPackage,
        against,
        diffs,
        fallback: fallback,
        decidedBy: portableGoldensDecider,
      );
      throw FlutterError(
        [error, 'Compared exactly against $against', ?hint].join('\n'),
      );
    }
    result.dispose();
    await _passed(
      imageBytes,
      golden,
      path,
      inPackage,
      fallback: fallback,
      against: against,
      decidedBy: portableGoldensDecider,
    );
    return true;
  }

  // With [requireEnvironmentVariable] set, a fallback is a failure, except
  // inside a build, where comparing with the committed images is the design.
  void _requireMachineBaseline(
    Uri golden,
    String inPackage,
    FallbackReason reason,
  ) {
    if (reason == SessionFallback.buildingBaselines) return;
    if (!_required(goldens.environment)) return;
    final against = _committedAgainst(reason);
    _recordFailure(
      inPackage,
      against,
      const [],
      fallback: reason,
      decidedBy: portableGoldensDecider,
    );
    throw FlutterError(
      'Golden "$golden": machine baselines are required here '
      '($requireEnvironmentVariable=1), and this golden would compare with '
      '$against [${reason.code}].',
    );
  }

  // A fallback, compared by [other]: its verdict stands, and is recorded
  // with its name, so the report says which comparator decided.
  Future<bool> _delegate(
    LocalFileComparator other,
    Uint8List imageBytes,
    Uri golden,
    String path,
    String inPackage,
    FallbackReason reason,
  ) async {
    final decidedBy = '${other.runtimeType}';
    final against = _committedAgainst(reason);
    if (reason != SessionFallback.buildingBaselines) {
      Notices.process.once(
        'comparing with the committed images through $decidedBy, because '
        '$reason.',
      );
    }
    final bool passed;
    try {
      passed = await other.compare(imageBytes, golden);
    } on Object {
      _recordFailure(
        inPackage,
        against,
        const [],
        fallback: reason,
        decidedBy: decidedBy,
      );
      rethrow;
    }
    if (!passed) {
      _recordFailure(
        inPackage,
        against,
        const [],
        fallback: reason,
        decidedBy: decidedBy,
      );
      return false;
    }
    await _passed(
      imageBytes,
      golden,
      path,
      inPackage,
      fallback: reason,
      against: against,
      decidedBy: decidedBy,
    );
    return true;
  }

  static String _committedAgainst(FallbackReason reason) =>
      'the committed image, because $reason';

  void _recordFailure(
    String inPackage,
    String against,
    List<String> diffs, {
    required FallbackReason? fallback,
    required String decidedBy,
  }) => report.record(
    ReportEntry(
      golden: inPackage,
      outcome: GoldenOutcome.failed,
      baseline: against,
      diffs: diffs,
      at: DateTime.now(),
      fallback: fallback?.code,
      decidedBy: decidedBy,
    ),
  );

  // A build's own run compares with the committed images by design, so it
  // says nothing; any other reason is news, said once per process.
  Future<List<int>> _committed(Uri golden, FallbackReason reason) {
    if (reason != SessionFallback.buildingBaselines) {
      Notices.process.once(
        'comparing with the committed images, because $reason.',
      );
    }
    return getGoldenBytes(golden);
  }

  /// A golden that passed is listed when this branch changed it, with its
  /// diff against what it was before the branch: information for a review,
  /// never a verdict, since the compare that decides the test already ran.
  /// One that passed against the committed image, because of [fallback], is
  /// listed as having fallen back. Any other is forgotten.
  Future<void> _passed(
    Uint8List imageBytes,
    Uri golden,
    String path,
    String inPackage, {
    required FallbackReason? fallback,
    required String against,
    required String decidedBy,
  }) async {
    final change = await goldens.branchChange(path);
    if (change == null) {
      // Inside a build the report is the throwaway checkout's, and
      // comparing with the committed images is the design, not news.
      if (fallback == null || fallback == SessionFallback.buildingBaselines) {
        report.clear(inPackage);
      } else {
        report.record(
          ReportEntry(
            golden: inPackage,
            outcome: GoldenOutcome.fellBack,
            baseline: against,
            diffs: const [],
            at: DateTime.now(),
            fallback: fallback.code,
            decidedBy: decidedBy,
          ),
        );
      }
      return;
    }
    final diffs = <String>[];
    final before = change.image;
    if (before != null) {
      final result = await GoldenFileComparator.compareLists(
        imageBytes,
        before,
      );
      if (!result.passed) {
        await generateFailureOutput(result, golden, basedir, key: 'branch');
        diffs.addAll(_failureFiles(result, golden, 'branch'));
      }
      result.dispose();
    }
    report.record(
      ReportEntry(
        golden: inPackage,
        outcome: GoldenOutcome.changed,
        baseline:
            'changed by this branch since ${shortSha(change.base)}; '
            'compared with ${change.was}',
        diffs: diffs,
        at: DateTime.now(),
        fallback: fallback?.code,
        decidedBy: decidedBy,
      ),
    );
  }

  // A failure against a commit's own render on the machine that committed
  // the png usually means the png was committed ahead of its code, which
  // `verify` checks for directly.
  static String _verifyHint(String commit) =>
      'If the png was committed from this machine, '
      '`dart run portable_goldens:verify` checks whether ${shortSha(commit)} '
      'can draw it.';

  String _goldenPath(Uri golden) =>
      File.fromUri(basedir.resolveUri(Uri(path: golden.path))).path;

  // The golden as the report names it: relative to the package when it is
  // inside, with `/` between segments on every OS.
  String _inPackage(String path) {
    final style = PathStyle.current;
    return switch (style.relative(goldens.packageDir, path)) {
      final relative? when relative.isNotEmpty => relative,
      _ => style.portable(path),
    };
  }

  List<String> _failureFiles(
    ComparisonResult result,
    Uri golden,
    String key,
  ) => [
    for (final name in result.diffs?.keys ?? const <String>[])
      getFailureFile(key.isEmpty ? name : '${name}_$key', golden, basedir).path,
  ];
}
