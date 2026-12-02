import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/baselines.dart';
import 'package:portable_goldens/src/cli/command_context.dart';
import 'package:portable_goldens/src/cli/command_runner.dart';

import 'support/repo.dart';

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

  Future<(int, String, String)> run(
    FakeFlutter flutter, {
    List<String> args = const [],
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    const environment = {'FLUTTER_ROOT': '/fake/flutter'};
    final code = await runPortableGoldens(
      'prepare',
      args,
      context: CommandContext(
        packageDir: repo.dir,
        out: out,
        err: err,
        environment: environment,
        goldens: () => MachineGoldens(
          packageDir: repo.dir,
          environment: environment,
          key: fakeKey(),
          cacheRoot: cache.path,
          runProcess: flutter.call,
        ),
      ),
    );
    return (code, '$out', '$err');
  }

  test(
    'builds what is missing, then says every baseline is in place',
    () async {
      final (code, out, err) = await run(FakeFlutter());

      expect(code, 0, reason: err);
      expect(out, contains('2 goldens: every baseline is in place.'));
    },
  );

  test('a narrowed build that lacks a golden prepare needs is built again '
      'in full, and every baseline is in place', () async {
    File('${repo.dir}/test/a_test.dart').deleteSync();
    repo
      ..write('test/widgets/w_test.dart', '// matchesGoldenFile\n')
      ..write('test/other/o_test.dart', '// matchesGoldenFile\n')
      ..write('test/widgets/goldens/w.png', 'committed w')
      ..write('goldens/outside.png', 'committed outside');
    await repo.commit('two folders of tests');
    repo
      ..write('test/widgets/goldens/w.png', 'w, redrawn')
      ..write('goldens/outside.png', 'outside, redrawn');
    await repo.commit('w and outside change');
    final flutter = FakeFlutter(
      rendersOf: {
        // The first commit's own test, which drew a and b there.
        'test/a_test.dart': ['test/goldens/a.png', 'test/goldens/b.png'],
        'test/widgets/w_test.dart': ['test/widgets/goldens/w.png'],
        'test/other/o_test.dart': ['goldens/outside.png'],
      },
    );

    final (code, out, err) = await run(flutter);

    expect(code, 0, reason: '$out\n$err');
    expect(out, contains('4 goldens: every baseline is in place.'));
    // The latest commit, narrowed to w_test, then again on every file for
    // the golden no file beside it draws; then the first commit, whose only
    // test file is a_test.
    expect(flutter.testRuns.map((run) => run.args.skip(2).join(' ')), [
      'test/widgets/w_test.dart',
      'test/other/o_test.dart test/widgets/w_test.dart',
      'test/a_test.dart',
    ]);
  });

  test('--goldens given more than once: an include, and excludes that leave '
      'out goldens no build writes', () async {
    repo
      ..write('test/goldens/linux/c.png', 'committed c')
      ..write('test/golden/d.png', 'committed d');
    await repo.commit('a golden only Linux renders, and one outside goldens/');

    final (code, out, err) = await run(
      FakeFlutter(renders: ['test/goldens/a.png', 'test/golden/d.png']),
      args: [
        '--goldens=:!**/b.png',
        '--goldens',
        ':(exclude)**/linux/**',
        '--goldens',
        'test/golden/*.png',
      ],
    );

    expect(code, 0, reason: err);
    expect(out, contains('1 golden: every baseline is in place.'));
  });

  test('an exclude alone subtracts from the default goldens', () async {
    final (code, out, err) = await run(
      FakeFlutter(renders: ['test/goldens/a.png']),
      args: ['--goldens', ':!**/b.png'],
    );

    expect(code, 0, reason: err);
    expect(out, contains('1 golden: every baseline is in place.'));
  });

  test('other pathspec magic in --goldens is a usage error, and builds '
      'nothing', () async {
    final flutter = FakeFlutter();

    final (code, _, err) = await run(
      flutter,
      args: ['--goldens', ':(icase)**/*.PNG'],
    );

    expect(code, 64);
    expect(err, contains('--goldens takes a glob'));
    expect(flutter.testRuns, isEmpty);
  });

  test('a build that passed without writing a golden is a failure, not '
      '"in place"', () async {
    final (code, out, err) = await run(
      FakeFlutter(renders: ['test/goldens/a.png']),
    );

    expect(code, 1);
    expect(err, contains('passed but did not write test/goldens/b.png'));
    expect(out, isNot(contains('every baseline is in place')));
    expect(out, contains('1 golden not written by a build that passed.'));
  });

  test('a configuration it cannot read exits 1, naming it, and builds '
      'nothing', () async {
    repo.write('pubspec.yaml', 'portable_goldens:\n  setup: make gen\n');
    final flutter = FakeFlutter();

    final (code, out, err) = await run(flutter);

    expect(code, 1);
    expect(
      err,
      'prepare: portable_goldens cannot read its configuration in '
      '${repo.dir}/pubspec.yaml: `portable_goldens.setup` is not a list of '
      'command lines.\n',
    );
    expect(flutter.sequence, isEmpty);
  });
}
