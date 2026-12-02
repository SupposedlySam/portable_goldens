/// How a golden came out of its last comparison.
enum GoldenOutcome {
  /// It did not match this machine's baseline: the test failed.
  failed,

  /// It passed, and this branch changed it: listed with its diff against
  /// what it was before the branch.
  changed,

  /// It passed against the committed image, because machine baselines did
  /// not apply to it: listed so a run that fell back does not pass for one
  /// that checked machine baselines.
  fellBack,
}

/// One golden's last comparison, as the `report` command lists it.
final class ReportEntry {
  /// [golden] (package-relative) came out [outcome] against [baseline].
  const new({
    required this.golden,
    required this.outcome,
    required this.baseline,
    required this.diffs,
    required this.at,
    this.run,
    this.fallback,
    this.decidedBy,
  });

  /// An entry as [toJson] wrote it; throws [FormatException] when it is not
  /// one.
  factory fromJson(Map<String, Object?> json) {
    if (json case {
      'golden': final String golden,
      'outcome': final String outcome,
      'baseline': final String baseline,
      'diffs': final List<Object?> diffs,
      'at': final String at,
    }) {
      return ReportEntry(
        golden: golden,
        outcome: GoldenOutcome.values.byName(outcome),
        baseline: baseline,
        diffs: diffs.cast<String>().toList(),
        at: DateTime.parse(at),
        run: json['run'] as String?,
        fallback: json['fallback'] as String?,
        decidedBy: json['decidedBy'] as String?,
      );
    }
    throw FormatException('Not a report entry', json);
  }

  /// The golden's path in its package.
  final String golden;

  /// How it came out.
  final GoldenOutcome outcome;

  /// What it was compared with, in words.
  final String baseline;

  /// The diff images Flutter wrote, absolute; empty when the render matched
  /// the image it was compared with.
  final List<String> diffs;

  /// When.
  final DateTime at;

  /// The test run that recorded it; see `GoldenReport.run`.
  final String? run;

  /// The code of the reason it was compared with the committed image
  /// (`FallbackReason.code`), or null when it was compared with a machine
  /// baseline or the working tree.
  final String? fallback;

  /// What compared it: `portable_goldens`, or the type of the comparator
  /// it delegated a fallback to. Null in an entry an older version wrote.
  final String? decidedBy;

  /// This entry, recorded by [run].
  ReportEntry inRun(String? run) => ReportEntry(
    golden: golden,
    outcome: outcome,
    baseline: baseline,
    diffs: diffs,
    at: at,
    run: run,
    fallback: fallback,
    decidedBy: decidedBy,
  );

  /// The entry as JSON.
  Map<String, Object> toJson() => {
    'golden': golden,
    'outcome': outcome.name,
    'baseline': baseline,
    'diffs': diffs,
    'at': at.toIso8601String(),
    'run': ?run,
    'fallback': ?fallback,
    'decidedBy': ?decidedBy,
  };
}
