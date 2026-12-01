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
  /// A configuration of [setup] steps and extra [goldenTestMarkers].
  const new({this.setup = SetupSteps.none, this.goldenTestMarkers = const []});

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

    // Each item must be a non-blank string: a number, a list or an empty
    // line is a mistake, and building without it would hide that.
    List<String> strings(String key, String what) {
      final items = switch (config[key]) {
        null => const <Object?>[],
        final YamlList list => list,
        _ => fail('`$configKey.$key` is not a list of ${what}s'),
      };
      return [
        for (final (index, item) in items.indexed)
          if (item is String && item.trim().isNotEmpty)
            item
          else
            fail(
              '`$configKey.$key` item ${index + 1} is not a $what: '
              '${jsonEncode(item.toString())}',
            ),
      ];
    }

    return BuildConfig(
      setup: SetupSteps(strings(_setupKey, 'command line')),
      goldenTestMarkers: strings(goldenTestMarkersKey, 'marker'),
    );
  }

  /// Nothing configured: the build is `pub get`, then the test files that
  /// contain [defaultGoldenTestMarker].
  static const none = BuildConfig();

  /// The key that lists the extra markers.
  static const goldenTestMarkersKey = 'golden_test_markers';

  static const _setupKey = 'setup';
  static const List<String> _keys = [_setupKey, goldenTestMarkersKey];

  /// What the build's checkout runs after `pub get`, before its tests.
  final SetupSteps setup;

  /// Markers beyond [defaultGoldenTestMarker], for golden tests that never
  /// say `matchesGoldenFile` in their own file because a wrapper says it
  /// for them, such as alchemist's `goldenTest`.
  final List<String> goldenTestMarkers;

  /// Every marker: a test file is run in a build when its source contains
  /// any of them.
  List<String> get markers => [defaultGoldenTestMarker, ...goldenTestMarkers];

  /// The cache's name for [packageUnit]'s baselines built this way:
  /// [packageUnit] itself when nothing is configured, else with a hash of
  /// what is.
  ///
  /// A baseline built with other setup steps (another code generator, other
  /// flags) may have rendered differently, and a build that ran other test
  /// files wrote other pngs, so neither is ever read for this one: a build
  /// from before a marker was added is complete without the pngs the marker
  /// finds. Naming the folder after them, rather than checking a record
  /// inside it, keeps two branches that configure differently from
  /// rebuilding each other's baselines on every switch. `prune` removes the
  /// old folders once they go unused.
  ///
  /// With no markers the hash is of the steps alone, as it was before
  /// markers existed, so those baselines are still found. The markers are
  /// sorted and deduplicated: their order does not change which files run.
  String unitOf(String packageUnit) {
    if (setup.isEmpty && goldenTestMarkers.isEmpty) return packageUnit;
    final named = goldenTestMarkers.isEmpty
        ? jsonEncode(setup.commands)
        : jsonEncode({
            _setupKey: setup.commands,
            goldenTestMarkersKey: ({...goldenTestMarkers}.toList()..sort()),
          });
    return '$packageUnit@${shortHash(named)}';
  }
}
