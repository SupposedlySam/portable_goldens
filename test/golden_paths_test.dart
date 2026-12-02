import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/baselines.dart';

import 'support/repo.dart';

void main() {
  group('reading --goldens values', () {
    test('nothing given, or excludes alone: the default includes', () {
      expect(GoldenPaths.conventional.includes, [defaultGoldens]);
      expect(GoldenPaths.conventional.excludes, isEmpty);
      final excludes = GoldenPaths.parse([
        ':!**/linux/**',
        ':^**/web/**',
        ':(exclude)test/golden/backcompat/**',
      ]);
      expect(excludes.includes, [defaultGoldens]);
      expect(excludes.excludes, [
        '**/linux/**',
        '**/web/**',
        'test/golden/backcompat/**',
      ]);
    });

    test('an include given replaces the default, and keeps its order', () {
      final paths = GoldenPaths.parse([
        'test/golden/*.png',
        ':!**/old/**',
        '**/goldens/**/*.png',
      ]);
      expect(paths.includes, ['test/golden/*.png', '**/goldens/**/*.png']);
      expect(paths.excludes, ['**/old/**']);
    });

    test('an empty exclude, and any other pathspec magic, are refused', () {
      expect(GoldenPaths.problemWith(':!'), 'excludes nothing');
      expect(GoldenPaths.problemWith(':(exclude)'), 'excludes nothing');
      for (final magic in [':(icase)**/*.PNG', ':(top)a', ':!:(icase)a']) {
        expect(
          GoldenPaths.problemWith(magic),
          startsWith('takes a glob'),
          reason: magic,
        );
        expect(() => GoldenPaths.parse([magic]), throwsFormatException);
      }
      // The positive control: each form that is read passes.
      for (final fine in ['a/*.png', ':!a', ':^a', ':(exclude)a']) {
        expect(GoldenPaths.problemWith(fine), isNull, reason: fine);
      }
    });
  });

  group('as git pathspecs', () {
    late TestRepo repo;

    setUp(() async => repo = await TestRepo.create());
    tearDown(() => repo.delete());

    test('a package below the top level: each glob is below the package, '
        'and the excludes are subtracted', () async {
      repo
        ..write('app/pubspec.yaml', 'name: app\n')
        ..write('app/test/goldens/a.png', 'a')
        ..write('app/test/goldens/linux/b.png', 'b')
        ..write('app/test/golden/c.png', 'c')
        ..write('app/test/golden/backcompat/d.png', 'd');
      await repo.commit('an app below the root');
      final git = (await GitRepo.open('${repo.dir}/app', runProcess: testGit))!;
      Future<List<String>> tracked(List<String> given) =>
          git.trackedFiles(git.location.pathspecs(GoldenPaths.parse(given)));

      final (:including, :excluding) = git.location.pathspecs(
        GoldenPaths.parse([':!**/linux/**']),
      );
      expect(including, [':(glob)app/$defaultGoldens']);
      expect(excluding, [':(glob)app/**/linux/**']);
      // The positive control: without the exclude, the Linux golden is in.
      expect(await tracked(const []), [
        'app/test/goldens/a.png',
        'app/test/goldens/linux/b.png',
      ]);
      expect(await tracked([':!**/linux/**']), ['app/test/goldens/a.png']);
      expect(
        await tracked([
          '**/*.png',
          ':(exclude)**/linux/**',
          ':!test/golden/backcompat/**',
        ]),
        ['app/test/golden/c.png', 'app/test/goldens/a.png'],
      );
      // One include two folders deep, and an exclude outside it: the case
      // git's own `:(exclude)` lists nothing for.
      expect(await tracked(['test/golden/*.png', ':!**/zzz']), [
        'app/test/golden/c.png',
      ]);
    });
  });
}
