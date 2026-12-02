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
  new({
    required this.repo,
    required this.sdk,
    required this.environment,
    this.config = BuildConfig.none,
    ProcessRunner runProcess = Process.run,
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

  final ProcessRunner _run;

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
  Future<Built> build(String commit, Directory into) async {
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
    return await ThrowawayCheckout.use(
      repo,
      commit,
      '${into.path}-checkout',
      (checkout) => _render(commit, checkout, into),
    );
  }

  Future<Built> _render(
    String commit,
    ThrowawayCheckout checkout,
    Directory into,
  ) async {
    final package = checkout.packageDir;
    final files = GoldenTestFiles(package, markers: config.markers).arguments;
    // The default run, then each extra one, on the same files.
    final testRuns = [
      for (final extra in [const <String>[], ...config.extraTestRuns])
        (extra: extra, args: ['test', '--update-goldens', ...extra, ...files]),
    ];
    final setup = config.setup;
    final flutter = sdk.flutter;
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
      for (final run in testRuns) '$flutter ${run.args.join(' ')}',
    ].join(' && ');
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
        command: shown,
        message: result == null
            ? '$what could not be started'
            : '$what exited ${result.exitCode}$why',
        output: result == null
            ? ''
            : tailOf('${result.stdout}\n${result.stderr}'),
      );
    }

    Future<void> step(
      List<String> args,
      String what, {
      String why = '',
    }) async => check(
      await _run(
        flutter,
        args,
        workingDirectory: package,
        environment: env,
        includeParentEnvironment: false,
      ),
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
          runner: _run,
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
    _deletePngs(Directory('$package$_goldensFolder'));
    final before = PngSnapshot.of(package);
    for (final run in testRuns) {
      await step(
        run.args,
        ['with --update-goldens', ...run.extra].join(' '),
        why:
            ". The build deletes the commit's pngs under $_goldensFolder/ "
            'first, so a test that reads one as input fails here',
      );
    }
    // What the runs wrote, and only that: a png that was in the checkout and
    // is untouched is the other machine's image, not a render of this one.
    final written = PngSnapshot.of(package).writtenSince(before);
    for (final path in written) {
      final copy = File('${into.path}/$path');
      copy.parent.createSync(recursive: true);
      File('$package$path').copySync(copy.path);
    }
    return Built(written, shown);
  }

  // The package's folder of test files, whose pngs the build deletes.
  static const _goldensFolder = 'test';

  static void _deletePngs(Directory folder) {
    if (!folder.existsSync()) return;
    for (final entity in folder.listSync(recursive: true, followLinks: false)) {
      if (entity is File && entity.path.endsWith('.png')) entity.deleteSync();
    }
  }
}
