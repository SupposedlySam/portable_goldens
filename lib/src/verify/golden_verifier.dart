import 'dart:io';

import 'package:portable_goldens/src/build/checkout_unavailable.dart';
import 'package:portable_goldens/src/git/committed_file.dart';
import 'package:portable_goldens/src/git/golden_paths.dart';
import 'package:portable_goldens/src/git/restore.dart';
import 'package:portable_goldens/src/git/sha.dart';
import 'package:portable_goldens/src/session/golden_baseline.dart';
import 'package:portable_goldens/src/session/machine_goldens.dart';
import 'package:portable_goldens/src/store/build_failure.dart';
import 'package:portable_goldens/src/verify/golden_check.dart';
import 'package:portable_goldens/src/verify/pixel_comparer.dart';

/// Checks that each committed png is what its own commit draws on this
/// machine.
///
/// A png committed ahead of its code, or with part of it (`git add -p`, a
/// rebase that split a commit), is a picture its commit cannot draw. Every
/// machine then compares that golden with a render that differs from the
/// png, and the golden fails where plain Flutter would pass; or a stale png
/// passes forever. Nothing else notices, so this asks the question
/// directly: render the commit here, compare it with the png it committed.
///
/// That is only meaningful on the machine that rendered the png. Anywhere
/// else, every png differs from the render by the machine as well as the
/// commit.
///
/// With `restored`, it asks what any machine can answer instead (#3): of
/// the pngs that put back an older commit's bytes ([Restore]), does the
/// commit that put them back draw, here, what the older one drew? Both
/// renders are this machine's, so the machine drops out.
final class GoldenVerifier {
  /// Checks [goldens]' pngs, comparing pixels with [pixels] and keeping the
  /// images of each mismatch below [outputDir].
  new({required this.goldens, required this.pixels, required this.outputDir});

  /// The package's machine baselines.
  final MachineGoldens goldens;

  /// The pixel compare, for a png whose bytes differ from its render.
  final PixelComparer pixels;

  /// Where the images of a mismatch go: one folder per golden, holding the
  /// committed png, the render and the diffs.
  final String outputDir;

  /// The checks of the goldens matching [paths]: every tracked one when
  /// [all], else the ones this branch changed. In the order git lists them.
  ///
  /// A png the working tree changed since HEAD is checked as HEAD has it.
  ///
  /// With [restored], only restores are checked, by rendering both commits
  /// here; every other golden is [NotARestore].
  Future<List<GoldenCheck>> verify(
    GoldenPaths paths, {
    required bool all,
    bool restored = false,
  }) async {
    final tracked = await goldens.goldens(paths);
    final candidates = all ? tracked : await goldens.changedByBranch(paths);
    final checks = <GoldenCheck?>[];
    final pending = <_Pending>[];
    for (final golden in candidates) {
      if (!tracked.contains(golden)) {
        checks.add(Uncommitted(golden));
        continue;
      }
      switch (await (restored ? _checkRestore(golden) : _check(golden))) {
        case _Checked(:final check):
          checks.add(check);
        case final _Pending differs:
          pending.add(differs..slot = checks.length);
          checks.add(null);
      }
    }
    for (final (index, check) in (await _comparePixels(pending)).indexed) {
      checks[pending[index].slot] = check;
    }
    return [for (final check in checks) ?check];
  }

  Future<_Step> _check(String golden) async {
    final GoldenBaseline baseline;
    try {
      baseline = await goldens.baselineAtHead(golden);
    } on BuildFailure catch (failure) {
      return _Checked(Unbuilt(golden, failure));
    }
    switch (baseline) {
      case CommittedBaseline(:final reason):
        return _Checked(Unverifiable(golden, reason.phrase));
      case WorkingTreeBaseline():
        // baselineAtHead never answers this; said rather than assumed.
        return _Checked(
          Unverifiable(golden, 'its baseline is the working tree'),
        );
      case MachineBaseline(:final file, :final commit):
        final List<int> committed;
        switch (await goldens.committedImage(commit, golden)) {
          case CommittedBytes(:final bytes):
            committed = bytes;
          case final UnknownFile unknown:
            return _Checked(
              Unverifiable(
                golden,
                "${shortSha(commit)}'s png is unknown here: ${unknown.why}",
              ),
            );
          case null:
            return _Checked(
              Unverifiable(golden, '${shortSha(commit)} has no such png'),
            );
        }
        final rendered = await file.readAsBytes();
        if (_sameBytes(committed, rendered)) {
          return _Checked(Verified(golden, commit));
        }
        // On the machine that rendered the png, a restore that mismatches
        // is a stale one; said, so the hint is not "committed before its
        // code". Rendering the older commit as well would add nothing
        // here: the png is that commit's render already.
        final restore = await goldens.restoreOf(golden);
        final restoredFrom = restore?.restoredAt == commit
            ? restore?.original
            : null;
        return _Pending(
          golden,
          committed,
          file,
          same: Verified(golden, commit),
          different: (pair, verdict) => Mismatch(
            golden,
            commit,
            committed: pair.committed,
            rendered: pair.rendered,
            diffs: verdict.diffs,
            difference: verdict.difference ?? 'the images differ',
            restoredFrom: restoredFrom,
          ),
        );
    }
  }

  // Renders both commits of a restore here, and compares the renders.
  Future<_Step> _checkRestore(String golden) async {
    final restore = await goldens.restoreOf(golden);
    if (restore == null) return _Checked(NotARestore(golden));
    final File original;
    final File rendered;
    try {
      original = await _renderOf(restore.original, golden);
      rendered = await _renderOf(restore.restoredAt, golden);
    } on BuildFailure catch (failure) {
      return _Checked(Unbuilt(golden, failure));
    } on CheckoutUnavailable catch (unavailable) {
      return _Checked(Unverifiable(golden, '$unavailable'));
    }
    final originalBytes = await original.readAsBytes();
    if (_sameBytes(originalBytes, await rendered.readAsBytes())) {
      return _Checked(RestoreVerified(golden, restore));
    }
    return _Pending(
      golden,
      originalBytes,
      rendered,
      first: 'original.png',
      same: RestoreVerified(golden, restore),
      different: (pair, verdict) => StaleRestore(
        golden,
        restore,
        original: pair.committed,
        rendered: pair.rendered,
        diffs: verdict.diffs,
        difference: verdict.difference ?? 'the images differ',
      ),
    );
  }

  // [renderOf], which is null only when machine baselines are not used,
  // which `verify` refuses before it gets here, or for a golden outside the
  // package, which [goldens] never lists.
  Future<File> _renderOf(String commit, String golden) async =>
      await goldens.renderOf(commit, golden) ??
      (throw StateError('no render of $golden at $commit'));

  // Equal bytes are equal pixels, and the common case; different bytes may
  // still be equal pixels (another encoder), so those go to [pixels].
  Future<List<GoldenCheck>> _comparePixels(List<_Pending> pending) async {
    if (pending.isEmpty) return const [];
    final pairs = [for (final p in pending) _keep(p)];
    final List<PixelVerdict> verdicts;
    try {
      verdicts = await pixels.compare(pairs);
    } on PixelCompareFailure catch (failure) {
      return [
        for (final p in pending)
          Unverifiable(p.golden, 'the pixel compare failed: $failure'),
      ];
    }
    return [
      for (final (index, p) in pending.indexed)
        if (verdicts[index].isSame)
          p.same
        else
          p.different(pairs[index], verdicts[index]),
    ];
  }

  // Copies both images into the golden's own folder, so a mismatch's three
  // or four images sit side by side, and stale diffs of an earlier run are
  // gone.
  ImagePair _keep(_Pending p) {
    final dir = Directory('$outputDir/${p.golden}');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    dir.createSync(recursive: true);
    final committed = File('${dir.path}/${p.first}')
      ..writeAsBytesSync(p.committed);
    final rendered = p.render.copySync('${dir.path}/rendered.png');
    return ImagePair(
      committed: committed.path,
      rendered: rendered.path,
      diffDir: dir.path,
    );
  }
}

// One golden's step: checked already, or waiting for the pixel compare.
sealed class _Step;

final class _Checked extends _Step {
  new(this.check);

  final GoldenCheck check;
}

// Two images whose bytes differ, so their pixels are compared: a png and
// its render, or with `--restored`, the renders of a restore's two commits.
final class _Pending extends _Step {
  new(
    this.golden,
    this.committed,
    this.render, {
    required this.same,
    required this.different,
    this.first = 'committed.png',
  });

  final String golden;

  // The image the render is compared with, and its file's name.
  final List<int> committed;
  final String first;

  final File render;

  // The check when the pixels are the same, and when they differ.
  final GoldenCheck same;
  final GoldenCheck Function(ImagePair pair, PixelVerdict verdict) different;

  // Where its check goes in the result.
  int slot = -1;
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
