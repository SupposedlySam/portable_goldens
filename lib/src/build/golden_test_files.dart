import 'dart:io';

import 'package:portable_goldens/src/git/path_style.dart';

/// The test files of a package that make goldens, found by markers in their
/// source.
final class GoldenTestFiles {
  /// Finds the files that contain any of [markers] in [packageDir], which
  /// ends in `/`.
  const new(this.packageDir, {required this.markers});

  /// The package's folder, ending in `/`.
  final String packageDir;

  /// A test file is run when its source contains any of these.
  final List<String> markers;

  /// The package-relative paths to hand `flutter test`: the files under
  /// `test/` whose source contains a marker, or all of `test/` when none
  /// does, which is slower but finds goldens made some other way. Empty when
  /// the package has no `test/`. Segments are joined by `/` on every OS.
  List<String> get arguments {
    final tests = Directory('${packageDir}test');
    if (!tests.existsSync()) return const [];
    bool marked(File file) {
      final source = file.readAsStringSync();
      return markers.any(source.contains);
    }

    final found = <String>[
      for (final entity in tests.listSync(recursive: true, followLinks: false))
        if (entity is File &&
            entity.path.endsWith('_test.dart') &&
            marked(entity))
          ?PathStyle.current.relative(packageDir, entity.path),
    ];
    return found.isEmpty ? const ['test'] : (found..sort());
  }
}
