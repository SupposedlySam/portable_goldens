import 'dart:io';

/// Moves the file [from] to the path [to], replacing what is there:
/// [File.renameSync], or a stand-in for it in tests.
typedef RenameFile = void Function(File from, String to);

/// Writes [contents] to [file] so that no reader ever sees half of it: into
/// a temporary file beside it, named for this process and moment, then
/// renamed into place, one atomic step.
///
/// Every test file runs in a process of its own and they all read the cache
/// and the report at once, so a plain write would be read half done.
///
/// A rename refused for access is tried again for about a second. Windows
/// refuses one now and then (`Access is denied`, errno 5) while another
/// process has [file] open or is renaming onto it too: six processes
/// opening a store with no manifest yet, all at once, crashed one of them
/// that way on CI (2026-12-03). That passes in milliseconds. A refusal that
/// does not pass, such as a folder the user may not write to, fails after
/// the second, as it would have at once. Either way the temporary file is
/// removed, since `prune` would not know what it was.
///
/// [rename] is for tests.
void writeAtomically(
  File file,
  String contents, {
  RenameFile rename = _rename,
}) {
  final temporary = File(
    '${file.path}.$pid-${DateTime.now().microsecondsSinceEpoch}.tmp',
  )..writeAsStringSync(contents);
  try {
    for (final wait in _waitsAfterRefusal) {
      try {
        rename(temporary, file.path);
        return;
      } on PathAccessException {
        sleep(wait);
      }
    }
    rename(temporary, file.path);
  } finally {
    _removeIfLeft(temporary);
  }
}

// Doubling from 10 ms: 1.27 s in all, over eight tries.
const _waitsAfterRefusal = <Duration>[
  Duration(milliseconds: 10),
  Duration(milliseconds: 20),
  Duration(milliseconds: 40),
  Duration(milliseconds: 80),
  Duration(milliseconds: 160),
  Duration(milliseconds: 320),
  Duration(milliseconds: 640),
];

void _rename(File from, String to) => from.renameSync(to);

void _removeIfLeft(File temporary) {
  try {
    if (temporary.existsSync()) temporary.deleteSync();
  } on FileSystemException {
    // Already gone, or as refused as the rename: nothing more to do.
  }
}
