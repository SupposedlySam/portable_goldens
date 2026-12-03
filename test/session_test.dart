import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/baselines.dart';
import 'package:portable_goldens/src/process/shell.dart';

import 'support/repo.dart';

// What `flutter test` exits with when no test matched its selection.
const noTestsRan = 79;

void main() {
  late TestRepo repo;
  late Directory cache;

  setUp(() async {
    repo = await TestRepo.create();
    cache = Directory.systemTemp.createTempSync('portable_goldens_cache');
  });

  tearDown(() {
    repo.delete();
    cache.deleteSync(recursive: true);
  });

  MachineGoldens session(
    FakeFlutter flutter, {
    MachineKey? key,
    Map<String, String> environment = const {},
  }) => MachineGoldens(
    packageDir: repo.dir,
    environment: {'FLUTTER_ROOT': '/fake/flutter', ...environment},
    key: key ?? fakeKey(),
    cacheRoot: cache.path,
    runProcess: flutter.call,
  );

  test("a golden compares with this machine's render of the commit that "
      'last changed it', () async {
    final first = await repo.git(['rev-parse', 'HEAD']);
    repo.write('test/goldens/b.png', 'committed b, again');
    final second = await repo.commit('b moves');
    final goldens = session(FakeFlutter());

    final a = await goldens.baselineFor('test/goldens/a.png');
    final b = await goldens.baselineFor('${repo.dir}/test/goldens/b.png');

    expect(a, isA<MachineBaseline>().having((m) => m.commit, 'commit', first));
    expect(
      (a as MachineBaseline).file.readAsStringSync(),
      'rendered test/goldens/a.png at $first',
    );
    expect(b, isA<MachineBaseline>().having((m) => m.commit, 'commit', second));
    expect(
      (b as MachineBaseline).file.readAsStringSync(),
      'rendered test/goldens/b.png at $second',
    );
  });

  test("one build per commit renders all of that commit's goldens, and the "
      'next process reuses it', () async {
    final flutter = FakeFlutter();
    final goldens = session(flutter);

    await goldens.baselineFor('test/goldens/a.png');
    await goldens.baselineFor('test/goldens/b.png');
    expect(flutter.testRuns, hasLength(1));

    final next = FakeFlutter();
    await session(next).baselineFor('test/goldens/b.png');
    expect(next.testRuns, isEmpty);
  });

  test('an OS update makes every baseline stale: the next run builds again, '
      'into a folder of its own', () async {
    final before = await session(
      FakeFlutter(),
    ).baselineFor('test/goldens/a.png') as MachineBaseline;

    final flutter = FakeFlutter();
    final updated = fakeKey(osVersion: 'Version 27.3 (Build 26C5)');
    final after = await session(
      flutter,
      key: updated,
    ).baselineFor('test/goldens/a.png') as MachineBaseline;

    expect(flutter.testRuns, hasLength(1));
    expect(after.keyId, isNot(before.keyId));
    expect(after.file.path, isNot(before.file.path));
    final manifest = File('${cache.path}/${updated.id}/manifest.json');
    expect(manifest.readAsStringSync(), contains('Version 27.3 (Build 26C5)'));
  });

  test(
    "the child runs the commit's own golden tests, told it is a child",
    () async {
      final flutter = FakeFlutter();

      await session(
        flutter,
        environment: {'FLUTTER_TEST': 'true'},
      ).baselineFor('test/goldens/a.png');

      final run = flutter.testRuns.single;
      expect(run.args, ['test', '--update-goldens', 'test/a_test.dart']);
      expect(run.env[childEnvironmentVariable], '1');
      expect(run.env.containsKey('FLUTTER_TEST'), isFalse);
    },
  );

  test('a run inside a build never builds: it compares with the committed '
      'image', () async {
    final flutter = FakeFlutter();

    final baseline = await session(
      flutter,
      environment: {childEnvironmentVariable: '1'},
    ).baselineFor('test/goldens/a.png');

    expect(
      baseline,
      isA<CommittedBaseline>().having(
        (c) => c.reason,
        'reason',
        SessionFallback.buildingBaselines,
      ),
    );
    expect(flutter.testRuns, isEmpty);
  });

  test('the builder itself refuses inside a build, before running anything, '
      'for a caller that skipped the session', () async {
    final head = await repo.git(['rev-parse', 'HEAD']);
    final calls = <String>[];
    final into = Directory('${cache.path}/into')..createSync();

    await expectLater(
      BaselineBuilder(
        repo: (await GitRepo.open(repo.dir))!,
        sdk: const FlutterSdk('/fake/flutter'),
        environment: const {childEnvironmentVariable: '1'},
        runProcess:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              stdoutEncoding = systemEncoding,
            }) {
              calls.add('$executable ${arguments.join(' ')}');
              return FakeFlutter().call(
                executable,
                arguments,
                workingDirectory: workingDirectory,
                environment: environment,
              );
            },
      ).build(head, into),
      throwsA(
        isA<BuildFailure>().having(
          (f) => f.message,
          'message',
          startsWith('refused'),
        ),
      ),
    );
    expect(calls, isEmpty);
    expect(into.listSync(), isEmpty);
  });

  group('a golden this branch changed', () {
    late String branchPoint;

    setUp(() async {
      branchPoint = await repo.git(['rev-parse', 'HEAD']);
      await repo.git(['checkout', '--quiet', '-b', 'feature']);
    });

    test(
      "committed on the branch: this machine's render of its commit, "
      "with this machine's render from before the branch for the report",
      () async {
        repo.write('test/goldens/a.png', 'a, as the branch draws it');
        final commit = await repo.commit('a changes');
        final goldens = session(FakeFlutter());

        final baseline = await goldens.baselineFor('test/goldens/a.png');
        final change = await goldens.branchChange('test/goldens/a.png');

        expect(
          baseline,
          isA<MachineBaseline>().having((m) => m.commit, 'commit', commit),
        );
        expect(change!.base, branchPoint);
        expect(
          String.fromCharCodes(change.image!),
          'rendered test/goldens/a.png at $branchPoint',
        );
      },
    );

    test(
      'a base that does not build here reports the png committed there',
      () async {
        repo.write('test/goldens/a.png', 'a, as the branch draws it');
        await repo.commit('a changes');

        final change = await session(FakeFlutter(testExitCode: 1))
            .branchChange('test/goldens/a.png');

        expect(String.fromCharCodes(change!.image!), 'committed a');
        expect(change.was, contains('the png committed at'));
      },
    );

    test('a base whose png is an LFS pointer, and that does not build here, '
        'has nothing to compare with, and says why', () async {
      await repo.git(['checkout', '--quiet', 'main']);
      repo.write(
        'test/goldens/a.png',
        'version https://git-lfs.github.com/spec/v1\n'
            'oid sha256:${'0' * 64}\nsize 99\n',
      );
      await repo.commit('a.png in LFS');
      await repo.git(['checkout', '--quiet', '-B', 'feature']);
      repo.write('test/goldens/a.png', 'a, as the branch draws it');
      await repo.commit('a changes');

      final change = await session(FakeFlutter(testExitCode: 1))
          .branchChange('test/goldens/a.png');

      expect(change!.image, isNull, reason: 'a pointer is not compared');
      expect(change.was, startsWith('nothing: the png committed at '));
      expect(change.was, contains('Git LFS pointer to 99 bytes'));
    });

    test(
      'uncommitted: the png in the working tree, and nothing is built',
      () async {
        repo.write('test/goldens/a.png', 'a, not committed');
        final flutter = FakeFlutter();

        expect(
          await session(flutter).baselineFor('test/goldens/a.png'),
          isA<WorkingTreeBaseline>(),
        );
        expect(flutter.testRuns, isEmpty);
      },
    );

    test('new: the png in the working tree, reported as new', () async {
      repo.write('test/goldens/c.png', 'c, new');
      final goldens = session(FakeFlutter());

      expect(
        await goldens.baselineFor('test/goldens/c.png'),
        isA<WorkingTreeBaseline>(),
      );
      final change = await goldens.branchChange('test/goldens/c.png');
      expect(change!.image, isNull);
      expect(change.was, 'new on this branch');
    });

    test(
      'and one it did not change is not, though main changed it since',
      () async {
        await repo.git(['checkout', '--quiet', 'main']);
        repo.write('test/goldens/b.png', 'b, as main draws it now');
        await repo.commit('main moves on');
        await repo.git(['checkout', '--quiet', 'feature']);
        // Measured from main's tip, b.png would be this branch's change.
        expect(
          await repo.git(['diff', '--name-only', 'main']),
          contains('test/goldens/b.png'),
        );

        final goldens = session(FakeFlutter());
        final baseline = await goldens.baselineFor('test/goldens/b.png');

        expect(await goldens.base, branchPoint);
        expect(
          baseline,
          isA<MachineBaseline>().having((m) => m.commit, 'commit', branchPoint),
        );
        expect(
          await goldens.changedByBranch(GoldenPaths.conventional),
          isEmpty,
        );
        expect(await goldens.branchChange('test/goldens/b.png'), isNull);
      },
    );

    test(
      'a stale origin/main does not stretch the branch back past main',
      () async {
        // origin/main was fetched before main's last commit, the branch point.
        await repo.git(['checkout', '--quiet', 'main']);
        final stale = await repo.git(['rev-parse', 'HEAD']);
        repo.write('test/goldens/b.png', 'b, as main draws it now');
        final fresh = await repo.commit('main moves on');
        await repo.git(['update-ref', 'refs/remotes/origin/main', stale]);
        await repo.git(['checkout', '--quiet', '-b', 'topic']);

        final goldens = session(FakeFlutter());

        expect(await goldens.base, fresh);
        expect(
          await goldens.changedByBranch(GoldenPaths.conventional),
          isEmpty,
        );
      },
    );
  });

  test("the build's checkout is beside its temporary folder in the cache, "
      'where a sweep finds it, and is gone afterwards', () async {
    final flutter = FakeFlutter();

    await session(flutter).baselineFor('test/goldens/a.png');

    final dir = flutter.testRuns.single.dir!;
    expect(dir, startsWith(cache.path));
    expect(dir, matches(RegExp(r'/\.root\.tmp-[0-9-]+-checkout/$')));
    expect(Directory(dir).existsSync(), isFalse);
    expect(await repo.git(['worktree', 'list']), isNot(contains('checkout')));
  });

  test('a build that fails is a loud failure naming the commit and the '
      'command', () async {
    final head = await repo.git(['rev-parse', 'HEAD']);

    await expectLater(
      session(FakeFlutter(testExitCode: 1)).baselineFor('test/goldens/a.png'),
      throwsA(
        isA<BuildFailure>()
            .having((f) => f.commit, 'commit', head)
            .having(
              (f) => f.command,
              'command',
              contains('test --update-goldens test/a_test.dart'),
            )
            .having((f) => f.output, 'output', contains('Some tests failed.')),
      ),
    );
  });

  test('a build that did not draw the golden fails; the image in the '
      'checkout is never taken for a render', () async {
    final flutter = FakeFlutter(renders: ['test/goldens/a.png']);

    await expectLater(
      session(flutter).baselineFor('test/goldens/b.png'),
      throwsA(
        isA<BuildFailure>().having(
          (f) => f.message,
          'message',
          allOf(
            contains('did not write test/goldens/b.png'),
            // Where to look: the markers it ran by, and how to add one.
            contains('source contains "matchesGoldenFile".'),
            contains('`portable_goldens: golden_test_markers:`'),
          ),
        ),
      ),
    );
  });

  group("a build deletes the commit's pngs under test/ before its tests", () {
    // A comparator that keeps a png it renders the same left the committed
    // one untouched, and the build did not take it (portable_goldens#2).
    test('so a comparator that keeps an unchanged png still writes it, and '
        'it is a baseline', () async {
      final head = await repo.git(['rev-parse', 'HEAD']);
      final flutter = FakeFlutter(
        keepsUnchanged: true,
        // This machine draws a.png as committed, and b.png otherwise.
        draw: (golden, commit) => utf8.encode(
          golden.endsWith('a.png') ? 'committed a' : 'drawn b at $commit',
        ),
      );
      final goldens = session(flutter);

      final a = await goldens.baselineFor('test/goldens/a.png');
      final b = await goldens.baselineFor('test/goldens/b.png');

      expect(a, isA<MachineBaseline>().having((m) => m.commit, 'commit', head));
      expect((a as MachineBaseline).file.readAsStringSync(), 'committed a');
      expect(
        (b as MachineBaseline).file.readAsStringSync(),
        'drawn b at $head',
      );
      expect(flutter.testRuns, hasLength(1));
    });

    test('and no other png, which may be what a test reads', () async {
      repo
        ..write('assets/logo.png', 'an asset')
        ..write('test/goldens/a.png', 'committed a, again');
      await repo.commit('an asset');
      final seen = <String, bool>{};
      final flutter = FakeFlutter(
        onFlutter: (arguments, folder) {
          if (arguments.first != 'test') return;
          for (final path in ['assets/logo.png', 'test/goldens/a.png']) {
            seen[path] = File('$folder$path').existsSync();
          }
        },
      );

      await session(flutter).baselineFor('test/goldens/a.png');

      expect(seen, {'assets/logo.png': true, 'test/goldens/a.png': false});
    });

    test('which a failed run says, since a test that reads one fails there, '
        'and the command shows', () async {
      await expectLater(
        session(FakeFlutter(testExitCode: 1)).baselineFor('test/goldens/a.png'),
        throwsA(
          isA<BuildFailure>()
              .having(
                (f) => f.message,
                'message',
                contains("deletes the commit's pngs under test/ first"),
              )
              .having(
                (f) => f.command,
                'command',
                contains('&& ${Shell.current.deletePngsCommand('test')} && '),
              ),
        ),
      );
    });
  });

  group("the package's extra test runs", () {
    void configure(String runs) => repo.write(
      'pubspec.yaml',
      'name: app\nportable_goldens:\n  extra_test_runs:\n$runs',
    );

    test('run after the default one, in order, on the same files, and what '
        'each writes is a baseline', () async {
      configure(
        '    - [--run-skipped, --tags, goldenDevices]\n'
        '    - [--tags, slow]\n',
      );
      final flutter = FakeFlutter(
        onFlutter: (arguments, folder) {
          // Only the tagged run draws b.png, as a skipped test would.
          final file = File('${folder}test/goldens/b.png');
          if (arguments.contains('goldenDevices')) {
            file
              ..createSync(recursive: true)
              ..writeAsStringSync('drawn by the tagged run');
          }
        },
        renders: ['test/goldens/a.png'],
      );

      final b = await session(flutter).baselineFor('test/goldens/b.png');

      expect(
        [for (final run in flutter.testRuns) run.args],
        [
          ['test', '--update-goldens', 'test/a_test.dart'],
          [
            'test',
            '--update-goldens',
            '--run-skipped',
            '--tags',
            'goldenDevices',
            'test/a_test.dart',
          ],
          ['test', '--update-goldens', '--tags', 'slow', 'test/a_test.dart'],
        ],
      );
      expect(
        (b as MachineBaseline).file.path,
        contains(
          '/${const BuildConfig(extraTestRuns: [
            ['--run-skipped', '--tags', 'goldenDevices'],
            ['--tags', 'slow'],
          ]).unitOf('root')}/',
        ),
      );
    });

    test('a run that matches no test drew nothing, and the build stands '
        '(#7)', () async {
      configure('    - [--run-skipped, --tags, goldenDevices]\n');
      final flutter = FakeFlutter(
        renders: ['test/goldens/a.png'],
        testExitCodeOf: (arguments) =>
            arguments.contains('goldenDevices') ? noTestsRan : null,
      );

      final a = await session(flutter).baselineFor('test/goldens/a.png');

      expect(a, isA<MachineBaseline>());
      expect(
        [for (final run in flutter.testRuns) run.args.contains('--tags')],
        [false, true],
        reason: 'the tagged run ran, and matched nothing',
      );
    });

    test('a golden only that run draws is still unbuilt, not taken from '
        'nothing', () async {
      configure('    - [--run-skipped, --tags, goldenDevices]\n');
      // The test that drew b.png lost its tag: the tagged run matches no
      // test, and no run draws b.png.
      final flutter = FakeFlutter(
        renders: ['test/goldens/a.png'],
        testExitCodeOf: (arguments) =>
            arguments.contains('goldenDevices') ? noTestsRan : null,
      );

      await expectLater(
        session(flutter).baselineFor('test/goldens/b.png'),
        throwsA(
          isA<BuildFailure>().having(
            (f) => f.message,
            'message',
            contains('did not write test/goldens/b.png'),
          ),
        ),
      );
    });

    test('the default run matching no test still fails, saying so', () async {
      configure('    - [--tags, slow]\n');
      final flutter = FakeFlutter(
        testExitCodeOf: (arguments) =>
            arguments.contains('--tags') ? null : noTestsRan,
      );

      await expectLater(
        session(flutter).baselineFor('test/goldens/a.png'),
        throwsA(
          isA<BuildFailure>().having(
            (f) => f.message,
            'message',
            allOf(
              startsWith(
                '`flutter test` with --update-goldens exited 79: no test '
                'matched its selectors',
              ),
              isNot(contains('deletes the commit')),
            ),
          ),
        ),
      );
    });

    test('a run that fails fails the build, naming its arguments', () async {
      configure('    - [--tags, slow]\n');
      final flutter = FakeFlutter(
        testExitCodeOf: (arguments) => arguments.contains('slow') ? 1 : null,
      );

      await expectLater(
        session(flutter).baselineFor('test/goldens/a.png'),
        throwsA(
          isA<BuildFailure>()
              .having(
                (f) => f.message,
                'message',
                startsWith(
                  '`flutter test` with --update-goldens --tags slow exited 1',
                ),
              )
              .having(
                (f) => f.command,
                'command',
                contains('test --update-goldens --tags slow test/a_test.dart'),
              ),
        ),
      );
    });
  });

  group('a checkout gets what a worktree leaves out', () {
    test(
      'its submodules, checked out before pub get, and named in the command',
      () async {
        final library = await TestRepo.create();
        addTearDown(library.delete);
        library.write('lib/shared.dart', '// from the submodule\n');
        await library.commit('shared code');
        await repo.git(['submodule', 'add', '--quiet', library.dir, 'vendor']);
        repo.write('test/goldens/a.png', 'drawn with the submodule');
        final head = await repo.commit('a submodule');
        final seen = <String>[];
        final flutter = FakeFlutter(
          onFlutter: (arguments, folder) {
            if (arguments.first != 'pub') return;
            final shared = File('${folder}vendor/lib/shared.dart');
            seen.add(shared.existsSync() ? shared.readAsStringSync() : '');
          },
        );

        final baseline = await session(flutter)
            .baselineFor('test/goldens/a.png');

        expect(seen, ['// from the submodule\n']);
        expect(baseline, isA<MachineBaseline>());
        // A worktree holding a checked-out submodule is still removed.
        expect(Directory(flutter.testRuns.single.dir!).existsSync(), isFalse);
        expect(
          await repo.git(['worktree', 'list']),
          isNot(contains('checkout')),
        );
        final command = BaselineStore.open(
          cache.path,
          fakeKey(),
        ).at(head, 'root').command;
        expect(
          command,
          contains(
            '<dir> $head && git -C <dir> submodule update --init --recursive '
            '&& cd <dir>/ && ',
          ),
        );
      },
    );

    test("none of the repository's hooks, which a plain worktree add "
        'runs', () async {
      final marker = File('${cache.path}/hook ran');
      repo.write(
        '.git/hooks/post-checkout',
        '#!/bin/sh\necho "\$PWD" >> "${marker.path}"\n',
      );
      if (!Platform.isWindows) {
        await Process.run('chmod', [
          '+x',
          '${repo.dir}/.git/hooks/post-checkout',
        ]);
      }
      // The control: the hook is live, so its absence below means something.
      final probe = '${cache.path}/probe';
      await repo.git(['worktree', 'add', '--quiet', '--detach', probe, 'HEAD']);
      expect(marker.existsSync(), isTrue, reason: 'the hook never ran');
      await repo.git(['worktree', 'remove', '--force', probe]);
      marker.deleteSync();
      final flutter = FakeFlutter();

      final baseline = await session(flutter).baselineFor('test/goldens/a.png');

      expect(baseline, isA<MachineBaseline>());
      expect(flutter.testRuns, hasLength(1));
      expect(marker.existsSync(), isFalse, reason: 'the build ran a hook');
    });

    test('a submodule that cannot be fetched is a loud failure naming the '
        'step, and runs no flutter', () async {
      final library = await TestRepo.create();
      await repo.git(['submodule', 'add', '--quiet', library.dir, 'vendor']);
      repo.write('test/goldens/a.png', 'drawn with the submodule');
      final head = await repo.commit('a submodule');
      library.delete();
      final flutter = FakeFlutter();

      await expectLater(
        session(flutter).baselineFor('test/goldens/a.png'),
        throwsA(
          isA<BuildFailure>()
              .having((f) => f.commit, 'commit', head)
              .having(
                (f) => f.message,
                'message',
                startsWith(
                  "`git submodule update` in the commit's checkout "
                  'exited ',
                ),
              )
              .having((f) => f.command, 'command', contains('submodule update'))
              .having((f) => f.output, 'output', isNotEmpty),
        ),
      );
      expect(flutter.testRuns, isEmpty);
    });

    test('overrides for its path dependencies outside the repository, as this '
        'machine resolves them, written before pub get', () async {
      // As pub writes it for `path: ../design`; .dart_tool is not committed.
      repo
        ..write('.gitignore', '.dart_tool/\n')
        ..write(
          '.dart_tool/package_config.json',
          '{"configVersion": 2, "packages": [ '
              '{"name": "fixture", "rootUri": "../"}, '
              '{"name": "design", "rootUri": "../../design"}]}',
        )
        ..write('test/goldens/a.png', 'drawn with design');
      final head = await repo.commit('a.png, drawn with design');
      final seen = <String>[];
      final flutter = FakeFlutter(
        onFlutter: (arguments, folder) {
          if (arguments.first != 'pub') return;
          seen.add(File('${folder}pubspec_overrides.yaml').readAsStringSync());
        },
      );

      await session(flutter).baselineFor('test/goldens/a.png');

      // A JSON string, which YAML reads as it is: a Windows path's `\` comes
      // out doubled.
      final design = nativePath('${Directory(repo.dir).parent.path}/design');
      expect(
        seen.single,
        contains('  design:\n    path: ${jsonEncode(design)}\n'),
      );
      expect(seen.single, isNot(contains('fixture')));
      expect(
        BaselineStore.open(cache.path, fakeKey()).at(head, 'root').command,
        contains(
          '<dir> $head && write <dir>/pubspec_overrides.yaml overriding '
          'design && cd <dir>/ && ',
        ),
      );
    });
  });

  test('a golden outside the package compares with the committed image, '
      'and builds nothing', () async {
    repo.write('app/pubspec.yaml', 'name: app\n');
    await repo.commit('an app below the root');
    final flutter = FakeFlutter();
    final goldens = MachineGoldens(
      packageDir: '${repo.dir}/app',
      environment: const {'FLUTTER_ROOT': '/fake/flutter'},
      key: fakeKey(),
      cacheRoot: cache.path,
      runProcess: flutter.call,
    );

    final outside = await goldens.baselineFor('${repo.dir}/test/goldens/a.png');

    expect(
      outside,
      isA<CommittedBaseline>().having(
        (c) => c.reason,
        'reason',
        GoldenFallback.outsidePackage,
      ),
    );
    expect(flutter.testRuns, isEmpty);
    // The positive control: the same session does use machine baselines.
    expect(await goldens.fallbackReason, isNull);
  });

  test('a package below the top level lists, and reads, its goldens by '
      'package-relative paths', () async {
    repo
      ..write('app/pubspec.yaml', 'name: app\n')
      ..write('app/test/goldens/c.png', 'committed c');
    final head = await repo.commit('an app below the root');
    final goldens = MachineGoldens(
      packageDir: '${repo.dir}/app',
      environment: const {'FLUTTER_ROOT': '/fake/flutter'},
      key: fakeKey(),
      cacheRoot: cache.path,
      runProcess: FakeFlutter().call,
    );

    expect(await goldens.goldens(GoldenPaths.conventional), [
      'test/goldens/c.png',
    ]);
    expect(await goldens.missing(GoldenPaths.conventional), {
      head: ['test/goldens/c.png'],
    });
    expect(
      await goldens.committedImage(head, 'test/goldens/c.png'),
      isA<CommittedBytes>().having(
        (c) => c.bytes,
        'bytes',
        'committed c'.codeUnits,
      ),
    );
    // The root package's goldens are not this package's.
    expect(await goldens.committedImage(head, 'test/goldens/a.png'), isNull);
  });

  test('a commit that cannot be checked out compares with the committed '
      'image', () async {
    final baseline = await session(FakeFlutter(checkoutFails: true))
        .baselineFor('test/goldens/a.png');

    expect(
      baseline,
      isA<CommittedBaseline>().having(
        (c) => c.reason,
        'reason',
        isA<CheckoutFailed>().having(
          (c) => c.phrase,
          'phrase',
          contains('could not be checked out'),
        ),
      ),
    );
  });

  test(
    'a shallow clone compares with the committed image, since its '
    'boundary commit would pass for the one that last changed a golden',
    () async {
      repo.write('test/goldens/b.png', 'committed b, again');
      final head = await repo.commit('b moves');
      final shallow = Directory.systemTemp.createTempSync(
        'portable_goldens_shallow',
      );
      addTearDown(() => shallow.deleteSync(recursive: true));
      await Process.run('git', [
        'clone',
        '--quiet',
        '--depth',
        '1',
        'file://${repo.dir}',
        shallow.path,
      ]);
      // a.png's commit is not in the clone: log names the boundary instead.
      final log = await Process.run('git', [
        'log',
        '-1',
        '--format=%H',
        '--',
        'test/goldens/a.png',
      ], workingDirectory: shallow.path);
      expect((log.stdout as String).trim(), head);
      final flutter = FakeFlutter();

      final baseline = await MachineGoldens(
        packageDir: shallow.resolveSymbolicLinksSync(),
        environment: const {'FLUTTER_ROOT': '/fake/flutter'},
        key: fakeKey(),
        cacheRoot: cache.path,
        runProcess: flutter.call,
      ).baselineFor('test/goldens/a.png');

      expect(
        baseline,
        isA<CommittedBaseline>().having(
          (c) => c.reason,
          'reason',
          SessionFallback.shallowClone,
        ),
      );
      expect(flutter.testRuns, isEmpty);
    },
  );

  test(
    'outside a git repository it compares with the committed image',
    () async {
      final plain = Directory.systemTemp.createTempSync(
        'portable_goldens_plain',
      );
      addTearDown(() => plain.deleteSync(recursive: true));
      final flutter = FakeFlutter();

      final baseline = await MachineGoldens(
        packageDir: plain.path,
        environment: const {'FLUTTER_ROOT': '/fake/flutter'},
        key: fakeKey(),
        cacheRoot: cache.path,
        runProcess: flutter.call,
      ).baselineFor('test/goldens/a.png');

      expect(
        baseline,
        isA<CommittedBaseline>().having(
          (c) => c.reason,
          'reason',
          SessionFallback.notInRepository,
        ),
      );
      expect(flutter.testRuns, isEmpty);
    },
  );

  test(
    'missing lists the goldens without a baseline here, by commit',
    () async {
      final head = await repo.git(['rev-parse', 'HEAD']);
      final goldens = session(FakeFlutter());

      expect(await goldens.missing(GoldenPaths.conventional), {
        head: ['test/goldens/a.png', 'test/goldens/b.png'],
      });
      await goldens.build(head);
      expect(await goldens.missing(GoldenPaths.conventional), isEmpty);
    },
  );

  group("the package's golden test markers", () {
    // alchemist's `goldenTest` says `matchesGoldenFile` inside alchemist,
    // never in the test's own file (portable_goldens#1).
    // With the goldens in the same commit: a build checks out the commit
    // that last changed the png, which must have the file to run it.
    Future<void> addWrapperTest() async {
      repo
        ..write('test/c_test.dart', '// draws with goldenTest(...)\n')
        ..write('test/goldens/a.png', 'committed a, by the wrapper')
        ..write('test/goldens/b.png', 'committed b, by the wrapper');
      await repo.commit('a test that draws through a wrapper');
    }

    void configure(List<String> markers) => repo.write(
      'pubspec.yaml',
      'name: app\nportable_goldens:\n  golden_test_markers:\n'
          '${markers.map((m) => '    - "$m"\n').join()}',
    );

    test('without any, a file that draws through a wrapper is not run, and '
        'the failure says how to add one', () async {
      await addWrapperTest();
      final flutter = FakeFlutter(renders: ['test/goldens/a.png']);

      await expectLater(
        session(flutter).baselineFor('test/goldens/b.png'),
        throwsA(
          isA<BuildFailure>().having(
            (f) => f.message,
            'message',
            contains("alchemist's goldenTest"),
          ),
        ),
      );
      expect(flutter.testRuns.single.args, [
        'test',
        '--update-goldens',
        'test/a_test.dart',
      ]);
    });

    test('a file that contains one is run beside the default ones, into a '
        'folder of its own, so a build from before is not reused', () async {
      await addWrapperTest();
      final before = await session(
        FakeFlutter(),
      ).baselineFor('test/goldens/a.png') as MachineBaseline;
      configure(['goldenTest']);
      final flutter = FakeFlutter();

      final after = await session(
        flutter,
      ).baselineFor('test/goldens/a.png') as MachineBaseline;

      expect(flutter.testRuns.single.args, [
        'test',
        '--update-goldens',
        'test/a_test.dart',
        'test/c_test.dart',
      ]);
      expect(after.file.path, isNot(before.file.path));
      expect(
        after.file.path,
        contains(
          '/${const BuildConfig(goldenTestMarkers: ['goldenTest']).unitOf('root')}/',
        ),
      );
    });

    test('the failure names every marker the build ran by', () async {
      await addWrapperTest();
      configure(['goldenTest']);

      await expectLater(
        session(FakeFlutter(renders: ['test/goldens/a.png']))
            .baselineFor('test/goldens/b.png'),
        throwsA(
          isA<BuildFailure>().having(
            (f) => f.message,
            'message',
            contains('source contains "matchesGoldenFile" or "goldenTest".'),
          ),
        ),
      );
    });
  });

  group("the package's setup steps", () {
    // Steps that sh and cmd both run as written: a step runs in the OS's
    // own shell, which is cmd on Windows, where `printf` is not a command
    // (CI, 2026-11-25).
    const generate = 'echo generated> gen.txt';
    const fail = 'echo broke 1>&2 && exit 3';
    final sdkBin = const FlutterSdk('/fake/flutter').bin;
    final pathSeparator = Platform.isWindows ? ';' : ':';

    void configure(List<String> steps) => repo.write(
      'pubspec.yaml',
      'name: app\nportable_goldens:\n  setup:\n'
          '${steps.map((s) => '    - "${s.replaceAll('"', r'\"')}"\n').join()}',
    );

    test("run in the commit's checkout after pub get and before its tests, "
        "with the test's SDK first on the PATH", () async {
      // In the working tree only: the steps are read as the package is now,
      // not as the commit had it.
      configure([generate]);
      var generatedBeforeTests = false;
      final flutter = FakeFlutter(
        onFlutter: (args, folder) {
          if (args.first == 'test') {
            generatedBeforeTests =
                File('$folder/gen.txt').readAsStringSync().trim() ==
                'generated';
          }
        },
      );

      final baseline = await session(
        flutter,
        environment: {'PATH': '/usr/bin:/bin'},
      ).baselineFor('test/goldens/a.png');

      expect(flutter.sequence, [
        'flutter pub',
        'setup $generate',
        'flutter test',
      ]);
      expect(generatedBeforeTests, isTrue);
      final step = flutter.shellRuns.single;
      expect(step.dir, flutter.testRuns.single.dir);
      expect(step.env['PATH'], '$sdkBin$pathSeparator/usr/bin:/bin');
      expect(step.env[childEnvironmentVariable], '1');
      expect(flutter.testRuns.single.env['PATH'], step.env['PATH']);
      expect(
        (baseline as MachineBaseline).file.path,
        contains(
          '/${const BuildConfig(setup: SetupSteps([generate])).unitOf('root')}/',
        ),
      );
    });

    test('a step that fails fails the build, naming the step, and no test '
        'runs', () async {
      configure([generate, fail]);
      final flutter = FakeFlutter();

      await expectLater(
        session(flutter).baselineFor('test/goldens/a.png'),
        throwsA(
          isA<BuildFailure>()
              .having(
                (f) => f.message,
                'message',
                'setup step `$fail` (from '
                    '`portable_goldens: setup:` in pubspec.yaml) exited 3',
              )
              .having((f) => f.output, 'output', contains('broke'))
              .having(
                (f) => f.command,
                'command',
                contains(
                  'pub get && ${Shell.current.firstOnPathCommand(sdkBin)} '
                  '&& $generate && $fail && ',
                ),
              ),
        ),
      );
      expect(flutter.testRuns, isEmpty);
    });

    test('other steps build again, into a folder of their own, and leave the '
        "old steps' baselines", () async {
      final before = await session(
        FakeFlutter(),
      ).baselineFor('test/goldens/a.png') as MachineBaseline;
      configure([generate]);
      final flutter = FakeFlutter();

      final after = await session(
        flutter,
      ).baselineFor('test/goldens/a.png') as MachineBaseline;

      expect(flutter.testRuns, hasLength(1));
      expect(after.file.path, isNot(before.file.path));
      expect(before.file.existsSync(), isTrue);
    });

    test('without steps, the build runs none and the folder is named as '
        'before', () async {
      final flutter = FakeFlutter();

      final baseline = await session(
        flutter,
      ).baselineFor('test/goldens/a.png') as MachineBaseline;

      expect(flutter.sequence, ['flutter pub', 'flutter test']);
      expect(baseline.file.path, contains('/root/'));
    });

    test('a configuration it cannot read fails every golden before anything '
        'runs', () async {
      repo.write('pubspec.yaml', 'portable_goldens:\n  setpu: [make gen]\n');
      final flutter = FakeFlutter();
      final goldens = session(flutter);

      for (final golden in ['test/goldens/a.png', 'test/goldens/b.png']) {
        await expectLater(
          goldens.baselineFor(golden),
          throwsA(
            isA<SetupConfigError>().having(
              (e) => e.problem,
              'problem',
              contains('`setpu`'),
            ),
          ),
        );
      }
      expect(flutter.sequence, isEmpty);
    });
  });

  group("a build narrowed to the commit's goldens", () {
    // Two folders of tests, each drawing beside itself, and `o_test` also
    // drawing into `widgets/goldens` and the package's own `goldens/`: the
    // two places a folder guess misses.
    const drawn = {
      'test/widgets/w_test.dart': ['test/widgets/goldens/w.png'],
      'test/other/o_test.dart': [
        'test/other/goldens/o.png',
        'test/widgets/goldens/x.png',
        'goldens/outside.png',
      ],
    };
    late String layout;

    setUp(() async {
      File('${repo.dir}/test/a_test.dart').deleteSync();
      File('${repo.dir}/test/goldens/a.png').deleteSync();
      File('${repo.dir}/test/goldens/b.png').deleteSync();
      repo
        ..write('test/widgets/w_test.dart', '// matchesGoldenFile\n')
        ..write('test/other/o_test.dart', '// matchesGoldenFile\n')
        ..write('test/widgets/goldens/w.png', 'committed w')
        ..write('test/widgets/goldens/x.png', 'committed x')
        ..write('test/other/goldens/o.png', 'committed o')
        ..write('goldens/outside.png', 'committed outside');
      layout = await repo.commit('two folders of tests');
    });

    CommitBaselines baselinesOf(String commit) =>
        BaselineStore.open(cache.path, fakeKey()).at(commit, 'root');

    List<List<String>> testFilesRun(FakeFlutter flutter) => [
      for (final run in flutter.testRuns) run.args.skip(2).toList(),
    ];

    test('a commit that changed one golden runs only the test file beside '
        'it, and says so in its marker', () async {
      repo.write('test/widgets/goldens/w.png', 'w, redrawn');
      final commit = await repo.commit('w changes');
      final flutter = FakeFlutter(rendersOf: drawn);

      final baseline = await session(flutter)
          .baselineFor('test/widgets/goldens/w.png');

      expect(testFilesRun(flutter), [
        ['test/widgets/w_test.dart'],
      ]);
      expect(
        (baseline as MachineBaseline).file.readAsStringSync(),
        'rendered test/widgets/goldens/w.png at $commit',
      );
      final marker = baselinesOf(commit).marker!;
      expect(marker.narrowed, isTrue);
      expect(marker.files, {'test/widgets/goldens/w.png'});
      expect(marker.command, endsWith('test/widgets/w_test.dart'));
    });

    test('the positive control: a commit with goldens in both folders runs '
        'every file, as a full build', () async {
      final flutter = FakeFlutter(rendersOf: drawn);

      await session(flutter).baselineFor('test/other/goldens/o.png');

      expect(testFilesRun(flutter), [
        ['test/other/o_test.dart', 'test/widgets/w_test.dart'],
      ]);
      expect(baselinesOf(layout).marker!.narrowed, isFalse);
    });

    test('a golden the files beside it did not draw: every file runs, in the '
        'same build, and the build is full', () async {
      repo.write('test/widgets/goldens/x.png', 'x, redrawn');
      final commit = await repo.commit('x changes');
      final flutter = FakeFlutter(rendersOf: drawn);

      final baseline = await session(flutter)
          .baselineFor('test/widgets/goldens/x.png');

      expect(testFilesRun(flutter), [
        ['test/widgets/w_test.dart'],
        ['test/other/o_test.dart', 'test/widgets/w_test.dart'],
      ]);
      expect(baseline, isA<MachineBaseline>());
      final marker = baselinesOf(commit).marker!;
      expect(marker.narrowed, isFalse);
      // The command says what ran: both runs, the slate cleaned before each.
      expect(
        marker.command,
        allOf(
          contains('test/widgets/w_test.dart && '),
          endsWith('test/other/o_test.dart test/widgets/w_test.dart'),
        ),
      );
    });

    test('a golden outside test/ that a narrowed build lacks: the commit is '
        'built again in full, once, before the golden is missing', () async {
      repo
        ..write('test/widgets/goldens/w.png', 'w, redrawn')
        ..write('goldens/outside.png', 'outside, redrawn');
      final commit = await repo.commit('w and outside change');
      final flutter = FakeFlutter(rendersOf: drawn);
      final goldens = session(flutter);

      await goldens.baselineFor('test/widgets/goldens/w.png');
      expect(baselinesOf(commit).marker!.narrowed, isTrue);
      final outside = await goldens.baselineFor('goldens/outside.png');

      expect(testFilesRun(flutter), [
        ['test/widgets/w_test.dart'],
        ['test/other/o_test.dart', 'test/widgets/w_test.dart'],
      ]);
      expect(
        (outside as MachineBaseline).file.readAsStringSync(),
        'rendered goldens/outside.png at $commit',
      );
      expect(baselinesOf(commit).marker!.narrowed, isFalse);
      // Full now: the next process reuses it for either golden.
      final next = FakeFlutter(rendersOf: drawn);
      await session(next).baselineFor('goldens/outside.png');
      await session(next).baselineFor('test/widgets/goldens/w.png');
      expect(next.testRuns, isEmpty);
    });

    test('a build asked for goldens a narrowed build lacks, as prepare asks, '
        'runs again in full; asked for none it lacks, it does not', () async {
      repo
        ..write('test/widgets/goldens/w.png', 'w, redrawn')
        ..write('goldens/outside.png', 'outside, redrawn');
      final commit = await repo.commit('w and outside change');
      final flutter = FakeFlutter(rendersOf: drawn);
      final goldens = session(flutter);

      await goldens.build(commit, goldens: ['test/widgets/goldens/w.png']);
      expect(flutter.testRuns, hasLength(1));
      await goldens.build(commit, goldens: ['goldens/outside.png']);

      expect(flutter.testRuns, hasLength(2));
      expect(
        baselinesOf(commit).marker!.files,
        contains('goldens/outside.png'),
      );
    });

    test('a golden no test draws: still a build failure, after the full run, '
        'naming the full command', () async {
      repo
        ..write('test/widgets/goldens/w.png', 'w, redrawn')
        ..write('goldens/nobody.png', 'drawn by no test');
      await repo.commit('w and an orphan change');
      final flutter = FakeFlutter(rendersOf: drawn);

      await expectLater(
        session(flutter).baselineFor('goldens/nobody.png'),
        throwsA(
          isA<BuildFailure>()
              .having((f) => f.message, 'message', contains('did not write'))
              .having(
                (f) => f.command,
                'command',
                endsWith('test/other/o_test.dart test/widgets/w_test.dart'),
              ),
        ),
      );
      expect(flutter.testRuns, hasLength(2));
    });
  });

  group('a commit whose build failed (#8)', () {
    // A test file's process: its own session, on the one store, in the
    // `flutter test` run [run] names (null: outside one, as `prepare` is).
    MachineGoldens process(FakeFlutter flutter, {String? run}) =>
        MachineGoldens(
          packageDir: repo.dir,
          environment: const {'FLUTTER_ROOT': '/fake/flutter'},
          key: fakeKey(),
          cacheRoot: cache.path,
          runProcess: flutter.call,
          run: run == null ? null : () => run,
        );

    Future<BuildFailure> failedIn(String run) async {
      try {
        await process(
          FakeFlutter(testExitCode: 1),
          run: run,
        ).baselineFor('test/goldens/a.png');
      } on BuildFailure catch (failure) {
        return failure;
      }
      fail('the build did not fail');
    }

    test('fails every later test file of the same run at once, with the '
        'same failure, and builds nothing more', () async {
      final failure = await failedIn('4242 Thu');

      for (final golden in ['test/goldens/a.png', 'test/goldens/b.png']) {
        final later = FakeFlutter();
        await expectLater(
          process(later, run: '4242 Thu').baselineFor(golden),
          throwsA(
            isA<BuildFailure>().having(
              (f) => f.toJson(),
              'everything it says',
              failure.toJson(),
            ),
          ),
        );
        expect(later.testRuns, isEmpty, reason: '$golden built again');
      }
    });

    test('is built again in the next run', () async {
      await failedIn('4242 Thu');
      final next = FakeFlutter();

      final baseline = await process(
        next,
        run: '5151 Fri',
      ).baselineFor('test/goldens/a.png');

      expect(baseline, isA<MachineBaseline>());
      expect(next.testRuns, isNotEmpty);
    });

    test('is built again by prepare, which is in no run', () async {
      final failure = await failedIn('4242 Thu');
      final prepare = FakeFlutter();

      await process(prepare).build(failure.commit);

      expect(prepare.testRuns, isNotEmpty);
    });
  });
}
