import 'dart:io';

import 'package:portable_goldens/src/build/baseline_builder.dart';
import 'package:portable_goldens/src/build/build_config.dart';
import 'package:portable_goldens/src/build/checkout_unavailable.dart';
import 'package:portable_goldens/src/git/committed_file.dart';
import 'package:portable_goldens/src/git/git_repo.dart';
import 'package:portable_goldens/src/git/golden_paths.dart';
import 'package:portable_goldens/src/git/restore.dart';
import 'package:portable_goldens/src/machine/flutter_sdk.dart';
import 'package:portable_goldens/src/machine/machine_key.dart';
import 'package:portable_goldens/src/process/process_runner.dart';
import 'package:portable_goldens/src/session/branch_change.dart';
import 'package:portable_goldens/src/session/fallback_reason.dart';
import 'package:portable_goldens/src/session/golden_baseline.dart';
import 'package:portable_goldens/src/session/goldens_session.dart';
import 'package:portable_goldens/src/store/baseline_store.dart';
import 'package:portable_goldens/src/store/build_failure.dart';
import 'package:portable_goldens/src/store/cache_root.dart';

/// The environment variable that names the ref a branch is measured from, in
/// place of the remote's default branch.
const baseEnvironmentVariable = 'PORTABLE_GOLDENS_BASE';

/// Finds the baseline of each golden of one package, building what is
/// missing. One per test process, shared by every golden in it.
///
/// It looks once, on the first question: whether this run may use machine
/// baselines at all, and if so, the repository, the branch and this
/// machine's store. Every question after that goes to what it found.
final class MachineGoldens {
  /// The baselines of the package at [packageDir].
  ///
  /// `run` names the `flutter test` run this process is in, such as
  /// `currentRun`: a commit whose build failed in that run fails every later
  /// golden of the run with the same [BuildFailure], and is not built again.
  /// Without it, as in the commands, each process tries a failed build
  /// again.
  ///
  /// `runner` gives the pid of the process running that run, such as
  /// `currentRunner`: a build stops when that process has ended, as when
  /// `flutter test` is killed, though this test process lives on (#10).
  ///
  /// The rest is for tests: a fake `key` stands in for an OS update, a
  /// `runProcess` for `flutter` and `git`. Without one, `git` runs with
  /// `Process.run`, and a build's processes under a `ProcessTether`.
  new({
    required this.packageDir,
    Map<String, String>? environment,
    this._run,
    this._runner,
    this._key,
    this._cacheRoot,
    this._runProcess,
  }) : environment = environment ?? Platform.environment;

  /// The package's folder.
  final String packageDir;

  /// The environment this runs in.
  final Map<String, String> environment;

  final MachineKey? _key;
  final String? Function()? _run;
  final int? Function()? _runner;
  final String? _cacheRoot;
  final ProcessRunner? _runProcess;

  late final Future<GoldensSession> _session = _open();

  /// The key this machine's baselines are filed under.
  late final MachineKey key =
      _key ?? MachineKey.current(environment: environment);

  /// The baseline of the golden at [path] (absolute, or relative to the
  /// package).
  ///
  /// Throws [BuildFailure] when the baseline had to be built and the build
  /// failed, or ran and did not render this golden.
  Future<GoldenBaseline> baselineFor(String path) =>
      _session.then((s) => s.baselineFor(path));

  /// The baseline of the golden at [path] as HEAD has it: [baselineFor],
  /// except that a png the working tree changed since HEAD is still
  /// compared as committed, with the render of the commit that last changed
  /// it. What `verify` checks a committed png against.
  ///
  /// Throws [BuildFailure] as [baselineFor] does.
  Future<GoldenBaseline> baselineAtHead(String path) =>
      _session.then((s) => s.baselineAtHead(path));

  /// The goldens matching [paths] (git pathspec globs, relative to the
  /// package) whose baselines are missing on this machine, by the commit
  /// that last changed each.
  ///
  /// Every path this class returns is relative to the package, the form a
  /// test names a golden in and the report records it in.
  Future<Map<String, List<String>>> missing(GoldenPaths paths) =>
      _session.then((s) => s.missing(paths));

  /// How this branch changed the golden at [path], or null when it did not.
  /// Never throws.
  Future<BranchChange?> branchChange(String path) =>
      _session.then((s) => s.branchChange(path));

  /// Builds [commit]'s baselines, once, with [goldens] (package-relative)
  /// among them if the commit's tests draw them: a build narrowed to the
  /// test files near the commit's changed goldens runs again on every file
  /// when it lacks one.
  Future<void> build(String commit, {Iterable<String> goldens = const []}) =>
      _session.then((s) => s.build(commit, goldens: goldens));

  /// The tracked goldens matching [paths].
  Future<List<String>> goldens(GoldenPaths paths) =>
      _session.then((s) => s.goldens(paths));

  /// The golden at [path] (absolute, or relative to the package) as
  /// [commit] has it, read as its checkout would write it: its bytes, or
  /// why they are unknown here, such as a Git LFS pointer. Null when the
  /// commit has none, or machine baselines are not used.
  Future<CommittedFile?> committedImage(String commit, String path) =>
      _session.then((s) => s.committedImage(commit, path));

  /// The goldens matching [paths] that this branch changed since its
  /// merge-base with the default branch, sorted.
  Future<List<String>> changedByBranch(GoldenPaths paths) =>
      _session.then((s) => s.changedByBranch(paths));

  /// How the png at [path] (absolute, or relative to the package) as HEAD
  /// has it puts back the bytes an older commit introduced, or null when it
  /// does not, or machine baselines are not used.
  Future<Restore?> restoreOf(String path) =>
      _session.then((s) => s.restoreOf(path));

  /// This machine's render of the golden at [path] (absolute, or relative
  /// to the package) at [commit], built when missing; null when machine
  /// baselines are not used, or the golden is not in the package.
  ///
  /// Throws [BuildFailure] when the build failed, or ran and did not render
  /// this golden, and [CheckoutUnavailable] when [commit] cannot be checked
  /// out.
  Future<File?> renderOf(String commit, String path) =>
      _session.then((s) => s.renderOf(commit, path));

  /// The commit this branch is measured from, or null when machine
  /// baselines are not used.
  Future<String?> get base => _session.then((s) => s.base);

  /// The folder this machine's baselines are in, or null when they are not
  /// used.
  Future<Directory?> get machineDir => _session.then((s) => s.machineDir);

  /// Why machine baselines are not used, or null when they are.
  Future<SessionFallback?> get fallbackReason =>
      _session.then((s) => s.fallbackReason);

  Future<GoldensSession> _open() async {
    if (environment[childEnvironmentVariable] == '1') {
      return const FallbackSession(SessionFallback.buildingBaselines);
    }
    final key = this.key;
    if (!key.isComplete) {
      return const FallbackSession(SessionFallback.sdkRevisionUnknown);
    }
    final sdk = FlutterSdk.current(environment: environment);
    if (sdk == null) {
      return const FallbackSession(SessionFallback.sdkNotFound);
    }
    final repo = await GitRepo.open(
      packageDir,
      runProcess: _runProcess ?? Process.run,
    );
    if (repo == null) {
      return const FallbackSession(SessionFallback.notInRepository);
    }
    if (await repo.isShallow()) {
      return const FallbackSession(SessionFallback.shallowClone);
    }
    final base = await repo.branchBase(
      baseRef: environment[baseEnvironmentVariable],
    );
    if (base == null) {
      return const FallbackSession(SessionFallback.noCommit);
    }
    final root = _cacheRoot ?? defaultCacheRoot(environment: environment);
    return ActiveSession(
      repo: repo,
      store: BaselineStore.open(root, key),
      builder: BaselineBuilder(
        repo: repo,
        sdk: sdk,
        environment: environment,
        // Read once per process, and only where a build may run. A
        // configuration this cannot read throws [SetupConfigError] out of
        // every question, so every golden fails naming it.
        config: BuildConfig.read(packageDir),
        runProcess: _runProcess,
        runner: _runner,
      ),
      base: base,
      changed: await repo.changedSince(base),
      dirty: await repo.dirty(),
      run: _run,
    );
  }
}
