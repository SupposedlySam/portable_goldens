/// Which pngs are goldens when nothing says otherwise: Flutter's convention
/// of a `goldens` folder beside the test, as a git pathspec glob relative to
/// the package.
const defaultGoldens = '**/goldens/**/*.png';

/// Which pngs are goldens: the git pathspec globs that include them, less
/// those that exclude, each relative to the package.
///
/// Read from the `--goldens` a command was given, as many times as it was:
/// a value is an include, or an exclude in either of git's forms,
/// `:!<glob>` (or `:^<glob>`) and `:(exclude)<glob>`. Excludes alone
/// subtract from [defaultGoldens], so a nightly `prepare` on one OS can
/// leave out the goldens another OS owns with a single `--goldens`.
final class GoldenPaths {
  /// The goldens [includes] match and no [excludes] does.
  const new({this.includes = const [defaultGoldens], this.excludes = const []});

  /// The goldens [given], as `--goldens` values.
  ///
  /// Throws [FormatException] with what is wrong with a value [problemWith]
  /// refuses.
  factory parse(List<String> given) {
    final includes = <String>[];
    final excludes = <String>[];
    for (final value in given) {
      if (problemWith(value) case final problem?) {
        throw FormatException(problem, value);
      }
      if (_excluded(value) case final glob?) {
        excludes.add(glob);
      } else {
        includes.add(value);
      }
    }
    return GoldenPaths(
      includes: includes.isEmpty ? const [defaultGoldens] : includes,
      excludes: excludes,
    );
  }

  /// Every png under `**/goldens/`.
  static const conventional = GoldenPaths();

  /// What is wrong with [value] as a `--goldens` value, as a phrase that
  /// follows the option's name, or null when nothing is.
  ///
  /// Git's other pathspec magic is refused rather than passed through:
  /// each value is read as a glob below the package, so `:(icase)` or
  /// `:(top)` would be mangled into a pattern that matches nothing, and the
  /// command would then report no goldens rather than fail.
  static String? problemWith(String value) {
    final glob = _excluded(value) ?? value;
    if (glob.isEmpty) return 'excludes nothing';
    if (glob.startsWith(':')) {
      return 'takes a glob, an exclude written `:!<glob>` or '
          '`:(exclude)<glob>`, and no other pathspec magic';
    }
    return null;
  }

  // The glob [value] excludes, or null when it is an include.
  static String? _excluded(String value) {
    for (final prefix in const [':!', ':^', ':(exclude)']) {
      if (value.startsWith(prefix)) return value.substring(prefix.length);
    }
    return null;
  }

  /// The globs a golden matches one of.
  final List<String> includes;

  /// The globs a golden matches none of.
  final List<String> excludes;

  @override
  String toString() =>
      [...includes, for (final glob in excludes) ':!$glob'].join(' ');
}
