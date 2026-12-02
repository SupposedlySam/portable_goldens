import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/baselines.dart';
import 'package:portable_goldens/src/store/short_hash.dart';

void main() {
  BuildConfig parse(String yaml) =>
      BuildConfig.parse(yaml, source: '/work/app/pubspec.yaml');

  Matcher failsWith(String problem) => throwsA(
    isA<SetupConfigError>()
        .having((e) => e.source, 'source', '/work/app/pubspec.yaml')
        .having((e) => e.problem, 'problem', contains(problem)),
  );

  group('reads setup steps', () {
    test('in order, as written', () {
      final config = parse('''
name: app
portable_goldens:
  setup:
    - dart run build_runner build --delete-conflicting-outputs
    - "echo 'quoted: kept' > out.txt"
''');

      expect(config.setup.commands, [
        'dart run build_runner build --delete-conflicting-outputs',
        "echo 'quoted: kept' > out.txt",
      ]);
    });

    test('from a flow list, which a hand-written reader would misread', () {
      expect(
        parse('portable_goldens: {setup: [make gen, "a, b"]} # note')
            .setup
            .commands,
        ['make gen', 'a, b'],
      );
    });

    test('none when the pubspec does not configure any', () {
      for (final yaml in [
        'name: app',
        '',
        'name: app\nportable_goldens:\n',
        'portable_goldens:\n  setup:\n',
        'portable_goldens:\n  setup: []\n',
        'portable_goldens:\n  golden_test_markers: [goldenTest]\n',
      ]) {
        expect(parse(yaml).setup.isEmpty, isTrue, reason: yaml);
      }
    });
  });

  group('reads golden test markers', () {
    test('after the default, in order, as written', () {
      final config = parse('''
portable_goldens:
  golden_test_markers:
    - goldenTest
    - "screenMatchesGolden("
''');

      expect(config.goldenTestMarkers, ['goldenTest', 'screenMatchesGolden(']);
      expect(config.markers, [
        'matchesGoldenFile',
        'goldenTest',
        'screenMatchesGolden(',
      ]);
      expect(config.setup.isEmpty, isTrue);
    });

    test('none beyond the default when the pubspec lists none', () {
      for (final yaml in [
        'name: app',
        'portable_goldens:\n  setup: [make gen]\n',
        'portable_goldens:\n  golden_test_markers:\n',
        'portable_goldens:\n  golden_test_markers: []\n',
      ]) {
        expect(parse(yaml).markers, [defaultGoldenTestMarker], reason: yaml);
      }
    });
  });

  group('reads extra test runs', () {
    test('in order, each its own arguments, as written', () {
      final config = parse('''
portable_goldens:
  extra_test_runs:
    - [--run-skipped, --tags, goldenDevices]
    - - --tags
      - "a b"
''');

      expect(config.extraTestRuns, [
        ['--run-skipped', '--tags', 'goldenDevices'],
        ['--tags', 'a b'],
      ]);
      expect(config.setup.isEmpty, isTrue);
      expect(config.goldenTestMarkers, isEmpty);
    });

    test('none when the pubspec lists none', () {
      for (final yaml in [
        'name: app',
        'portable_goldens:\n  setup: [make gen]\n',
        'portable_goldens:\n  extra_test_runs:\n',
        'portable_goldens:\n  extra_test_runs: []\n',
      ]) {
        expect(parse(yaml).extraTestRuns, isEmpty, reason: yaml);
      }
    });
  });

  group('reads the pubspec', () {
    test('none when the package has no pubspec', () {
      final dir = Directory.systemTemp.createTempSync('build_config');
      addTearDown(() => dir.deleteSync(recursive: true));

      final config = BuildConfig.read(dir.path);

      expect(config.setup.isEmpty, isTrue);
      expect(config.markers, [defaultGoldenTestMarker]);
    });

    test("in the package's folder", () {
      final dir = Directory.systemTemp.createTempSync('build_config');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/pubspec.yaml').writeAsStringSync(
        'portable_goldens:\n  setup:\n    - make gen\n'
        '  golden_test_markers:\n    - goldenTest\n',
      );

      final config = BuildConfig.read(dir.path);

      expect(config.setup.commands, ['make gen']);
      expect(config.goldenTestMarkers, ['goldenTest']);
    });
  });

  group('refuses, naming the pubspec and the problem,', () {
    test('YAML that does not parse', () {
      expect(
        () => parse('portable_goldens:\n  setup: [unclosed\n'),
        failsWith('not valid YAML'),
      );
    });

    test('a pubspec whose top level is not a map', () {
      expect(() => parse('- a\n- b\n'), failsWith('top level is not a map'));
    });

    test('a configuration that is not a map', () {
      expect(
        () => parse('portable_goldens: make gen\n'),
        failsWith('`portable_goldens` is not a map'),
      );
    });

    test('a misspelled key, which would otherwise build without it', () {
      for (final key in ['setpu', 'golden_test_marker', 'test_runs']) {
        expect(
          () => parse('portable_goldens:\n  $key:\n    - make gen\n'),
          failsWith(
            'has `$key`; the keys it takes are `setup` and '
            '`golden_test_markers` and `extra_test_runs`',
          ),
          reason: key,
        );
      }
    });

    test('steps that are not a list', () {
      expect(
        () => parse('portable_goldens:\n  setup: make gen\n'),
        failsWith('`portable_goldens.setup` is not a list of command lines'),
      );
    });

    test('a step that is not a command line', () {
      for (final (step, shown) in [
        ('42', '"42"'),
        ('""', '""'),
        ('"  "', '"  "'),
        ('[make, gen]', '"[make, gen]"'),
        ('{run: make}', '"{run: make}"'),
      ]) {
        expect(
          () => parse('portable_goldens:\n  setup:\n    - ok\n    - $step\n'),
          failsWith('item 2 is not a command line: $shown'),
          reason: step,
        );
      }
    });

    test('markers that are not a list', () {
      expect(
        () => parse('portable_goldens:\n  golden_test_markers: goldenTest\n'),
        failsWith('`portable_goldens.golden_test_markers` is not a list'),
      );
    });

    test('a marker that is not a string, or is blank, which would choose '
        'every file', () {
      for (final (marker, shown) in [
        ('42', '"42"'),
        ('""', '""'),
        ('"  "', '"  "'),
        ('[a, b]', '"[a, b]"'),
      ]) {
        expect(
          () => parse(
            'portable_goldens:\n  golden_test_markers:\n'
            '    - goldenTest\n    - $marker\n',
          ),
          failsWith(
            '`portable_goldens.golden_test_markers` item 2 is not a marker: '
            '$shown',
          ),
          reason: marker,
        );
      }
    });

    test('runs that are not a list', () {
      expect(
        () => parse('portable_goldens:\n  extra_test_runs: --tags\n'),
        failsWith(
          '`portable_goldens.extra_test_runs` is not a list of argument lists',
        ),
      );
    });

    test('a run that is not a list of arguments, or is empty, which would '
        'run the default again', () {
      for (final (run, shown) in [
        ('--tags slow', '"--tags slow"'),
        ('[]', '"[]"'),
        ('{tags: slow}', '"{tags: slow}"'),
      ]) {
        expect(
          () => parse(
            'portable_goldens:\n  extra_test_runs:\n'
            '    - [--tags, a]\n    - $run\n',
          ),
          failsWith(
            '`portable_goldens.extra_test_runs` item 2 is not a list of '
            'arguments: $shown',
          ),
          reason: run,
        );
      }
    });

    test('an argument that is not a string, or is blank', () {
      for (final (argument, shown) in [('42', '"42"'), ('" "', '" "')]) {
        expect(
          () => parse(
            'portable_goldens:\n  extra_test_runs:\n'
            '    - [--tags, a]\n    - [--tags, $argument]\n',
          ),
          failsWith(
            '`portable_goldens.extra_test_runs` item 2 has argument 2 that '
            'is not one: $shown',
          ),
          reason: argument,
        );
      }
    });

    test('in a message that says where to look', () {
      expect(
        const SetupConfigError('/a/pubspec.yaml', 'it is wrong').toString(),
        'portable_goldens cannot read its configuration in /a/pubspec.yaml: '
        'it is wrong.',
      );
    });
  });

  group("names the package's baselines in the cache", () {
    BuildConfig steps(List<String> commands) =>
        BuildConfig(setup: SetupSteps(commands));

    test('as the package alone with nothing configured, as before there was '
        'anything', () {
      expect(BuildConfig.none.unitOf('packages__app'), 'packages__app');
    });

    test('apart from every other set of steps', () {
      final unit = steps(['make gen']).unitOf('root');

      expect(unit, matches(RegExp(r'^root@[0-9a-f]{16}$')));
      expect(steps(['make gen']).unitOf('root'), unit);
      for (final other in [
        ['make gen --fast'],
        ['make gen', 'make gen'],
        ['make', 'gen'],
      ]) {
        expect(steps(other).unitOf('root'), isNot(unit), reason: '$other');
      }
    });

    test('with steps alone, by the hash 0.1.0 gave them, so those baselines '
        'are still found', () {
      expect(
        steps(['make gen']).unitOf('root'),
        'root@${shortHash(jsonEncode(['make gen']))}',
      );
    });

    test('apart from every other set of markers, which choose other files: a '
        'build from before a marker was added lacks what it finds', () {
      const gen = SetupSteps(['make gen']);
      final units = {
        BuildConfig.none.unitOf('root'),
        const BuildConfig(setup: gen).unitOf('root'),
        const BuildConfig(
          setup: gen,
          goldenTestMarkers: ['goldenTest'],
        ).unitOf('root'),
        const BuildConfig(goldenTestMarkers: ['goldenTest']).unitOf('root'),
        const BuildConfig(goldenTestMarkers: ['other']).unitOf('root'),
      };

      expect(units, hasLength(5));
      for (final unit in units.skip(1)) {
        expect(unit, matches(RegExp(r'^root@[0-9a-f]{16}$')));
      }
    });

    test('with markers alone, by the hash 0.2.0 gave them', () {
      expect(
        const BuildConfig(goldenTestMarkers: ['goldenTest']).unitOf('root'),
        'root@${shortHash(jsonEncode({
          'setup': <String>[],
          'golden_test_markers': ['goldenTest'],
        }))}',
      );
    });

    test('apart from every other set of extra runs, in whatever order: a '
        'later run may write over an earlier one', () {
      const tags = ['--tags', 'a'];
      const skipped = ['--run-skipped'];
      final units = {
        BuildConfig.none.unitOf('root'),
        const BuildConfig(extraTestRuns: [tags]).unitOf('root'),
        const BuildConfig(extraTestRuns: [skipped]).unitOf('root'),
        const BuildConfig(extraTestRuns: [tags, skipped]).unitOf('root'),
        const BuildConfig(extraTestRuns: [skipped, tags]).unitOf('root'),
        const BuildConfig(
          extraTestRuns: [tags],
          goldenTestMarkers: ['goldenTest'],
        ).unitOf('root'),
        const BuildConfig(goldenTestMarkers: ['goldenTest']).unitOf('root'),
      };

      expect(units, hasLength(7));
    });

    test('the same whatever the order of the markers, or a repeat', () {
      expect(
        const BuildConfig(goldenTestMarkers: ['b', 'a', 'b']).unitOf('root'),
        const BuildConfig(goldenTestMarkers: ['a', 'b']).unitOf('root'),
      );
    });

    test('as a unit the store reads back', () {
      final unit = const BuildConfig(
        setup: SetupSteps(['make gen']),
        goldenTestMarkers: ['goldenTest'],
      ).unitOf('root');

      expect(CommitBaselines.unitOf(unit, isDirectory: true), unit);
      expect(CommitBaselines.unitOf('$unit.lock', isDirectory: false), unit);
      expect(
        CommitBaselines.unitOf('.$unit.tmp-1-2-checkout', isDirectory: true),
        unit,
      );
    });
  });
}
