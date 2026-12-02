/// A commit that changed a path, with what the path held after it.
typedef BlobChange = ({String commit, String? blob});

/// A png whose bytes at the commit that last changed it ([restoredAt]) are
/// the bytes an older commit ([original]) introduced, with other bytes in
/// between: a picture put back.
///
/// [restoredAt] then claims that its code draws what [original]'s drew.
/// Every machine compares the golden with its own render of [restoredAt],
/// which is today's drawing, so a test passes there whatever the png shows;
/// only the machine that rendered the png notices it is stale (#3). Both
/// commits can be rendered on any one machine, and the two renders compared:
/// the machine drops out, and the answer is the same everywhere.
final class Restore {
  /// [restoredAt] put back the png [original] introduced.
  const new({required this.restoredAt, required this.original});

  /// The restore in [history], the changes to one path newest first (a null
  /// blob: the commit deleted it), or null when its newest bytes are not a
  /// restore.
  ///
  /// [original] is the oldest commit that introduced the newest bytes: the
  /// only one whose code is known to have drawn them. A newer commit that
  /// held them is a restore itself, and may be a stale one.
  ///
  /// Bytes that never changed in between are not a restore: a commit that
  /// only changed the file's mode lists the same blob again.
  static Restore? inHistory(List<BlobChange> history) {
    if (history.isEmpty) return null;
    final newest = history.first;
    final blob = newest.blob;
    if (blob == null) return null;
    final first = history.lastIndexWhere((change) => change.blob == blob);
    if (first <= 0) return null;
    final changedBetween = history
        .sublist(1, first)
        .any((change) => change.blob != blob);
    return changedBetween
        ? Restore(restoredAt: newest.commit, original: history[first].commit)
        : null;
  }

  /// The commit that last changed the png, and put the old bytes back.
  final String restoredAt;

  /// The oldest commit that introduced those bytes.
  final String original;

  @override
  String toString() => 'Restore($restoredAt of $original)';
}
