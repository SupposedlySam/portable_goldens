import 'dart:convert';
import 'dart:io';

import 'package:portable_goldens/src/git/committed_file.dart';
import 'package:portable_goldens/src/git/package_location.dart';
import 'package:portable_goldens/src/git/path_style.dart';
import 'package:portable_goldens/src/git/restore.dart';
import 'package:portable_goldens/src/process/process_runner.dart';

/// What git writes its output in: UTF-8, on every OS.
///
/// Git writes a path as the bytes it stores, which are UTF-8, and Git for
/// Windows too. Read in the system's encoding instead, Windows took `é` for
/// `Ã©` (CI, 2026-12-02): a golden then matched no path, and a repository
/// under `C:\Users\José` had a top level that does not exist (#9). A byte
/// that is not UTF-8, such as a Latin-1 file name on Linux, is read as U+FFFD
/// rather than failing every question: that path matches nothing, and the
/// rest still answer.
const gitOutput = Utf8Codec(allowMalformed: true);

/// Every question this package asks git, for one package in one repository.
///
/// Paths in and out are relative to the repository's top level, with `/`;
/// [location] converts them.
final class GitRepo {
  new _(this.location, this._run);

  /// The repository [packageDir] is in, or null when there is no git or the
  /// folder is not inside a repository; the comparator then compares with the
  /// committed image, as a plain `LocalFileComparator` would.
  static Future<GitRepo?> open(
    String packageDir, {
    ProcessRunner runProcess = Process.run,
  }) async {
    Future<String?> ask(List<String> args) async =>
        _stdout(await _start(runProcess, args, packageDir));
    final top = await ask(['rev-parse', '--show-toplevel']);
    final prefix = await ask(['rev-parse', '--show-prefix']);
    if (top == null || prefix == null) return null;
    return GitRepo._(
      PackageLocation(
        topLevel: top,
        prefix: prefix,
        packageDir: packageDir,
        style: PathStyle.current,
      ),
      runProcess,
    );
  }

  /// Where the package is in the repository.
  final PackageLocation location;

  final ProcessRunner _run;

  /// Runs git in the top level; null when git could not be started.
  ///
  /// Its output is read in [stdoutEncoding], [gitOutput] by default.
  Future<ProcessResult?> result(
    List<String> args, {
    Encoding stdoutEncoding = gitOutput,
  }) => _start(_run, args, location.topLevel, stdoutEncoding: stdoutEncoding);

  /// Runs git in the top level and returns its trimmed output; null when git
  /// failed or could not be started.
  Future<String?> run(List<String> args) async => _stdout(await result(args));

  /// Whether the clone is shallow: its history stops at a boundary commit,
  /// which `git log -1 -- <path>` then names for every path older than it.
  Future<bool> isShallow() async =>
      await run(['rev-parse', '--is-shallow-repository']) == 'true';

  /// The commit that last changed [path], or null when no commit has it.
  ///
  /// `git log -1 -- <path>`, from HEAD or from [at], with git's default
  /// history simplification: a merge that took the file unchanged from one
  /// side is skipped in favour of the commit on that side that changed it,
  /// whose checkout renders the same image.
  Future<String?> lastCommitOf(String path, {String? at}) async {
    final sha = await run(['log', '-1', '--format=%H', ?at, '--', path]);
    return sha == null || sha.isEmpty ? null : sha;
  }

  /// The paths [commit] added or modified, or null when git could not say.
  ///
  /// The set [lastCommitOf] names [commit] for, so a build of [commit] knows
  /// which goldens it is asked for. A merge lists only the paths that differ
  /// from every parent (`-c`), which is when history simplification stops at
  /// a merge; a clean merge lists none, since `git log -- <path>` follows the
  /// side that changed it (measured, git 2.50). A root commit lists all of
  /// its paths (`--root`). Deletions are left out: a path gone at [commit]
  /// has nothing to build.
  Future<List<String>?> changedIn(String commit) => _paths([
    'diff-tree',
    '-r',
    '-c',
    '-z',
    '--root',
    '--no-commit-id',
    '--no-renames',
    '--name-only',
    '--diff-filter=d',
    commit,
  ]);

  /// The commits that changed [path] up to HEAD, newest first, each with
  /// the blob it left there (null: it deleted the path); null when git
  /// could not say.
  ///
  /// The history [lastCommitOf] walks, with the same simplification, so its
  /// first commit is the one [lastCommitOf] names. A merge is listed when
  /// it differs from every parent (`-c`), with the blob it resolved to.
  /// Blobs are compared as stored, so a png in Git LFS compares by its
  /// pointer, which names the image's own hash.
  Future<List<BlobChange>?> historyOf(String path) async {
    final out = await run([
      'log',
      '-c',
      '--raw',
      '--no-abbrev',
      '--no-renames',
      '--format=commit %H',
      '--',
      path,
    ]);
    if (out == null) return null;
    final history = <BlobChange>[];
    String? commit;
    for (final line in _lines(out)) {
      if (line.startsWith('commit ')) {
        commit = line.substring('commit '.length).trim();
      } else if (line.startsWith(':') && commit != null) {
        // `:old new oldBlob newBlob M<TAB>path`, or a merge's
        // `::m1 m2 m blob1 blob2 blob MM<TAB>path`: the blob after the
        // commit is the last before the status. All zeros: deleted.
        final fields = line.split('\t').first.split(' ');
        final blob = fields[fields.length - 2];
        history.add((
          commit: commit,
          blob: blob.replaceAll('0', '').isEmpty ? null : blob,
        ));
        commit = null;
      }
    }
    return history;
  }

  /// [path] as [commit] has it, or null when it has none.
  ///
  /// Read as a checkout of [commit] would write it: through the filters
  /// [commit]'s own `.gitattributes` name (`attr.tree`), so a png in Git LFS
  /// is the image wherever `git lfs` is installed. `git show` gives the blob
  /// as stored, which for LFS is the pointer. Without `attr.tree` (measured,
  /// git 2.50), `--filters` takes the attributes from the working tree and
  /// index instead, which may not be the commit's.
  ///
  /// An LFS pointer, which a filter that is not installed leaves as it is,
  /// is an [LfsPointer]; a file git has and could not read, because a
  /// required filter failed, is an [UnreadFile]. Neither is an image.
  Future<CommittedFile?> show(String commit, String path) async {
    final object = '$commit:$path';
    final ProcessResult filtered;
    try {
      filtered = await _run(
        'git',
        ['-c', 'attr.tree=$commit', 'cat-file', '--filters', object],
        workingDirectory: location.topLevel,
        stdoutEncoding: null,
      );
    } on ProcessException catch (error) {
      return UnreadFile('git could not be started: ${error.message}');
    }
    if (filtered.exitCode == 0) {
      return CommittedFile.of(filtered.stdout as List<int>);
    }
    // Absent, or there and unreadable: only the second is an unknown.
    final there = await result(['cat-file', '-e', object]);
    if (there != null && there.exitCode != 0) return null;
    return UnreadFile(tailOf('${filtered.stderr}', lines: 5));
  }

  /// The commit this branch's own changes are measured from, for the report.
  ///
  /// The merge-base of HEAD with the default branch, not the default branch's
  /// tip: once main moves on, a diff against its tip would also hold every
  /// golden other people changed there since this branch left it, and list
  /// them as this branch's. [baseRef] overrides the default branch. Of the
  /// candidates that resolve (`origin/HEAD`, `origin/main`, `origin/master`,
  /// `main`, `master`), the newest merge-base wins: an `origin` that is a
  /// stale fork, or a local main nobody pulled, has an older one, and would
  /// hand this branch goldens it merged in from elsewhere. With none, it is
  /// HEAD, so only uncommitted changes count.
  Future<String?> branchBase({String? baseRef}) async {
    final candidates = baseRef != null
        ? [baseRef]
        : [
            ?await run(['symbolic-ref', '--short', 'refs/remotes/origin/HEAD']),
            'origin/main',
            'origin/master',
            'main',
            'master',
          ];
    String? newest;
    for (final ref in candidates) {
      final base = await run(['merge-base', 'HEAD', ref]);
      if (base == null || base.isEmpty) continue;
      if (newest == null ||
          await run(['merge-base', '--is-ancestor', newest, base]) != null) {
        newest = base;
      }
    }
    return newest ?? await run(['rev-parse', 'HEAD']);
  }

  /// The paths whose working-tree content differs from HEAD: staged,
  /// unstaged, or new and not ignored. Such a png has no commit to render.
  Future<Set<String>> dirty() => changedSince('HEAD');

  /// The paths whose working-tree content differs from [base]: committed on
  /// this branch, staged, unstaged, or new and not ignored.
  Future<Set<String>> changedSince(String base) async => {
    ...?await _paths(['diff', '-z', '--name-only', '--no-renames', base, '--']),
    ...?await _paths(['ls-files', '-z', '--others', '--exclude-standard']),
  };

  /// The tracked files [pathspecs] match, from the top level.
  Future<List<String>> trackedFiles(Pathspecs pathspecs) =>
      _matching(const ['ls-files', '-z'], pathspecs);

  /// The tracked and the untracked, unignored files [pathspecs] match.
  Future<List<String>> workingFiles(Pathspecs pathspecs) => _matching(const [
    'ls-files',
    '-z',
    '--cached',
    '--others',
    '--exclude-standard',
  ], pathspecs);

  // The files [listing] lists that [pathspecs] include, less those it
  // excludes, in git's order.
  //
  // The excludes are listed on their own and subtracted, not handed to git
  // as `:(exclude)` beside the includes: git 2.54's `ls-files`, given one
  // include two folders deep and any exclude outside it, lists nothing at
  // all. `git ls-files -- test/golden ':!zzz'` is empty with
  // `test/golden/d.png` tracked and no `zzz` anywhere, while `-- test` and
  // `-- test/golden ':!test/zzz'` list it (2026-12-01). Listing twice uses
  // git's own matching for both, so a glob means what it means to git.
  Future<List<String>> _matching(
    List<String> listing,
    Pathspecs pathspecs,
  ) async {
    final (:including, :excluding) = pathspecs;
    final files = await _paths([...listing, '--', ...including]) ?? [];
    if (excluding.isEmpty) return files;
    final excluded = {
      ...?await _paths([...listing, '--', ...excluding]),
    };
    return [
      for (final file in files)
        if (!excluded.contains(file)) file,
    ];
  }

  // The paths a listing run with `-z` writes, or null when git failed.
  //
  // `-z` ends each path with NUL and writes it as it is. Without it, git
  // quotes a path with a non-ASCII character, octal-escaped, by its default
  // `core.quotePath`: `é.png` is listed as `"\303\251.png"`, which names no
  // file (#9). A path with a newline in it is quoted even with
  // `core.quotePath` off; `-z` covers that too.
  Future<List<String>?> _paths(List<String> args) async {
    final result = await this.result(args);
    if (result == null || result.exitCode != 0) return null;
    return [
      for (final path in (result.stdout as String).split('\x00'))
        if (path.isNotEmpty) path,
    ];
  }
}

Future<ProcessResult?> _start(
  ProcessRunner run,
  List<String> args,
  String dir, {
  Encoding stdoutEncoding = gitOutput,
}) async {
  try {
    return await run(
      'git',
      args,
      workingDirectory: dir,
      stdoutEncoding: stdoutEncoding,
    );
  } on ProcessException {
    return null;
  }
}

String? _stdout(ProcessResult? result) => result == null || result.exitCode != 0
    ? null
    : (result.stdout as String).trim();

List<String> _lines(String? text) => [
  for (final line in (text ?? '').split('\n'))
    if (line.isNotEmpty) line,
];
