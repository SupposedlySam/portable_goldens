## 0.6.4

A baseline build no longer outlives the test process that started it.
([#10](https://github.com/SupposedlySam/portable_goldens/issues/10))

- A build runs `flutter test` as a child of a test process. When that test process was killed
  mid-build (by a test runner, an agent, a CI timeout), its `flutter test` ran on with nobody
  waiting for it. Once a later build swept its checkout away as a killed build's leftovers, it
  could hang in the deleted folder for good: one was found after seven days.
- A build's processes (`pub get`, the setup steps, every `flutter test` run) now run under a small
  watchdog, run by the SDK's own `dart`. The test process holds a pipe to it and never writes it.
  However the test process ends, SIGKILL included, the pipe closes, and the watchdog stops the
  build's process with every process under it: `taskkill /t` on Windows, a `ps` walk elsewhere.
- Killing `flutter test` itself does not end its test processes: they outlived it (measured), and
  so would their builds. In a test process, the watchdog also checks every 5 seconds that the
  `flutter test` process of the run is still there, by its pid and start time, and stops the
  build when it is not. The commands, which run in no `flutter test`, have the pipe alone.
- A build's output and exit codes are as before, except that a process killed by a signal is
  reported as exiting 128 plus the signal's number, as a shell reports it.

## 0.6.3

A golden whose path has a non-ASCII letter, such as `test/goldens/é.png`, is named as it is.
([#9](https://github.com/SupposedlySam/portable_goldens/issues/9))

- git quotes such a path in what it lists, by its default `core.quotePath`: `é.png` came back as
  `"\303\251.png"`, which names no file. `prepare`, `report` and `verify` then left the golden
  out or reported it as having no commit, and a branch that changed it did not list it. Every
  listing now asks git for paths as they are (`-z`).
- Everything git writes is read as UTF-8, which is what it writes, on Windows too. In the
  system's encoding, a repository in a folder such as `C:\Users\José` had a top level that did
  not exist.

Also fixed, on Windows: when several test processes open a new machine's cache at once, one of
them could crash with `PathAccessException: Cannot rename file ... manifest.json (Access is
denied)`. Windows refuses such a rename for a moment while another process renames onto the same
file. The rename is now tried again for about a second.

## 0.6.2

A commit whose baseline build failed is built once per `flutter test` run, not once per test file.
([#8](https://github.com/SupposedlySam/portable_goldens/issues/8))

- `flutter test` runs each test file in a process of its own. A test file that started after a
  build had failed treated the failure as stale and built the commit again, so every test file
  that needed it rebuilt it, one after another under the lock, and the files waiting behind them
  hit the test timeout. The failure is now recorded with the run it happened in, and every later
  golden of that run fails at once with it, its command and output included.
- The next `flutter test` run, and `prepare`, build the commit again, as before.

## 0.6.1

An extra test run that matches no test no longer fails the build.
([#7](https://github.com/SupposedlySam/portable_goldens/issues/7))

- With `extra_test_runs: [[--tags, <tag>]]`, a commit whose test files (or the ones near its
  goldens, since 0.5.0) hold no test with the tag made `flutter test` exit 79, and the build
  failed, though the default run had drawn every golden. Exit 79 from an extra run now means the
  run drew nothing. A golden only that run draws is still caught, as unwritten.
- A run that exits 79 otherwise (the default run) says that no test matched its selectors,
  instead of blaming the pngs the build deletes.

## 0.6.0

`verify --restored` checks, on any machine, that a png put back to older bytes is still what its
code draws. ([#3](https://github.com/SupposedlySam/portable_goldens/issues/3))

- A png restored to the bytes an older commit introduced (`git checkout <old> -- x.png`) makes the
  restoring commit its baseline, and every machine passes it whatever the png shows; plain
  `verify` noticed only on the machine that rendered it. `--restored` finds restores from git
  alone, renders the restoring commit and the oldest commit with those bytes on this machine, and
  compares the two renders: equal is verified (a true revert), different is a STALE RESTORE,
  which means the same on every machine. Other goldens are counted as not a restore, and not
  built. See [Restores](README.md#restores).
- Plain `verify` names a MISMATCH whose png is a restore a stale restore, with the commit it put
  back (`restoredFrom` in `--json`), instead of suggesting the png was committed before its code.
- `verify --json` writes `mode`: `committed`, or `restored` with `--restored`, whose checks carry
  the new results `restoreVerified`, `staleRestore` and `notARestore`. The version stays 1:
  plain `verify` writes no new result, and `--restored` output is new.
- New in the `baselines.dart` API, all additive: `GitRepo.historyOf`, `Restore`, `BlobChange`,
  `MachineGoldens.restoreOf` and `renderOf`, `GoldenVerifier.verify`'s `restored:`, and the
  checks `RestoreVerified`, `StaleRestore` and `NotARestore`; `Mismatch.restoredFrom`.

## 0.5.0

A baseline build runs only the test files near the goldens its commit changed.
([#5](https://github.com/SupposedlySam/portable_goldens/issues/5))

- A commit's baselines are needed for the pngs it added or modified, since each golden's baseline
  is the render of the commit that last changed it. The build now runs the marked test files whose
  folder is such a png's folder or a parent of it, instead of every marked file. When that leaves
  one of the commit's pngs unwritten, the build runs every file after all, in the same build. See
  [Narrowed builds](README.md#narrowed-builds).
- A narrowed build's `.complete` is format 3, a full one format 2. When a golden is needed from a
  narrowed build that did not draw it, the commit is built again in full. 0.4.0 and before read
  format 3 as unknown and rebuild the folder, so going back a version costs a rebuild, never a
  wrong baseline.
- `MachineGoldens.build` takes the goldens it is asked for (`goldens:`), and `prepare` passes
  them, so it rebuilds a narrowed commit that lacks one before it says every baseline is in place.
- New in the `baselines.dart` API, all additive: `GitRepo.changedIn`, `BaselineBuilder.build`'s
  `narrow:` (default true), `Built.narrowed`, `CommitBaselines.fill`'s `replacingNarrowed:`.

## 0.4.0

Fallbacks are visible, can be made to fail, and can go to a project's own comparator.
([#4](https://github.com/SupposedlySam/portable_goldens/issues/4),
[#6](https://github.com/SupposedlySam/portable_goldens/issues/6))

- `report` lists the goldens that passed against the committed images because machine baselines
  did not apply, one line per reason in text and each golden under `fellBack` in `--json`. Before,
  a fallback that passed was in no report, so a run that fell back looked like one that checked
  machine baselines. A failure or branch change against the committed image carries the same
  `fallback` code, and every new entry says what decided it (`decidedBy`).
- `PORTABLE_GOLDENS_REQUIRE_MACHINE_BASELINES=1` fails each golden that falls back, naming the
  reason, and makes an `install()` that cannot install throw, as `strict: true` does. A baseline
  build's own run is exempt.
- `PortableGoldenComparator.install(delegateFallbacks: true)` wraps a `LocalFileComparator`
  subclass already in place instead of leaving it alone: machine baselines decide where they
  apply, and every fallback, and `--update-goldens`, goes to that comparator.
- `FallbackReason.code` is the reason as a stable word, e.g. `shallowClone`.
- `GoldenOutcome` has a new value, `fellBack`: a `switch` over it needs a case.

## 0.3.0

Every baseline is rebuilt once after the upgrade, since the builds of 0.2.0 and before may lack
goldens (below).
([#2](https://github.com/SupposedlySam/portable_goldens/issues/2))

- A baseline build deletes the commit's pngs under `test/` before its tests. A comparator that
  keeps a png it renders the same, such as a commit's own from before this package was adopted,
  left those goldens untouched, so the build did not take them and they failed as not written:
  254 of them in one repository. A test that reads a png under `test/` as input now fails in the
  build: keep such inputs elsewhere, in `assets/` say.
- `.complete` records the format of the build that wrote the folder, and a folder from an older
  format is rebuilt in place.
- `extra_test_runs:` in the pubspec's `portable_goldens:` block lists the arguments of more
  `flutter test --update-goldens` runs of the same files, after the default one: for goldens the
  default run leaves out, such as tests tagged and skipped unless asked for
  (`[--run-skipped, --tags, goldenDevices]`). They are part of the baseline's name in the cache,
  as the markers are; a configuration of markers alone keeps its 0.2.0 name.
- `--goldens` may be given more than once, and `:!<glob>` (or `:^<glob>`) and `:(exclude)<glob>`
  leave pngs out. Excludes alone subtract from the default `**/goldens/**/*.png`, so a nightly
  `prepare` on one OS can leave out the goldens another renders. Other pathspec magic exits 64.
- `prepare` says "1 golden", not "1 goldens".
- Breaking, in `package:portable_goldens/baselines.dart`: `MachineGoldens.missing`, `goldens` and
  `changedByBranch`, and `GoldenVerifier.verify`, take a `GoldenPaths` in place of a pathspec
  string (`GoldenPaths.conventional` is the default, and `GoldenPaths.parse` reads `--goldens`
  values). `GitRepo.trackedFiles` and `workingFiles` take `Pathspecs`, from
  `PackageLocation.pathspecs`. `PortableGoldenComparator` is unchanged.

## 0.2.0

- `golden_test_markers:` in the pubspec's `portable_goldens:` block lists more markers a baseline
  build finds golden test files by, beside `matchesGoldenFile`. A test that draws through a
  wrapper, such as alchemist's `goldenTest`, never says `matchesGoldenFile` in its own file, and
  its goldens could not be built. The markers are part of the baseline's name in the cache, as
  the setup steps are, so a build that ran without them is not reused. A golden a build did not
  write fails naming the markers it ran by and this key.
  ([#1](https://github.com/SupposedlySam/portable_goldens/issues/1))
- The README and `llms.txt` no longer say alchemist's `goldenTest` takes the compare back. With
  its default `diffThreshold` of 0 it compares through the installed comparator; above 0 it throws
  `UnsupportedError`.
- Breaking, in `package:portable_goldens/baselines.dart`: `BuildConfig` reads the pubspec's
  `portable_goldens:` block, in place of `SetupSteps.read` and `SetupSteps.parse`, and names the
  cache unit, in place of `SetupSteps.unitOf`. `BaselineBuilder` takes a `config` in place of
  `setup` and `goldenTestMarker`, and `MachineGoldens` no longer takes a `goldenTestMarker`.
  `configKey` and `defaultGoldenTestMarker` are exported from the same library as before.
  `PortableGoldenComparator` and the commands are unchanged.

## 0.1.0

- `PortableGoldenComparator`: compares each golden exactly against this machine's render of the
  commit that last changed it, built on demand in a temporary git worktree and cached per user.
- `install()` replaces only `flutter test`'s own `LocalFileComparator`, says once on stderr when
  another comparator is in place, and with `strict: true` throws instead.
- A png that differs from HEAD compares exactly with itself in the working tree; a golden the
  branch changed is reported with its diff against what it was before the branch.
- `prepare` builds missing baselines; `report` lists failed and branch-changed goldens, and
  `report --json` writes them for tools. Every `--json` document carries its `schema` and
  `version`. Every command takes `--help`.
- `verify` checks that each committed png is what its own commit draws on this machine, with the
  compare `matchesGoldenFile` uses, and keeps the images of a mismatch. `--all` checks every
  tracked golden; `--json` writes the checks for tools. A failure against this machine's baseline
  points at it.
- A golden compared with its committed image says why with a typed `FallbackReason`
  (`SessionFallback`, `GoldenFallback`, `CheckoutFailed`), which prints as a phrase.
- `prune` removes the baselines nobody needs: ones unused for 30 days (`--older-than`), in any
  repository and under any machine key, and ones of commits no branch, tag or checkout of the
  repository has, once unused for a day. A commit the repository does not have goes by age alone,
  the cache being shared. `--dry-run` removes nothing. Reading a baseline and opening the store
  record their use, as modification times.
- A baseline build checks out the commit's submodules, and gives its checkout the path
  dependencies outside the repository, by absolute path in a generated `pubspec_overrides.yaml`,
  as this machine resolves them. It runs none of the repository's git hooks.
- Goldens in Git LFS: a commit's png is read through the commit's own filters, so it is the image
  wherever `git lfs` is installed. A pointer is never compared: the test fails naming it, and
  `verify` reports it as not checked. `GitRepo.show` and `MachineGoldens.committedImage` return a
  `CommittedFile`: the bytes, or an `UnknownFile` (`LfsPointer`, `UnreadFile`) saying why not.
  CI runs the README's workflow with the pngs in Git LFS on each OS.
- Runs on macOS, Linux and Windows, all three checked in CI. On Windows a setup step is the one
  line of a batch file, so a literal `%` is written `%%`.
- Setup steps: `portable_goldens: setup:` in the package's `pubspec.yaml` lists commands (a
  `build_runner` build, `flutter gen-l10n`) that a baseline build runs after `flutter pub get`,
  so ignored generated code exists in its checkout. Their hash is part of the baseline's folder
  name, and a configuration that cannot be read fails with `SetupConfigError` naming the file.
