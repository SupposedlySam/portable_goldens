import 'dart:io';

import 'package:portable_goldens/src/build/build_config.dart';
import 'package:portable_goldens/src/build/checkout_unavailable.dart';
import 'package:portable_goldens/src/build/golden_test_files.dart';
import 'package:portable_goldens/src/build/path_overrides.dart';
import 'package:portable_goldens/src/build/png_snapshot.dart';
import 'package:portable_goldens/src/build/throwaway_checkout.dart';
import 'package:portable_goldens/src/git/git_repo.dart';
import 'package:portable_goldens/src/machine/flutter_sdk.dart';
import 'package:portable_goldens/src/process/process_runner.dart';
import 'package:portable_goldens/src/process/process_tether.dart';
import 'package:portable_goldens/src/process/shell.dart';
import 'package:portable_goldens/src/store/build_failure.dart';

/// Set in the environment of the `flutter test` that builds baselines.
///
/// A commit made after this package was adopted installs the comparator in
/// its own `flutter_test_config.dart`, so the child run would compare against
/// machine baselines, find its own missing, and start a build of its own: a
/// recursion with no floor. With this set, the comparator inside the child is
/// a plain `LocalFileComparator`, so `--update-goldens` writes the committed
/// paths of the throwaway checkout, and nothing in the child builds.
const childEnvironmentVariable = 'PORTABLE_GOLDENS_CHILD';

/// Renders one commit's goldens on this machine.
final class BaselineBuilder {
  /// A builder for [repo]'s package, running the `flutter` of [sdk].
  ///
  /// Without [runProcess], each build's processes run under a
  /// [ProcessTether], so none of them outlives the process that started the
  /// build (#10). A test's [runProcess] runs them as it likes.
  ///
  /// `runner` gives the pid of a process the build runs only while, such as
  /// the `flutter test` tool of this test process: its `flutter_tester`
  /// processes outlive it when it is killed, and so would a build.
  new({
    required this.repo,
    required this.sdk,
    required this.environment,
    this.config = BuildConfig.none,
    ProcessRunner? runProcess,
    this._runner,
  }) : _run = runProcess;

  /// The repository the commits are in.
  final GitRepo repo;

  /// The SDK the child runs with: this process's own, so the child renders
  /// with the engine the key names.
  final FlutterSdk sdk;

  /// This process's environment, which the child inherits.
  final Map<String, String> environment;

  /// How the build runs: the setup steps, and the markers its test files
  /// are found by.
  final BuildConfig config;

  final ProcessRunner? _run;
  final int? Function()? _runner;

  /// Whether this process is itself a child build.
  bool get isChild => environment[childEnvironmentVariable] == '1';

  /// Checks [commit] out in a throwaway `git worktree`, runs that commit's
  /// own golden tests there with `--update-goldens`, and copies every image
  /// the run wrote into [into], at its package-relative path. Returns those
  /// paths, with the command.
  ///
  /// The commit's own tests, not this checkout's: the committed png is what
  /// that commit's code drew on the machine that committed it, so the same
  /// code drawn here is what this machine should match. The tests run are
  /// the files [GoldenTestFiles] finds by the [config]'s markers, once as
  /// they are and once more with each of its extra test runs' arguments.
  /// The commit's pngs under `test/` are deleted first, so every golden a
  /// test draws is written, whatever its comparator keeps.
  ///
  /// With [narrow], only the files near the goldens [commit] changed run
  /// ([GoldenTestFiles.narrowedTo]): those are the goldens whose baseline is
  /// this commit's render, since [GitRepo.lastCommitOf] names it for them.
  /// When the run leaves one of them unwritten, every file runs after all,
  /// in the same build. Building one commit's handful of goldens then costs
  /// the test files beside them, not the whole golden suite (#5: 77 to
  /// 100 s a commit, for 37 commits, in one app repo). The [Built] says
  /// whether it was narrowed, since a narrowed build may lack a golden a
  /// test elsewhere draws.
  ///
  /// The checkout goes beside [into], so a build killed before its cleanup
  /// leaves it where the next build's sweep finds it, and not in the system
  /// temp folder until a reboot.
  ///
  /// Before its `pub get`, the checkout gets what a `git worktree` leaves
  /// out: its submodules, and [PathOverrides] for the path dependencies
  /// outside the repository, which its relative paths no longer reach. After
  /// it, the [config]'s setup steps run, in the platform's [Shell].
  ///
  /// Throws [CheckoutUnavailable] when git cannot check the commit out, and
  /// [BuildFailure] when the commit's submodules, `pub get`, a setup step or
  /// its tests fail.
  Future<Built> build(
    String commit,
    Directory into, {
    bool narrow = true,
  }) async {
    if (isChild) {
      // The comparator does not get here in a child run; this is the second
      // wall, for a caller that forgot.
      throw BuildFailure(
        commit: commit,
        command: '(none)',
        message:
            'refused: this process is itself building baselines '
            '($childEnvironmentVariable=1)',
      );
    }
    return await ThrowawayCheckout.use(repo, commit, '${into.path}-checkout', (
      checkout,
    ) async {
      final targets = narrow ? await _changedGoldens(commit) : const <String>[];
      return await _withRunner(
        (run) => _render(commit, checkout, into, run, targets: targets),
      );
    });
  }

  // Runs [body] with the runner a build's processes run with: the test's,
  // or a tether's for this one build.
  Future<T> _withRunner<T>(Future<T> Function(ProcessRunner run) body) =>
      switch (_run) {
        final run? => body(run),
        null => ProcessTether.use(
          sdk.dart,
          body,
          whileRunning: _runner?.call(),
        ),
      };

  // The pngs under `test/` that [commit] added or modified, package-relative:
  // the goldens whose baseline is its render. Empty when git cannot say, so
  // the build runs every file.
  Future<List<String>> _changedGoldens(String commit) async => [
    for (final path in await repo.changedIn(commit) ?? const <String>[])
      if (repo.location.packagePath(path) case final inPackage?
          when inPackage.startsWith('$_goldensFolder/') &&
              inPackage.endsWith('.png'))
        inPackage,
  ];

  Future<Built> _render(
    String commit,
    ThrowawayCheckout checkout,
    Directory into,
    ProcessRunner runProcess, {
    required List<String> targets,
  }) async {
    final package = checkout.packageDir;
    final testFiles = GoldenTestFiles(package, markers: config.markers);
    final every = testFiles.arguments;
    // Narrowed only when it leaves a file out: the same files are a full
    // build, and say so.
    final near = switch (testFiles.narrowedTo(targets)) {
      final near? when near.length < every.length => near,
      _ => null,
    };
    // The default run, then each extra one, on the same files.
    List<({List<String> extra, List<String> args})> testRunsOf(
      List<String> files,
    ) => [
      for (final extra in [const <String>[], ...config.extraTestRuns])
        (extra: extra, args: ['test', '--update-goldens', ...extra, ...files]),
    ];
    final testRuns = testRunsOf(near ?? every);
    final widenedRuns = near == null ? null : testRunsOf(every);
    final setup = config.setup;
    final flutter = sdk.flutter;
    String runCommands(List<({List<String> extra, List<String> args})> runs) =>
        [for (final run in runs) '$flutter ${run.args.join(' ')}'].join(' && ');
    final shell = Shell.current;
    final submodules = checkout.hasSubmodules;
    // Before `pub get`, which is what needs them; written now, so the
    // command below says what was done.
    final overrides = PathOverrides.of(repo.location).writeInto(checkout.path);
    final shown = [
      'git worktree add --detach <dir> $commit',
      ?overrides,
      if (submodules)
        'git -C <dir> ${ThrowawayCheckout.submoduleArguments.join(' ')}',
      'cd <dir>/${repo.location.prefix}',
      '$flutter pub get',
      // A step's `dart` or `flutter` is the test's SDK, as in the build.
      if (!setup.isEmpty) ...[
        shell.firstOnPathCommand(sdk.bin),
        ...setup.commands,
      ],
      shell.deletePngsCommand(_goldensFolder),
      runCommands(testRuns),
    ].join(' && ');
    // What the command became when the narrowed runs missed a golden.
    final widenedShown = widenedRuns == null
        ? shown
        : [
            shown,
            shell.deletePngsCommand(_goldensFolder),
            runCommands(widenedRuns),
          ].join(' && ');
    var ran = shown;
    // The SDK first on the PATH: a setup step's `dart run build_runner`, or
    // a commit's test that starts `dart`, then runs the SDK the key names,
    // not whichever one the developer's PATH finds first.
    final env = shell.withFirstOnPath(environment, sdk.bin)
      // The parent is a test process; the child is a tool run.
      ..remove('FLUTTER_TEST')
      ..[childEnvironmentVariable] = '1';

    void check(ProcessResult? result, String what, {String why = ''}) {
      if (result != null && result.exitCode == 0) return;
      throw BuildFailure(
        commit: commit,
        command: ran,
        message: result == null
            ? '$what could not be started'
            : '$what exited ${result.exitCode}$why',
        output: result == null
            ? ''
            : tailOf('${result.stdout}\n${result.stderr}'),
      );
    }

    Future<ProcessResult?> runFlutter(List<String> args) async =>
        await runProcess(
          flutter,
          args,
          workingDirectory: package,
          environment: env,
          includeParentEnvironment: false,
        );

    Future<void> step(
      List<String> args,
      String what, {
      String why = '',
    }) async => check(
      await runFlutter(args),
      '`flutter ${args.first}` $what',
      why: why,
    );

    if (submodules) {
      check(
        await checkout.checkOutSubmodules(),
        "`git submodule update` in the commit's checkout",
      );
    }
    await step(['pub', 'get'], "in the commit's checkout");
    for (final command in setup.commands) {
      check(
        await shell.run(
          command,
          runner: runProcess,
          workingDirectory: package,
          environment: env,
        ),
        'setup step `$command` (from `$configKey: setup:` in pubspec.yaml)',
      );
    }
    // A comparator may keep a png it renders the same, to spare the
    // encoder's churn; a commit from before this package was adopted
    // installs its own, so the child cannot swap it. Kept, the png would be
    // untouched, and so not taken (#2). With none there, every comparator's
    // update writes. Only under `test/`, where the test files' goldens are:
    // a png elsewhere is the package's own, such as an asset.
    Future<List<String>> renderWith(
      List<({List<String> extra, List<String> args})> runs,
    ) async {
      _deletePngs(Directory('$package$_goldensFolder'));
      final before = PngSnapshot.of(package);
      for (final run in runs) {
        final result = await runFlutter(run.args);
        final noneMatched = result?.exitCode == _noTestsRan;
        // An extra run selects tests by its arguments, often a tag, and a
        // commit (or the files near its goldens) may hold none it selects:
        // that run drew nothing, and the commit is not at fault (#7: five
        // commits of one prepare failed so). A golden that only such a run
        // draws is still missed: it is unwritten, and reported as that.
        if (noneMatched && run.extra.isNotEmpty) continue;
        check(
          result,
          '`flutter test` ${['with --update-goldens', ...run.extra].join(' ')}',
          why: noneMatched
              ? ': no test matched its selectors'
              : ". The build deletes the commit's pngs under "
                    '$_goldensFolder/ first, so a test that reads one as '
                    'input fails here',
        );
      }
      // What the runs wrote, and only that: a png that was in the checkout
      // and is untouched is the other machine's image, not a render of this
      // one.
      return PngSnapshot.of(package).writtenSince(before);
    }

    var written = await renderWith(testRuns);
    var narrowed = widenedRuns != null;
    // A golden of this commit that the files near it did not draw is drawn
    // by a test elsewhere: every file runs, from a clean slate again, since
    // a comparator may keep what the narrowed run wrote.
    if (widenedRuns != null && !targets.every(written.toSet().contains)) {
      ran = widenedShown;
      written = await renderWith(widenedRuns);
      narrowed = false;
    }
    for (final path in written) {
      final copy = File('${into.path}/$path');
      copy.parent.createSync(recursive: true);
      File('$package$path').copySync(copy.path);
    }
    return Built(written, ran, narrowed: narrowed);
  }

  // What `flutter test` exits with when no test matched its selection:
  // package:test's `noTestsRan` (test_core's lib/src/util/exit_codes.dart).
  static const _noTestsRan = 79;

  // The package's folder of test files, whose pngs the build deletes.
  static const _goldensFolder = 'test';

  static void _deletePngs(Directory folder) {
    if (!folder.existsSync()) return;
    for (final entity in folder.listSync(recursive: true, followLinks: false)) {
      if (entity is File && entity.path.endsWith('.png')) entity.deleteSync();
    }
  }
}
