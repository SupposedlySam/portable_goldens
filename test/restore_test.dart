import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/baselines.dart';

void main() {
  // A path's history, newest first: (commit, blob); null deleted it.
  List<BlobChange> history(List<(String, String?)> changes) => [
    for (final (commit, blob) in changes) (commit: commit, blob: blob),
  ];

  Restore? restoreIn(List<(String, String?)> changes) =>
      Restore.inHistory(history(changes));

  test('bytes put back after other bytes are a restore of the commit that '
      'introduced them', () {
    final restore = restoreIn([('r', 'A'), ('m', 'B'), ('o', 'A')])!;

    expect(restore.restoredAt, 'r');
    expect(restore.original, 'o');
  });

  test('the original is the oldest commit with the bytes, since a newer one '
      'is a restore itself', () {
    final restore = restoreIn([
      ('r', 'A'),
      ('c', 'C'),
      ('x', 'A'),
      ('b', 'B'),
      ('o', 'A'),
    ])!;

    expect(restore.restoredAt, 'r');
    expect(restore.original, 'o');
  });

  test('a deletion in between is other bytes', () {
    final restore = restoreIn([('r', 'A'), ('d', null), ('o', 'A')])!;

    expect(restore.original, 'o');
  });

  test('new bytes, bytes that never changed in between, a deleted path and '
      'no history are not restores', () {
    expect(restoreIn([('r', 'C'), ('m', 'B'), ('o', 'A')]), isNull);
    expect(restoreIn([('r', 'A')]), isNull);
    // A commit that changed only the mode lists the same blob again.
    expect(restoreIn([('r', 'A'), ('o', 'A')]), isNull);
    expect(restoreIn([('d', null), ('m', 'B'), ('o', null)]), isNull);
    expect(restoreIn([]), isNull);
  });

  test('the restoring commit is always the newest, never an older restore '
      'in between', () {
    // The newest bytes are new; an older restore does not count.
    expect(restoreIn([('n', 'N'), ('r', 'A'), ('m', 'B'), ('o', 'A')]), isNull);
  });
}
