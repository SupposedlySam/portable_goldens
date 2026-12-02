import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/src/build/golden_test_files.dart';

void main() {
  late Directory package;
  late GoldenTestFiles files;

  setUp(() {
    package = Directory.systemTemp.createTempSync('portable_goldens_files');
    void write(String path, String source) => File('${package.path}/$path')
      ..createSync(recursive: true)
      ..writeAsStringSync(source);
    write('test/root_test.dart', 'matchesGoldenFile');
    write('test/widgets/w_test.dart', 'matchesGoldenFile');
    write('test/widgets2/v_test.dart', 'matchesGoldenFile');
    write('test/widgets/deep/d_test.dart', 'matchesGoldenFile');
    write('test/widgets/plain_test.dart', 'draws nothing');
    files = GoldenTestFiles(
      '${package.path}/',
      markers: const ['matchesGoldenFile'],
    );
  });
  tearDown(() => package.deleteSync(recursive: true));

  group('narrowedTo', () {
    test("is the marked files in a golden's folder or above it, and none in "
        'a folder that only starts the same', () {
      expect(files.narrowedTo(['test/widgets/goldens/a.png']), [
        'test/root_test.dart',
        'test/widgets/w_test.dart',
      ]);
      // The positive control for the prefix: `widgets2` is its own folder.
      expect(files.narrowedTo(['test/widgets2/goldens/b.png']), [
        'test/root_test.dart',
        'test/widgets2/v_test.dart',
      ]);
    });

    test('takes the folders of every golden given, and a file below a '
        "golden's folder is not above it", () {
      expect(
        files.narrowedTo([
          'test/widgets/deep/goldens/a.png',
          'test/widgets2/goldens/b.png',
        ]),
        [
          'test/root_test.dart',
          'test/widgets/deep/d_test.dart',
          'test/widgets/w_test.dart',
          'test/widgets2/v_test.dart',
        ],
      );
      expect(files.narrowedTo(['test/goldens/a.png']), ['test/root_test.dart']);
    });

    test('is null when nothing narrows: no golden, no file near one, or no '
        'marked file at all', () {
      expect(files.narrowedTo(const []), isNull);
      File('${package.path}/test/root_test.dart').deleteSync();
      expect(files.narrowedTo(['goldens/outside.png']), isNull);
      expect(files.narrowedTo(['test/goldens/a.png']), isNull);
      final unmarked = GoldenTestFiles(
        '${package.path}/',
        markers: const ['nowhere'],
      );
      expect(unmarked.arguments, ['test']);
      expect(unmarked.narrowedTo(['test/widgets/goldens/a.png']), isNull);
    });
  });
}
