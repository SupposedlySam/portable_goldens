/// The commands a baseline build runs in the commit's checkout after
/// `flutter pub get` and before its tests: what the checkout needs that git
/// does not hold, such as generated code (`build_runner`) that is ignored.
///
/// They are configured under `setup:` in the pubspec, which `BuildConfig`
/// reads. Copying the ignored files from the working tree instead was
/// rejected: it would render today's generated code into an old commit's
/// baseline.
final class SetupSteps {
  /// [commands], each one command line.
  const new(this.commands);

  /// No steps: the build is `pub get`, then the tests.
  static const none = SetupSteps([]);

  /// The command lines, in the order they run.
  final List<String> commands;

  /// Whether there are no steps.
  bool get isEmpty => commands.isEmpty;
}

/// The `portable_goldens` configuration in a pubspec is not one this
/// package reads.
final class SetupConfigError implements Exception {
  /// [problem] with the configuration in the pubspec at [source].
  const new(this.source, this.problem);

  /// The pubspec's path.
  final String source;

  /// What is wrong, in a clause.
  final String problem;

  @override
  String toString() =>
      'portable_goldens cannot read its configuration in $source: $problem.';
}
