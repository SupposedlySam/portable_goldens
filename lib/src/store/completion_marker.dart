import 'dart:convert';
import 'dart:io';

/// The `.complete` file a build writes last, inside its temporary folder,
/// before the folder is renamed into place: what was built, by which
/// command, and which images the build wrote.
///
/// A folder without one is a build that never finished, from an older version
/// or a hand copy, and is not read. Nor is one whose marker does not parse,
/// or was written in a format not in [readFormats].
final class CompletionMarker {
  /// A marker for [files] of [commit] and [unit], written by [command].
  const new({
    required this.commit,
    required this.unit,
    required this.command,
    required this.files,
    required this.builtAt,
    this.narrowed = false,
  });

  /// What a build writes, as a number that changes when a build of the same
  /// commit and unit would write other files: a marker of a format not in
  /// [readFormats] is not read, so its folder is built again.
  ///
  /// 2 (0.3.0): the build removes the commit's pngs under `test/` before its
  /// tests. Before, a comparator that keeps a png it renders the same (to
  /// spare the encoder's churn) left it untouched, so the build did not take
  /// it, and every golden it kept failed as "did not write" (#2): 254 on the
  /// first monorepo trial. Those builds are complete without them.
  ///
  /// 3 (0.5.0): the build ran only some test files ([narrowed], #5). Only
  /// such a marker is written as 3. A full build is still 2, which 0.3 and
  /// 0.4 read as they always have. A narrowed one is 3, which they do not
  /// read: they would take its missing goldens as "did not write" and fail,
  /// where they now build the folder again, in full.
  static const format = 2;

  /// The format of a narrowed build's marker; see [format].
  static const narrowedFormat = 3;

  /// The formats read.
  static const Set<int> readFormats = {format, narrowedFormat};

  /// The marker in [dir], or null when there is none, it does not parse, or
  /// its format is not in [readFormats].
  static CompletionMarker? read(Directory dir) {
    try {
      final text = fileIn(dir).readAsStringSync();
      if (jsonDecode(text)
          case {
            'format': final int written,
            'commit': final String commit,
            'unit': final String unit,
            'command': final String command,
            'files': final List<Object?> files,
            'builtAt': final String builtAt,
          }
          when readFormats.contains(written)) {
        return CompletionMarker(
          commit: commit,
          unit: unit,
          command: command,
          files: {for (final path in files.cast<String>()) path},
          builtAt: DateTime.parse(builtAt),
          narrowed: written == narrowedFormat,
        );
      }
    } on Object {
      // Missing, half written, or not a marker: unread, as if absent.
    }
    return null;
  }

  /// The commit built.
  final String commit;

  /// The package built, as `PackageLocation.unit` names it.
  final String unit;

  /// The command that built it, as it could be pasted into a shell.
  final String command;

  /// The package-relative images the build wrote: the only baselines in the
  /// folder. Anything else in it was not written by this build.
  final Set<String> files;

  /// When the build finished.
  final DateTime builtAt;

  /// Whether the build ran only the test files near the goldens [commit]
  /// changed. A golden a test elsewhere draws may then be missing from
  /// [files] though the commit has it, and is built by building again in
  /// full; see `CommitBaselines.fill`.
  final bool narrowed;

  /// Writes the marker into [dir].
  void writeTo(Directory dir) => fileIn(dir).writeAsStringSync(
    const JsonEncoder.withIndent('  ').convert({
      'format': narrowed ? narrowedFormat : format,
      'commit': commit,
      'unit': unit,
      'builtAt': builtAt.toIso8601String(),
      'command': command,
      'files': files.toList()..sort(),
    }),
  );

  /// The marker's file in [dir].
  static File fileIn(Directory dir) => File('${dir.path}/.complete');
}
