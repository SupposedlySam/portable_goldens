import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/src/store/atomic_file.dart';

void main() {
  late Directory dir;
  late File file;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('portable_goldens_atomic');
    file = File('${dir.path}/manifest.json')..writeAsStringSync('old');
  });

  tearDown(() => dir.deleteSync(recursive: true));

  // The names of the files in [dir] other than [file]: what a write left
  // behind. By name, since Windows lists `\` where [file] has `/`.
  List<String> leftBehind() => [
    for (final entry in dir.listSync())
      if (entry.uri.pathSegments.last != 'manifest.json')
        entry.uri.pathSegments.last,
  ];

  PathAccessException refused(String path) => PathAccessException(
    path,
    const OSError('Access is denied.', 5),
    'Cannot rename file',
  );

  test('replaces the file, and leaves nothing beside it', () {
    writeAtomically(file, 'new');

    expect(file.readAsStringSync(), 'new');
    expect(leftBehind(), isEmpty);
  });

  test('tries a rename refused for access again, as Windows refuses one '
      'while another process renames onto the same file', () {
    var tries = 0;
    writeAtomically(
      file,
      'new',
      rename: (from, to) {
        if (++tries <= 2) throw refused(to);
        from.renameSync(to);
      },
    );

    expect(tries, 3);
    expect(file.readAsStringSync(), 'new');
    expect(leftBehind(), isEmpty);
  });

  test('gives up on a refusal that does not pass, within about a second, '
      'and removes its temporary file', () {
    var tries = 0;
    final clock = Stopwatch()..start();

    expect(
      () => writeAtomically(
        file,
        'new',
        rename: (from, to) {
          tries++;
          throw refused(to);
        },
      ),
      throwsA(isA<PathAccessException>()),
    );

    expect(tries, 8);
    expect(clock.elapsed, lessThan(const Duration(seconds: 3)));
    expect(file.readAsStringSync(), 'old');
    expect(leftBehind(), isEmpty);
  });

  test('does not try again a failure that is not a refusal', () {
    var tries = 0;

    expect(
      () => writeAtomically(
        file,
        'new',
        rename: (from, to) {
          tries++;
          throw FileSystemException('Cannot rename file', to);
        },
      ),
      throwsA(isA<FileSystemException>()),
    );

    expect(tries, 1);
    expect(leftBehind(), isEmpty);
  });
}
