import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/baselines.dart';
import 'package:portable_goldens/src/cli/command_context.dart';
import 'package:portable_goldens/src/cli/command_runner.dart';
import 'package:portable_goldens/src/compare/portable_golden_comparator.dart';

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

  Future<(int, String, String)> report([List<String> args = const []]) async {
    final out = StringBuffer();
    final err = StringBuffer();
    const environment = {'FLUTTER_ROOT': '/fake/flutter'};
    final code = await runPortableGoldens(
      'report',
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
        ),
      ),
    );
    return (code, '$out', '$err');
  }

  // A branch that changed a.png and added c.png, after a run in which b.png
  // failed and a.png was compared as a branch change.
  Future<String> workOnABranch() async {
    await repo.git(['checkout', '--quiet', '-b', 'feature']);
    repo
      ..write('test/goldens/a.png', 'a, as the branch draws it')
      ..write('test/goldens/c.png', 'c, new');
    final diff = '${repo.dir}/test/failures/b_isolatedDiff.png';
    GoldenReport(repo.dir)
      ..record(
        ReportEntry(
          golden: 'test/goldens/b.png',
          outcome: GoldenOutcome.failed,
          baseline: "this machine's baseline",
          diffs: [diff],
          at: DateTime.now(),
        ),
      )
      ..record(
        ReportEntry(
          golden: 'test/goldens/a.png',
          outcome: GoldenOutcome.changed,
          baseline: 'its own render',
          diffs: ['${repo.dir}/test/failures/a_isolatedDiff_branch.png'],
          at: DateTime.now(),
        ),
      );
    return diff;
  }

  test('after work, report lists the failed goldens and the ones this branch '
      'changed, each with its diff', () async {
    final diff = await workOnABranch();

    final (code, out, err) = await report();

    expect(code, 1, reason: err);
    expect(
      out,
      contains(
        "Failed against this machine's baseline (1):\n"
        '  test/goldens/b.png\n    $diff\n',
      ),
    );
    expect(out, contains('Changed by this branch since '));
    expect(
      out,
      contains(
        '  test/goldens/a.png\n'
        '    ${repo.dir}/test/failures/a_isolatedDiff_branch.png\n',
      ),
    );
    expect(
      out,
      contains(
        '  test/goldens/c.png\n'
        '    not compared yet: run its test for a diff\n',
      ),
    );
  });

  test('with nothing failed or changed, report says so and exits 0', () async {
    final (code, out, err) = await report();

    expect(code, 0, reason: err);
    expect(out, contains("No golden failed against this machine's baseline."));
    expect(out, contains('No golden changed by this branch.'));
  });

  test('a failure whose png was deleted since is not a failure now', () async {
    await workOnABranch();
    File('${repo.dir}/test/goldens/b.png').deleteSync();

    final (code, out, _) = await report();

    expect(code, 0);
    expect(out, contains("No golden failed against this machine's baseline."));
    expect(out, contains('test/goldens/a.png'));
  });

  test('--json writes the same summary as one document', () async {
    final diff = await workOnABranch();
    final base = (await repo.git(['merge-base', 'HEAD', 'main'])).trim();

    final (code, out, err) = await report(['--json']);

    expect(code, 1, reason: err);
    expect(jsonDecode(out), {
      'schema': 'portable_goldens.report',
      'version': 1,
      'base': base,
      'failed': [
        {
          'golden': 'test/goldens/b.png',
          'diffs': [diff],
        },
      ],
      'changed': [
        {
          'golden': 'test/goldens/a.png',
          'compared': true,
          'baseline': 'its own render',
          'diffs': ['${repo.dir}/test/failures/a_isolatedDiff_branch.png'],
        },
        {
          'golden': 'test/goldens/c.png',
          'compared': false,
          'diffs': <String>[],
        },
      ],
      'fellBack': <Object?>[],
    });
  });

  group('goldens that fell back to the committed images', () {
    // Three goldens of a shallow clone, and one a project's own comparator
    // decided; a failure against the committed image as well.
    void fellBack() {
      ReportEntry entry(
        String golden, {
        GoldenOutcome outcome = GoldenOutcome.fellBack,
        String reason = 'the clone is shallow',
        String code = 'shallowClone',
        String decidedBy = portableGoldensDecider,
      }) => ReportEntry(
        golden: golden,
        outcome: outcome,
        baseline: 'the committed image, because $reason',
        diffs: const [],
        at: DateTime.now(),
        fallback: code,
        decidedBy: decidedBy,
      );
      for (final name in ['a', 'b', 'c', 'd', 'e']) {
        repo.write('test/goldens/$name.png', name);
      }
      GoldenReport(repo.dir)
        ..record(entry('test/goldens/a.png'))
        ..record(entry('test/goldens/b.png'))
        ..record(entry('test/goldens/c.png'))
        ..record(
          entry(
            'test/goldens/d.png',
            reason: 'no commit has the golden',
            code: 'uncommitted',
            decidedBy: 'TolerantComparator',
          ),
        )
        ..record(entry('test/goldens/e.png', outcome: GoldenOutcome.failed));
    }

    test(
      'are listed by reason, a line each, and do not fail the report',
      () async {
        fellBack();

        final (code, out, err) = await report();

        expect(code, 1, reason: 'e.png failed: $err');
        expect(
          out,
          startsWith(
            'Passed against the committed images, not machine baselines (4):\n'
            '  3 goldens: the committed image, because the clone is shallow '
            '[shallowClone]; decided by portable_goldens\n'
            '  1 golden: the committed image, because no commit has the golden '
            '[uncommitted]; decided by TolerantComparator\n'
            "Failed against this machine's baseline (1):\n"
            '  test/goldens/e.png\n',
          ),
        );
      },
    );

    test('--json lists each, and the reason of a failure', () async {
      fellBack();

      final (_, out, _) = await report(['--json']);
      final document = jsonDecode(out) as Map<String, Object?>;

      expect(document['failed'], [
        {
          'golden': 'test/goldens/e.png',
          'diffs': <String>[],
          'fallback': 'shallowClone',
          'decidedBy': portableGoldensDecider,
        },
      ]);
      final listed = document['fellBack']! as List<Object?>;
      expect(listed, hasLength(4));
      expect(listed.last, {
        'golden': 'test/goldens/d.png',
        'fallback': 'uncommitted',
        'baseline': 'the committed image, because no commit has the golden',
        'decidedBy': 'TolerantComparator',
      });
    });

    test('with nothing that fell back, nothing is said of it', () async {
      final (_, out, _) = await report();
      expect(out, isNot(contains('committed images')));
    });
  });
}
