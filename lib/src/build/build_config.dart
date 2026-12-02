import 'dart:convert';
import 'dart:io';

import 'package:portable_goldens/src/build/setup_steps.dart';
import 'package:portable_goldens/src/store/short_hash.dart';
import 'package:yaml/yaml.dart';

/// The key in `pubspec.yaml` that configures this package.
const configKey = 'portable_goldens';

/// The marker every golden test file is found by: a test file whose source
/// contains it is run in a baseline build.
const defaultGoldenTestMarker = 'matchesGoldenFile';

/// How a baseline build runs, from the `portable_goldens:` block of the
/// package's `pubspec.yaml`:
///
/// ```yaml
/// portable_goldens:
///   setup:
///     - dart run build_runner build --delete-conflicting-outputs
///   golden_test_markers:
///     - goldenTest
///   extra_test_runs:
///     - [--run-skipped, --tags, goldenDevices]
/// ```
///
/// It is read from the package as it is now, not from the commit being
/// built: it is today's knowledge of how to build an old commit, and the
/// commit may predate it.
///
/// One class owns the block, so a key one part reads is never refused as
/// unknown by another, and the cache's name for a build covers everything
/// that changes what the build writes.
final class BuildConfig {
  /// A configuration of [setup] steps, extra [goldenTestMarkers] and
  /// [extraTestRuns].
  const new({
    this.setup = SetupSteps.none,
    this.goldenTestMarkers = const [],
    this.extraTestRuns = const [],
  });

  /// The configuration in the `pubspec.yaml` in [packageDir]; [none] when
  /// there is no pubspec, or it has no [configKey].
  ///
  /// Throws [SetupConfigError] when the configuration is there and is not
  /// one this reads: an unknown never passes, so a misspelled key fails the
  /// goldens rather than building without what it meant.
  factory read(String packageDir) {
    final pubspec = File('$packageDir/pubspec.yaml');
    if (!pubspec.existsSync()) return none;
    return BuildConfig.parse(pubspec.readAsStringSync(), source: pubspec.path);
  }

  /// The configuration in [yaml], the text of the pubspec at [source].
  ///
  /// Throws [SetupConfigError] as [BuildConfig.read] does.
  factory parse(String yaml, {required String source}) {
    Never fail(String problem) => throw SetupConfigError(source, problem);
    final Object? document;
    try {
      document = loadYaml(yaml, sourceUrl: Uri.file(source));
    } on YamlException catch (error) {
      fail('it is not valid YAML: ${error.message}');
    }
    final config = switch (document) {
      final YamlMap map => map[configKey],
      null => null,
      _ => fail('its top level is not a map'),
    };
    if (config == null) return none;
    if (config is! YamlMap) fail('`$configKey` is not a map');
    for (final key in config.keys) {
      if (!_keys.contains(key)) {
        fail(
          '`$configKey` has `$key`; the keys it takes are '
          '${_keys.map((k) => '`$k`').join(' and ')}',
        );
      }
    }

    YamlList list(String key, String what) => switch (config[key]) {
      null => YamlList(),
      final YamlList list => list,
      _ => fail('`$configKey.$key` is not a list of ${what}s'),
    };

    // Each item must be a non-blank string: a number, a list or an empty
    // line is a mistake, and building without it would hide that.
    bool isText(Object? item) => item is String && item.trim().isNotEmpty;
    Never notA(String what, Object? item) =>
        fail('$what: ${jsonEncode(item.toString())}');
    List<String> strings(String key, String what) => [
      for (final (index, item) in list(key, what).indexed)
        if (isText(item))
          item as String
        else
          notA('`$configKey.$key` item ${index + 1} is not a $what', item),
    ];

    // A run must have arguments: an empty one is the default run again.
    const runs = '`$configKey.$extraTestRunsKey`';
    return BuildConfig(
      setup: SetupSteps(strings(_setupKey, 'command line')),
      goldenTestMarkers: strings(goldenTestMarkersKey, 'marker'),
      extraTestRuns: [
        for (final (index, run) in list(
          extraTestRunsKey,
          'argument list',
        ).indexed)
          if (run is YamlList && run.isNotEmpty)
            [
              for (final (at, argument) in run.indexed)
                if (isText(argument))
                  argument as String
                else
                  notA(
                    '$runs item ${index + 1} has argument ${at + 1} that is '
                    'not one',
                    argument,
                  ),
            ]
          else
            notA('$runs item ${index + 1} is not a list of arguments', run),
      ],
    );
  }

  /// Nothing configured: the build is `pub get`, then the test files that
  /// contain [defaultGoldenTestMarker].
  static const none = BuildConfig();

  /// The key that lists the extra markers.
  static const goldenTestMarkersKey = 'golden_test_markers';

  /// The key that lists the extra test runs.
  static const extraTestRunsKey = 'extra_test_runs';

  static const _setupKey = 'setup';
  static const List<String> _keys = [
    _setupKey,
    goldenTestMarkersKey,
    extraTestRunsKey,
  ];

  /// What the build's checkout runs after `pub get`, before its tests.
  final SetupSteps setup;

  /// Markers beyond [defaultGoldenTestMarker], for golden tests that never
  /// say `matchesGoldenFile` in their own file because a wrapper says it
  /// for them, such as alchemist's `goldenTest`.
  final List<String> goldenTestMarkers;

  /// The arguments of each `flutter test` a build runs after the default
  /// one, on the same files: for goldens a repository's default run leaves
  /// out, such as tests it tags and skips unless asked
  /// (`--run-skipped --tags <tag>`).
  final List<List<String>> extraTestRuns;

  /// Every marker: a test file is run in a build when its source contains
  /// any of them.
  List<String> get markers => [defaultGoldenTestMarker, ...goldenTestMarkers];

  /// The cache's name for [packageUnit]'s baselines built this way:
  /// [packageUnit] itself when nothing is configured, else with a hash of
  /// what is.
  ///
  /// A baseline built with other setup steps (another code generator, other
  /// flags) may have rendered differently, and a build that ran other test
  /// files, or other runs of them, wrote other pngs, so neither is ever read
  /// for this one: a build from before a marker was added is complete
  /// without the pngs the marker finds. Naming the folder after them, rather
  /// than checking a record inside it, keeps two branches that configure
  /// differently from rebuilding each other's baselines on every switch.
  /// `prune` removes the old folders once they go unused.
  ///
  /// With steps alone the hash is of the steps, as it was before markers
  /// existed, and a key is hashed only when it is used, so a configuration
  /// keeps its folder's name across versions: a build of a newer format
  /// replaces the old one there rather than leaving it for `prune`. The
  /// markers are sorted and deduplicated, since their order does not change
  /// which files run; the runs are not, since a later run may write over an
  /// earlier one's png.
  String unitOf(String packageUnit) {
    if (goldenTestMarkers.isEmpty && extraTestRuns.isEmpty) {
      return setup.isEmpty
          ? packageUnit
          : '$packageUnit@${shortHash(jsonEncode(setup.commands))}';
    }
    return '$packageUnit@${shortHash(jsonEncode({
      _setupKey: setup.commands,
      goldenTestMarkersKey: ({...goldenTestMarkers}.toList()..sort()),
      if (extraTestRuns.isNotEmpty) extraTestRunsKey: extraTestRuns,
    }))}';
  }
}
