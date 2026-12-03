import 'dart:io';

import 'package:portable_goldens/src/build/baseline_builder.dart';
import 'package:portable_goldens/src/build/build_config.dart';
import 'package:portable_goldens/src/build/checkout_unavailable.dart';
import 'package:portable_goldens/src/git/committed_file.dart';
import 'package:portable_goldens/src/git/git_repo.dart';
import 'package:portable_goldens/src/git/golden_paths.dart';
import 'package:portable_goldens/src/git/restore.dart';
import 'package:portable_goldens/src/git/sha.dart';
import 'package:portable_goldens/src/session/branch_change.dart';
import 'package:portable_goldens/src/session/fallback_reason.dart';
import 'package:portable_goldens/src/session/golden_baseline.dart';
import 'package:portable_goldens/src/store/baseline_store.dart';
import 'package:portable_goldens/src/store/build_failure.dart';

/// What one test process knows about one package's goldens, once it has
/// looked: either machine baselines apply ([ActiveSession]) or they do not,
/// for a reason ([FallbackSession]). `MachineGoldens` opens one and hands
/// every question to it, so no question asks which kind it has.
sealed class GoldensSession {
  const new();

  /// The baseline of the golden at [path] (absolute, or relative to the
  /// package).
  Future<GoldenBaseline> baselineFor(String path);

  /// The baseline of the golden at [path] as HEAD has it: [baselineFor],
  /// except that a png the working tree changed since HEAD is still the
  /// render of the commit that last changed it, never the working tree.
  Future<GoldenBaseline> baselineAtHead(String path);

  /// The goldens matching [paths] whose baselines are missing here, by
  /// the commit that last changed each; package-relative.
  Future<Map<String, List<String>>> missing(GoldenPaths paths);

  /// How this branch changed the golden at [path], or null.
  Future<BranchChange?> branchChange(String path);

  /// Builds [commit]'s baselines, once, with [goldens] (package-relative)
  /// among them if the commit's tests draw them.
  ///
  /// A build is narrowed to the test files near the goldens the commit
  /// changed; when it lacks one of [goldens], it runs again on every file,
  /// since a test elsewhere may draw it.
  Future<void> build(String commit, {Iterable<String> goldens});

  /// The tracked goldens matching [paths], package-relative.
  Future<List<String>> goldens(GoldenPaths paths);

  /// The golden at [path] (absolute, or relative to the package) as
  /// [commit] has it, or null when it has none.
  Future<CommittedFile?> committedImage(String commit, String path);

  /// The goldens matching [paths] this branch changed, relative to the
  /// package, sorted.
  Future<List<String>> changedByBranch(GoldenPaths paths);

  /// How the png at [path] (absolute, or relative to the package) as HEAD
  /// has it restores an older commit's bytes, or null when it does not.
  Future<Restore?> restoreOf(String path);

  /// This machine's render of the golden at [path] (absolute, or relative
  /// to the package) at [commit], building it when it is missing; null when
  /// machine baselines are not used, or the golden is not in the package.
  ///
  /// Throws [BuildFailure] when the build failed, or ran and did not render
  /// this golden, and [CheckoutUnavailable] when [commit] cannot be checked
  /// out.
  Future<File?> renderOf(String commit, String path);

  /// The commit this branch is measured from, or null.
  String? get base;

  /// The folder this machine's baselines are in, or null.
  Directory? get machineDir;

  /// Why machine baselines are not used, or null when they are.
  SessionFallback? get fallbackReason;
}

/// Machine baselines do not apply: every golden is compared with its
/// committed image, and there is nothing to build or report.
final class FallbackSession extends GoldensSession {
  /// Machine baselines do not apply, for [reason].
  const new(this.reason);

  /// Why.
  final SessionFallback reason;

  @override
  Future<GoldenBaseline> baselineFor(String path) async =>
      CommittedBaseline(reason);

  @override
  Future<GoldenBaseline> baselineAtHead(String path) async =>
      CommittedBaseline(reason);

  @override
  Future<Map<String, List<String>>> missing(GoldenPaths paths) async =>
      const {};

  @override
  Future<BranchChange?> branchChange(String path) async => null;

  @override
  Future<void> build(
    String commit, {
    Iterable<String> goldens = const [],
  }) async {}

  @override
  Future<List<String>> goldens(GoldenPaths paths) async => const [];

  @override
  Future<CommittedFile?> committedImage(String commit, String path) async =>
      null;

  @override
  Future<List<String>> changedByBranch(GoldenPaths paths) async => const [];

  @override
  Future<Restore?> restoreOf(String path) async => null;

  @override
  Future<File?> renderOf(String commit, String path) async => null;

  @override
  String? get base => null;

  @override
  Directory? get machineDir => null;

  @override
  SessionFallback get fallbackReason => reason;
}

/// Machine baselines apply: a package in a full clone, on a machine whose
/// key is known.
final class ActiveSession extends GoldensSession {
  /// The session of [repo]'s package, measured from [base].
  new({
    required this.repo,
    required this.store,
    required this.builder,
    required this.base,
    required this.changed,
    required this.dirty,
    String? Function()? run,
  }) : _readRun = run;

  /// The repository the package is in.
  final GitRepo repo;

  /// This machine's baselines.
  final BaselineStore store;

  /// What renders a commit's baselines.
  final BaselineBuilder builder;

  @override
  final String base;

  /// The repo-relative paths this branch changed since [base], uncommitted
  /// changes included.
  final Set<String> changed;

  /// The repo-relative paths that differ from HEAD.
  final Set<String> dirty;

  final _fills = <String, Future<void>>{};
  final _fullFills = <String, Future<void>>{};

  // The `flutter test` run this process is in, asked once and only when a
  // build failed or had failed; null outside one. A build that failed in
  // this run is not tried again in it ([CommitBaselines.fill]).
  final String? Function()? _readRun;
  late final String? _run = _readRun?.call();

  // The package's folder in the cache, apart from baselines built with
  // other setup steps or test markers.
  String get _unit => builder.config.unitOf(repo.location.unit);

  @override
  Directory get machineDir => store.machineDir;

  @override
  SessionFallback? get fallbackReason => null;

  /// Throws [BuildFailure] when the baseline had to be built and the build
  /// failed, or ran and did not render this golden.
  @override
  Future<GoldenBaseline> baselineFor(String path) =>
      _baseline(path, workingTree: true);

  /// Throws [BuildFailure] as [baselineFor] does.
  @override
  Future<GoldenBaseline> baselineAtHead(String path) =>
      _baseline(path, workingTree: false);

  // [workingTree]: whether a png that differs from HEAD is its own baseline.
  Future<GoldenBaseline> _baseline(
    String path, {
    required bool workingTree,
  }) async {
    final relative = repo.location.repoPathOf(path);
    if (relative == null) {
      return const CommittedBaseline(GoldenFallback.outsideRepository);
    }
    final inPackage = repo.location.packagePath(relative);
    if (inPackage == null) {
      return const CommittedBaseline(GoldenFallback.outsidePackage);
    }
    if (workingTree && dirty.contains(relative)) {
      return const WorkingTreeBaseline();
    }
    final commit = await repo.lastCommitOf(relative);
    if (commit == null) {
      return const CommittedBaseline(GoldenFallback.uncommitted);
    }
    try {
      return MachineBaseline(
        await _render(commit, inPackage),
        commit,
        store.key.id,
      );
    } on CheckoutUnavailable catch (unavailable) {
      return CommittedBaseline(CheckoutFailed(unavailable));
    }
  }

  @override
  Future<File?> renderOf(String commit, String path) async {
    final relative = repo.location.repoPathOf(path);
    final inPackage = relative == null
        ? null
        : repo.location.packagePath(relative);
    return inPackage == null ? null : await _render(commit, inPackage);
  }

  // This machine's render of [inPackage] at [commit], built when missing.
  Future<File> _render(String commit, String inPackage) async {
    await build(commit, goldens: [inPackage]);
    final baselines = store.at(commit, _unit);
    if (baselines.baseline(inPackage) case final file?) return file;
    throw BuildFailure(
      commit: commit,
      command: baselines.command ?? '(not recorded)',
      message:
          'its golden tests ran on this machine and did not write '
          '$inPackage. A build runs the test files whose source contains '
          '${builder.config.markers.map((m) => '"$m"').join(' or ')}. If '
          'the test that draws it calls a wrapper instead, such as '
          "alchemist's goldenTest, list the wrapper's name under "
          '`$configKey: ${BuildConfig.goldenTestMarkersKey}:` in '
          'pubspec.yaml.',
    );
  }

  /// A png that differs from HEAD is left out, since the working tree is its
  /// baseline. A golden this branch changed also needs the commit it was
  /// last changed in before the branch, for the report's diff.
  @override
  Future<Map<String, List<String>>> missing(GoldenPaths paths) async {
    final byCommit = <String, List<String>>{};
    Future<void> need(String golden, String inPackage, {String? at}) async {
      final commit = await repo.lastCommitOf(golden, at: at);
      if (commit == null) return;
      if (store.at(commit, _unit).baseline(inPackage) != null) return;
      final paths = byCommit[commit] ??= [];
      if (!paths.contains(inPackage)) paths.add(inPackage);
    }

    for (final golden in await _tracked(paths)) {
      final inPackage = repo.location.packagePath(golden);
      if (inPackage == null) continue;
      if (!dirty.contains(golden)) await need(golden, inPackage);
      if (changed.contains(golden)) await need(golden, inPackage, at: base);
    }
    return byCommit;
  }

  /// Never throws: the report's diff is information, so a base that cannot
  /// be built here falls back to the png committed there.
  @override
  Future<BranchChange?> branchChange(String path) async {
    final relative = repo.location.repoPathOf(path);
    if (relative == null || !changed.contains(relative)) return null;
    final commit = await repo.lastCommitOf(relative, at: base);
    if (commit == null) {
      return BranchChange(base: base, image: null, was: 'new on this branch');
    }
    if (await _renderedBefore(commit, relative) case final image?) {
      return BranchChange(
        base: base,
        image: image,
        was: "this machine's render of ${shortSha(commit)}, before the branch",
      );
    }
    final committed =
        'the png committed at ${shortSha(commit)}, before the '
        'branch';
    return switch (await repo.show(commit, relative)) {
      CommittedBytes(:final bytes) => BranchChange(
        base: base,
        image: bytes,
        was: '$committed, perhaps rendered on another machine',
      ),
      final UnknownFile unknown => BranchChange(
        base: base,
        image: null,
        was: 'nothing: $committed is unknown here, because ${unknown.why}',
      ),
      // lastCommitOf named the commit that changed the path; a commit that
      // deleted it has none.
      null => BranchChange(
        base: base,
        image: null,
        was: 'nothing: $committed is not there',
      ),
    };
  }

  // This machine's render of [relative] at [commit], or null when it does
  // not build here.
  Future<List<int>?> _renderedBefore(String commit, String relative) async {
    final inPackage = repo.location.packagePath(relative);
    if (inPackage == null) return null;
    try {
      return await (await _render(commit, inPackage)).readAsBytes();
    } on Object {
      return null;
    }
  }

  @override
  Future<void> build(
    String commit, {
    Iterable<String> goldens = const [],
  }) async {
    await (_fills[commit] ??= store
        .at(commit, _unit)
        .fill((into) => builder.build(commit, into), run: () => _run));
    final marker = store.at(commit, _unit).marker;
    if (marker != null &&
        marker.narrowed &&
        !goldens.every(marker.files.contains)) {
      await _buildFully(commit);
    }
  }

  // Builds [commit] again on every test file, once, replacing a narrowed
  // build of it.
  Future<void> _buildFully(String commit) => _fullFills[commit] ??= store
      .at(commit, _unit)
      .fill(
        (into) => builder.build(commit, into, narrow: false),
        replacingNarrowed: true,
        run: () => _run,
      );

  @override
  Future<List<String>> goldens(GoldenPaths paths) async => [
    for (final golden in await _tracked(paths))
      ?repo.location.packagePath(golden),
  ];

  @override
  Future<CommittedFile?> committedImage(String commit, String path) async {
    final relative = repo.location.repoPathOf(path);
    return relative == null ? null : await repo.show(commit, relative);
  }

  // The tracked goldens matching [paths], repo-relative, as git asks.
  Future<List<String>> _tracked(GoldenPaths paths) =>
      repo.trackedFiles(repo.location.pathspecs(paths));

  @override
  Future<List<String>> changedByBranch(GoldenPaths paths) async => [
    for (final path in await repo.workingFiles(repo.location.pathspecs(paths)))
      if (changed.contains(path)) ?repo.location.packagePath(path),
  ]..sort();

  @override
  Future<Restore?> restoreOf(String path) async {
    final relative = repo.location.repoPathOf(path);
    if (relative == null) return null;
    final history = await repo.historyOf(relative);
    return history == null ? null : Restore.inHistory(history);
  }
}
