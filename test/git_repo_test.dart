import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/baselines.dart';
import 'package:portable_goldens/src/git/git_repo.dart' show gitOutput;

import 'support/png.dart';
import 'support/repo.dart';

// A pointer as `git lfs` writes one, for an object of 1234 bytes.
final pointer =
    'version https://git-lfs.github.com/spec/v1\n'
    'oid sha256:${'4d7a2146' * 8}\n'
    'size 1234\n';

// Why the real Git LFS test cannot run here, or null when it can.
final String? noGitLfs = () {
  try {
    final result = Process.runSync('git', ['lfs', 'version']);
    return result.exitCode == 0
        ? null
        : 'git lfs is not installed (`git lfs version` exited '
              '${result.exitCode}), so the LFS round trip is not checked here';
  } on ProcessException catch (error) {
    return 'git could not be started: ${error.message}';
  }
}();

void main() {
  late TestRepo repo;
  late GitRepo git;
  late Directory outside;

  setUp(() async {
    repo = await TestRepo.create();
    git = (await GitRepo.open(repo.dir, runProcess: testGit))!;
    outside = Directory.systemTemp.createTempSync('portable_goldens_lfs');
  });

  tearDown(() {
    repo.delete();
    outside.deleteSync(recursive: true);
  });

  // Commits a.png as an LFS pointer, tracked by an `lfs` filter in
  // `.gitattributes`, as `git lfs track` writes it.
  Future<String> commitPointer() async {
    repo
      ..write('.gitattributes', '*.png filter=lfs diff=lfs merge=lfs -text\n')
      ..write('test/goldens/a.png', pointer);
    return await repo.commit('a.png in LFS');
  }

  // A smudge filter standing in for `git lfs`: whatever the pointer, it
  // writes [image], as LFS writes the object a pointer names.
  Future<void> smudgeTo(List<int> image) async {
    final object = File('${outside.path}/object.png')..writeAsBytesSync(image);
    final script = File('${outside.path}/smudge.sh')
      ..writeAsStringSync('cat >/dev/null\ncat "${object.path}"\n');
    await repo.git(['config', 'filter.lfs.smudge', 'sh "${script.path}"']);
    // A required filter must clean too; the pointer is committed as it is.
    await repo.git(['config', 'filter.lfs.clean', 'cat']);
    await repo.git(['config', 'filter.lfs.required', 'true']);
  }

  group('show', () {
    test("is a commit's bytes, and null for a path it does not have", () async {
      final head = await repo.git(['rev-parse', 'HEAD']);

      final a = await git.show(head, 'test/goldens/a.png');

      expect(a, isA<CommittedBytes>());
      expect(utf8.decode((a! as CommittedBytes).bytes), 'committed a');
      expect(await git.show(head, 'test/goldens/none.png'), isNull);
    });

    test('is an LFS pointer, an unknown, where no filter turns it into the '
        'image', () async {
      final commit = await commitPointer();

      final a = await git.show(commit, 'test/goldens/a.png');

      expect(a, isA<LfsPointer>());
      final lfs = a! as LfsPointer;
      expect(lfs.size, 1234);
      expect(lfs.oid, startsWith('sha256:4d7a2146'));
      expect(lfs.why, contains('Git LFS pointer to 1234 bytes'));
      expect(lfs.why, contains('git lfs pull'));
    });

    test("is the image where the commit's filter smudges the pointer, as a "
        'checkout writes it', () async {
      final image = encodePng(2, 2, pixel: 0xff0000ff);
      await smudgeTo(image);
      final commit = await commitPointer();

      final a = await git.show(commit, 'test/goldens/a.png');

      expect(a, isA<CommittedBytes>());
      expect((a! as CommittedBytes).bytes, image);
      expect(
        await repo.git(['show', '$commit:test/goldens/a.png']),
        pointer.trim(),
        reason: 'what `git show` gives, and the code read before',
      );
    });

    test("takes the filters from the commit's own attributes, not the "
        "working tree's", () async {
      final image = encodePng(2, 2, pixel: 0xff00ff00);
      await smudgeTo(image);
      final tracked = await commitPointer();
      File('${repo.dir}/.gitattributes').deleteSync();
      final untracked = await repo.commit('LFS dropped, the pointer kept');
      // The working tree now has no attributes; the older commit had them.

      expect(
        await git.show(tracked, 'test/goldens/a.png'),
        isA<CommittedBytes>().having((b) => b.bytes, 'bytes', image),
      );
      expect(
        await git.show(untracked, 'test/goldens/a.png'),
        isA<LfsPointer>(),
        reason: 'a commit without the filter has the pointer as its bytes',
      );
    });

    test('is unread, not absent, when a required filter fails', () async {
      final commit = await commitPointer();
      await repo.git(['config', 'filter.lfs.smudge', 'false']);
      await repo.git(['config', 'filter.lfs.required', 'true']);

      final a = await git.show(commit, 'test/goldens/a.png');

      expect(a, isA<UnreadFile>());
      expect((a! as UnreadFile).why, contains('smudge filter lfs failed'));
    });

    test('with Git LFS, is the image LFS stores', () async {
      await repo.git(['lfs', 'install', '--local']);
      await repo.git(['lfs', 'track', '*.png']);
      final image = encodePng(2, 2, pixel: 0xffff0000);
      File('${repo.dir}/test/goldens/a.png').writeAsBytesSync(image);
      final commit = await repo.commit('a.png in LFS');

      expect(
        await git.show(commit, 'test/goldens/a.png'),
        isA<CommittedBytes>().having((b) => b.bytes, 'bytes', image),
      );
      expect(
        await repo.git(['show', '$commit:test/goldens/a.png']),
        startsWith('version https://git-lfs.github.com/spec/v1'),
        reason: 'the blob is a pointer: LFS is really in use',
      );
    }, skip: noGitLfs);
  });

  group('a path with a non-ASCII character (#9)', () {
    test('is read as UTF-8 from every git question, whatever the system '
        'encoding is', () async {
      // On Windows the system encoding read `é` as `Ã©` (CI, 2026-12-02);
      // elsewhere it is UTF-8 already, so the encoding asked for is checked.
      final asked = <List<String>, Encoding?>{};
      final recording = (await GitRepo.open(
        repo.dir,
        runProcess:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              stdoutEncoding = systemEncoding,
            }) {
              asked[arguments] = stdoutEncoding;
              return testGit(
                executable,
                arguments,
                workingDirectory: workingDirectory,
                environment: environment,
                includeParentEnvironment: includeParentEnvironment,
                stdoutEncoding: stdoutEncoding,
              );
            },
      ))!;
      const all = (including: ['test'], excluding: ['test/b_test.dart']);

      await recording.changedIn('HEAD');
      await recording.changedSince('HEAD');
      await recording.trackedFiles(all);
      await recording.workingFiles(all);
      await recording.historyOf('test/goldens/a.png');
      await recording.branchBase();

      expect(asked, hasLength(greaterThanOrEqualTo(10)));
      expect(asked.values, everyElement(same(gitOutput)));
    });

    test('is not quoted in what lists files', () async {
      repo
        ..write('test/goldens/é.png', 'committed é')
        ..write('test/goldens/with space.png', 'committed with space');
      final base = await repo.commit('é and a space');
      repo.write('test/goldens/é.png', 'é on the branch');
      await repo.commit('the branch changes é');
      repo.write('test/goldens/ü.png', 'untracked ü');
      const goldens = (including: ['test/goldens'], excluding: <String>[]);

      expect(await git.trackedFiles(goldens), [
        'test/goldens/a.png',
        'test/goldens/b.png',
        'test/goldens/with space.png',
        'test/goldens/é.png',
      ]);
      expect(
        await git.workingFiles(goldens),
        containsAll(['test/goldens/é.png', 'test/goldens/ü.png']),
      );
      expect(await git.changedSince(base), {
        'test/goldens/é.png',
        'test/goldens/ü.png',
      });
      expect(await git.dirty(), {'test/goldens/ü.png'});
      expect(
        await git.trackedFiles((
          including: ['test/goldens'],
          excluding: ['test/goldens/é.png'],
        )),
        isNot(contains('test/goldens/é.png')),
        reason: 'an exclude names the path as git lists it',
      );
    });

    test(
      'in the folder the repository is in is its top level as it is',
      () async {
        // A home folder such as `C:\Users\José`: read in the system's
        // encoding, the top level named a folder that does not exist.
        final parent = Directory.systemTemp.createTempSync('portable_goldens_');
        addTearDown(() => parent.deleteSync(recursive: true));
        final dir = Directory('${parent.resolveSymbolicLinksSync()}/José')
          ..createSync();
        await Process.run('git', [
          'init',
          '--quiet',
        ], workingDirectory: dir.path);

        final opened = (await GitRepo.open(dir.path, runProcess: testGit))!;

        expect(opened.location.topLevel, endsWith('José'));
        expect(Directory(opened.location.topLevel).existsSync(), isTrue);
      },
    );
  });

  group('changedIn', () {
    test('lists what a commit added or modified, deletions left out, and '
        'all of a root commit', () async {
      final root = await repo.git(['rev-list', '--max-parents=0', 'HEAD']);
      expect(await git.changedIn(root), containsAll(['test/goldens/a.png']));
      repo
        ..write('test/goldens/b.png', 'b, again')
        ..write('test/goldens/with space é.png', 'new');
      File('${repo.dir}/test/goldens/a.png').deleteSync();
      final commit = await repo.commit('b changes, a goes');
      expect(await git.changedIn(commit), [
        'test/goldens/b.png',
        'test/goldens/with space é.png',
      ]);
    });

    test('names a merge only for the paths it differs in from every parent, '
        'as lastCommitOf does', () async {
      await repo.git(['checkout', '--quiet', '-b', 'side']);
      repo.write('test/goldens/a.png', 'a on the side');
      final side = await repo.commit('side changes a');
      await repo.git(['checkout', '--quiet', 'main']);
      repo.write('test/goldens/b.png', 'b on main');
      await repo.commit('main changes b');
      await repo.git(['merge', '--quiet', '--no-edit', 'side']);
      final clean = await repo.git(['rev-parse', 'HEAD']);

      expect(await git.changedIn(clean), isEmpty);
      expect(await git.lastCommitOf('test/goldens/a.png'), side);

      // A merge that resolves a conflict with bytes neither side had.
      // From before main changed b, so both sides change it: a conflict.
      await repo.git(['checkout', '--quiet', '-b', 'other', '$clean~2']);
      repo.write('test/goldens/b.png', 'b on other');
      await repo.commit('other changes b');
      await repo.git(['checkout', '--quiet', 'main']);
      await Process.run(
        'git',
        ['merge', '--quiet', 'other'],
        workingDirectory: repo.dir,
        environment: testGitEnvironment,
      );
      repo.write('test/goldens/b.png', 'b, resolved');
      final evil = await repo.commit('resolve b');
      expect(
        (await repo.git(['rev-list', '--parents', '-1', evil])).split(' '),
        hasLength(3),
        reason: 'the resolution is a merge commit',
      );

      expect(await git.changedIn(evil), ['test/goldens/b.png']);
      expect(await git.lastCommitOf('test/goldens/b.png'), evil);
    });

    test('is null for a commit git does not have', () async {
      expect(await git.changedIn('0' * 40), isNull);
    });
  });

  group('historyOf', () {
    Future<String> blob(String commit, String path) =>
        repo.git(['rev-parse', '$commit:$path']);

    test('lists each commit that changed a path, newest first, with the blob '
        'it left; null for a deletion', () async {
      const a = 'test/goldens/a.png';
      final first = await repo.git(['rev-parse', 'HEAD']);
      repo.write(a, 'a, changed');
      final changed = await repo.commit('change a');
      repo.write('test/goldens/b.png', 'only b');
      await repo.commit('change only b');
      File('${repo.dir}/$a').deleteSync();
      final deleted = await repo.commit('delete a');
      repo.write(a, 'committed a');
      final back = await repo.commit('put a back');

      expect(await git.historyOf(a), [
        (commit: back, blob: await blob(back, a)),
        (commit: deleted, blob: null),
        (commit: changed, blob: await blob(changed, a)),
        (commit: first, blob: await blob(first, a)),
      ]);
      expect(await blob(back, a), await blob(first, a));
      expect((await git.historyOf(a))!.first.commit, await git.lastCommitOf(a));
    });

    test(
      'lists a merge that resolved a path to bytes neither side had, with '
      'the resolution, and skips a clean merge as lastCommitOf does',
      () async {
        const b = 'test/goldens/b.png';
        await repo.git(['checkout', '--quiet', '-b', 'other']);
        repo.write(b, 'b on other');
        final other = await repo.commit('other changes b');
        await repo.git(['checkout', '--quiet', 'main']);
        repo.write(b, 'b on main');
        final main = await repo.commit('main changes b');
        await Process.run(
          'git',
          ['merge', '--quiet', 'other'],
          workingDirectory: repo.dir,
          environment: testGitEnvironment,
        );
        repo.write(b, 'b, resolved');
        final resolved = await repo.commit('resolve b');

        final history = (await git.historyOf(b))!;
        expect(history.first, (
          commit: resolved,
          blob: await blob(resolved, b),
        ));
        expect(
          history.map((change) => change.commit),
          containsAll([main, other]),
        );
        expect(history.first.commit, await git.lastCommitOf(b));

        await repo.git(['checkout', '--quiet', '-b', 'side']);
        repo.write('test/goldens/a.png', 'a on the side');
        await repo.commit('side changes a');
        await repo.git(['checkout', '--quiet', 'main']);
        await repo.git(['merge', '--quiet', '--no-edit', 'side']);
        expect((await git.historyOf(b))!.first.commit, resolved);
      },
    );

    test('is empty for a path no commit has', () async {
      expect(await git.historyOf('test/goldens/none.png'), isEmpty);
    });
  });

  group('LfsPointer.parse', () {
    test('reads either URL the spec has had', () {
      expect(LfsPointer.parse(utf8.encode(pointer)), isNotNull);
      expect(
        LfsPointer.parse(
          utf8.encode('version https://hawser.github.com/spec/v1\n'),
        ),
        isA<LfsPointer>()
            .having((p) => p.oid, 'oid', isNull)
            .having((p) => p.size, 'size', isNull),
      );
    });

    test('is null for an image, other text, a large file, and bytes that '
        'are not UTF-8', () {
      expect(LfsPointer.parse(encodePng(2, 2, pixel: 0xff000000)), isNull);
      expect(LfsPointer.parse(utf8.encode('committed a')), isNull);
      expect(LfsPointer.parse(const []), isNull);
      expect(
        LfsPointer.parse(utf8.encode('$pointer${' ' * 1024}')),
        isNull,
        reason: 'a pointer is under 1024 bytes',
      );
      expect(LfsPointer.parse([...utf8.encode(pointer), 0xff]), isNull);
    });

    test('CommittedFile.of tells a pointer from bytes', () {
      expect(CommittedFile.of(utf8.encode(pointer)), isA<LfsPointer>());
      expect(
        CommittedFile.of(encodePng(2, 2, pixel: 0xff000000)),
        isA<CommittedBytes>(),
      );
    });
  });
}
