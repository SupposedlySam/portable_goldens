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
    final found = _marked();
    if (found == null) return const [];
    return found.isEmpty ? const ['test'] : found;
  }

  /// The marked files that may draw [goldens] (package-relative pngs): each
  /// file whose folder is a golden's folder or one of its parents, sorted.
  ///
  /// Null when narrowing does not apply, and every file of [arguments]
  /// runs: no golden is given, no file is marked, or none of the marked
  /// files is in such a folder.
  ///
  /// A guess, not a record. A test draws its golden at a path relative to
  /// its own file, and Flutter's convention is a `goldens/` folder beside
  /// it, which this finds; a test that writes `../goldens/x.png` is in a
  /// sibling folder, which this misses. The builder checks what the run
  /// wrote and runs every file when a golden is missing, so a miss costs
  /// time, never a baseline.
  ///
  /// A recorded map of test file to golden (#5's first idea) was declined:
  /// the comparator that would record it is not in a commit made before the
  /// package was adopted, and inside a build it is a plain
  /// `LocalFileComparator` even after, so most of the history to build has
  /// no record; and a record of one commit says nothing sure of another's
  /// files once a test moves.
  List<String>? narrowedTo(Iterable<String> goldens) {
    final folders = {for (final golden in goldens) _folderOf(golden)};
    if (folders.isEmpty) return null;
    final found = _marked();
    if (found == null || found.isEmpty) return null;
    final narrowed = [
      for (final file in found)
        if (folders.any((folder) => _within(folder, _folderOf(file)))) file,
    ];
    return narrowed.isEmpty ? null : narrowed;
  }

  // The marked test files under `test/`, sorted; null when there is no
  // `test/`.
  List<String>? _marked() {
    final tests = Directory('${packageDir}test');
    if (!tests.existsSync()) return null;
    bool marked(File file) {
      final source = file.readAsStringSync();
      return markers.any(source.contains);
    }

    return <String>[
      for (final entity in tests.listSync(recursive: true, followLinks: false))
        if (entity is File &&
            entity.path.endsWith('_test.dart') &&
            marked(entity))
          ?PathStyle.current.relative(packageDir, entity.path),
    ]..sort();
  }

  static String _folderOf(String path) {
    final cut = path.lastIndexOf('/');
    return cut < 0 ? '' : path.substring(0, cut);
  }

  // Whether [folder] is [ancestor] or below it.
  static bool _within(String folder, String ancestor) =>
      ancestor.isEmpty || folder == ancestor || folder.startsWith('$ancestor/');
}
