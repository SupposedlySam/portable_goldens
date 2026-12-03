#!/usr/bin/env bash
# Runs the README's workflow as a consumer would, end to end.
#
# Builds a small Flutter package in a new git repository, depending on this
# checkout by path, with test/flutter_test_config.dart copied from example/,
# then runs what the README says to run: render and commit a golden,
# prepare, flutter test, report, verify --all, prune. Each must exit 0.
#
# A pass that is silence proves nothing, so it also changes the widget's
# colour without re-rendering the png, and requires that flutter test and
# report then FAIL, and that the failure names this machine's baseline. That
# shows the compare ran against a baseline, not a fallback.
#
# The cache is a temporary folder, never the user's. The consumer depends on
# this checkout from outside its repository, so the baseline build also
# exercises the generated pubspec_overrides.yaml.
#
# The widget imports a generated file that git ignores, as code from
# build_runner would be, so a baseline compiles only if the
# `portable_goldens: setup:` step in the consumer's pubspec runs, with the
# SDK's `dart` on its PATH, before the tests.
#
# With --lfs, the consumer keeps its pngs in Git LFS (`git lfs install
# --local`, `git lfs track '*.png'`), and the run requires that the committed
# png is a pointer, so every step after it reads the image through LFS: the
# throwaway checkout's smudge, the baseline build, the compare. The objects
# stay in the repository's own store; there is no LFS server.
#
# The pubspec also asks for an extra test run by a tag no test carries, so
# every build has a run that matches no test, which `flutter test` exits 79
# for (#7). Every build must still succeed.
#
# A commit whose baseline build fails is built once per `flutter test` run
# (#8): two test files need it, run one after the other, so the second starts
# after the failure is recorded. A new run, and `prepare`, try it again. Its
# setup step counts the builds in a log outside the repository.
#
# A golden whose name has a non-ASCII letter (`dot_é.png`, #9) is listed,
# built and verified under its own name, which git quotes unless asked not to.
#
# What it does not cover: a second machine (the cross-machine claim is the
# key's, and needs two machines), submodules, a shallow clone, and an LFS
# object that has to be downloaded.
set -euo pipefail

lfs=false
case "${1:-}" in
  '') ;;
  --lfs) lfs=true ;;
  *) printf 'usage: %s [--lfs]\n' "$0" >&2; exit 64 ;;
esac

# A path as the Dart tools read it. Git Bash on Windows writes `/d/a/...`,
# which only its own programs understand; `cygpath -m` gives `D:/a/...`,
# which both sides do. Elsewhere a path is already that.
native() {
  if command -v cygpath > /dev/null; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

package="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/portable_goldens_consumer.XXXXXX")"
trap 'rm -rf -- "$work"' EXIT
consumer="$work/consumer"
cache="$work/cache"
export PORTABLE_GOLDENS_CACHE="$(native "$cache")"

step() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nconsumer workflow FAILED: %s\n' "$*" >&2; exit 1; }

step "A consumer package in $consumer"
mkdir -p "$consumer/lib" "$consumer/test"
cat > "$consumer/pubspec.yaml" <<EOF
name: consumer
publish_to: none
environment:
  sdk: ^3.13.0
dependencies:
  flutter:
    sdk: flutter
dev_dependencies:
  flutter_test:
    sdk: flutter
  portable_goldens:
    path: $(native "$package")
portable_goldens:
  setup:
    - dart run tool/generate.dart
  extra_test_runs:
    - [--run-skipped, --tags, goldenDevices]
EOF
mkdir -p "$consumer/tool"
cat > "$consumer/tool/generate.dart" <<'EOF'
import 'dart:io';

void main() => File('lib/dot_shape.g.dart').writeAsStringSync(
  "import 'package:flutter/widgets.dart';\n\nconst dotShape = BoxShape.circle;\n",
);
EOF
cat > "$consumer/lib/dot.dart" <<'EOF'
import 'package:flutter/widgets.dart';

import 'dot_shape.g.dart';

const dotColor = Color(0xFF2196F3);

class Dot extends StatelessWidget {
  const Dot({super.key});

  @override
  Widget build(BuildContext context) => const DecoratedBox(
    decoration: BoxDecoration(color: dotColor, shape: dotShape),
  );
}
EOF
cat > "$consumer/test/dot_test.dart" <<'EOF'
import 'package:consumer/dot.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a dot', (tester) async {
    await tester.pumpWidget(
      const Center(
        child: RepaintBoundary(
          child: SizedBox(width: 64, height: 64, child: Dot()),
        ),
      ),
    );
    await expectLater(
      find.byType(RepaintBoundary).first,
      matchesGoldenFile('goldens/dot.png'),
    );
  });
}
EOF
cp "$package/example/flutter_test_config.dart" "$consumer/test/"
printf '.dart_tool/\nbuild/\npubspec.lock\n*.g.dart\n' > "$consumer/.gitignore"

cd "$consumer"
git init --quiet
git config user.email consumer@example.com
git config user.name Consumer
git config commit.gpgsign false
flutter pub get
dart run tool/generate.dart
git check-ignore --quiet lib/dot_shape.g.dart ||
  fail 'git does not ignore the generated file, so the setup step proves nothing'
if $lfs; then
  git lfs install --local > /dev/null
  git lfs track '*.png' > /dev/null
fi
git add -A
git commit --quiet -m 'a dot'

step 'flutter test --update-goldens, and commit the png'
flutter test --update-goldens
[[ -f test/goldens/dot.png ]] || fail 'no golden was written'
git add -A
git commit --quiet -m 'the golden'
if $lfs; then
  git cat-file -p HEAD:test/goldens/dot.png |
    grep -qx 'version https://git-lfs.github.com/spec/v1' ||
    fail 'the committed png is not an LFS pointer, so LFS was not exercised'
fi

step 'prepare'
dart run portable_goldens:prepare || fail 'prepare'
compgen -G "$cache/*/*/root@*/test/goldens/dot.png" > /dev/null ||
  fail 'no baseline was built under a unit named for the setup step'

step 'flutter test'
flutter test > "$work/test.txt" 2>&1 || { cat "$work/test.txt"; fail 'flutter test'; }
cat "$work/test.txt"

step 'report'
dart run portable_goldens:report || fail 'report'

step 'verify --all'
dart run portable_goldens:verify --all || fail 'verify --all'

step 'A widget change the png does not have must fail, against the baseline'
sed -i.orig 's/0xFF2196F3/0xFFF44336/' lib/dot.dart
grep -q 0xFFF44336 lib/dot.dart || fail 'the colour was not changed'
if flutter test > "$work/changed.txt" 2>&1; then
  cat "$work/changed.txt"
  fail 'flutter test passed with a widget the golden does not show'
fi
grep -q "this machine's baseline" "$work/changed.txt" ||
  { cat "$work/changed.txt"; fail 'the failure did not compare with a baseline'; }
if dart run portable_goldens:report; then
  fail 'report exited 0 after a failed golden'
fi
mv lib/dot.dart.orig lib/dot.dart

step 'flutter test passes again'
flutter test || fail 'flutter test after restoring the widget'

step 'verify --restored: a revert, code and png together, is verified'
sed -i.orig 's/0xFF2196F3/0xFFF44336/' lib/dot.dart && rm lib/dot.dart.orig
flutter test --update-goldens > /dev/null || fail 'flutter test --update-goldens, red'
git add -A
git commit --quiet -m 'a red dot'
git revert --no-edit HEAD > /dev/null
dart run portable_goldens:verify --all --restored > "$work/revert.txt" 2>&1 ||
  { cat "$work/revert.txt"; fail 'verify --restored failed a true revert'; }
cat "$work/revert.txt"
grep -q 'and draws what it drew' "$work/revert.txt" ||
  fail 'verify --restored did not find the revert, so it checked nothing'

step 'verify --restored: a png put back without its code is a stale restore'
reverted="$(git rev-parse HEAD)"
sed -i.orig 's/0xFF2196F3/0xFFF44336/' lib/dot.dart && rm lib/dot.dart.orig
flutter test --update-goldens > /dev/null || fail 'flutter test --update-goldens, red again'
git add -A
git commit --quiet -m 'red again'
git checkout "$reverted" -- test/goldens/dot.png
git commit --quiet -m 'put the blue png back, and not the code'
# The problem #3 names: the tests pass, since the baseline is this commit.
flutter test > /dev/null 2>&1 || fail 'flutter test failed a restore; the premise moved'
if dart run portable_goldens:verify --all --restored > "$work/stale.txt" 2>&1; then
  cat "$work/stale.txt"
  fail 'verify --restored passed a png put back without its code'
fi
cat "$work/stale.txt"
grep -q 'STALE RESTORE test/goldens/dot.png' "$work/stale.txt" ||
  fail 'verify --restored failed, but not as a stale restore'
git reset --quiet --hard "$reverted"

step 'A failed build fails the rest of its flutter test run without building again (#8)'
attempts="$work/attempts.log"
cp tool/generate.dart "$work/generate.dart"
cat > tool/generate.dart <<DART
import 'dart:io';

void main() {
  File('$(native "$attempts")').writeAsStringSync('build\n', mode: FileMode.append);
  stderr.writeln('this commit does not build');
  exitCode = 1;
}
DART
for name in two three; do
  sed "s#goldens/dot.png#goldens/dot_$name.png#; s#'a dot'#'dot $name'#" \
    test/dot_test.dart > "test/dot_${name}_test.dart"
done
flutter test --update-goldens test/dot_two_test.dart test/dot_three_test.dart > /dev/null ||
  fail 'flutter test --update-goldens, two more dots'
git add -A
git commit --quiet -m 'two more dots, at a commit whose setup step fails'
# The working tree builds; only the commit's checkout runs the failing step.
cp "$work/generate.dart" tool/generate.dart
attempted() { if [[ -f "$attempts" ]]; then wc -l < "$attempts" | tr -d ' '; else echo 0; fi; }
# One file at a time, so the second starts after the first recorded the
# failure: the case that used to build again.
if flutter test --concurrency=1 test/dot_two_test.dart test/dot_three_test.dart \
  > "$work/failing.txt" 2>&1; then
  cat "$work/failing.txt"
  fail 'flutter test passed with a baseline that cannot be built'
fi
failures="$(grep -c 'could not build the baselines of commit' "$work/failing.txt" || true)"
grep -A2 'could not build the baselines of commit' "$work/failing.txt" || true
[[ "$failures" -ge 2 ]] ||
  { cat "$work/failing.txt"; fail "$failures test file(s) named the failed build, not both"; }
[[ "$(attempted)" == 1 ]] ||
  { cat "$work/failing.txt"; fail "one flutter test run built the failing commit $(attempted) times"; }
if flutter test --concurrency=1 test/dot_two_test.dart > /dev/null 2>&1; then
  fail 'the next flutter test run passed'
fi
[[ "$(attempted)" == 2 ]] || fail "the next flutter test run did not build again ($(attempted))"
if dart run portable_goldens:prepare > /dev/null 2>&1; then
  fail 'prepare passed with a baseline that cannot be built'
fi
[[ "$(attempted)" == 3 ]] || fail "prepare did not build again ($(attempted))"
git reset --quiet --hard "$reverted"

step 'A golden whose name has a non-ASCII letter is named as it is (#9)'
sed "s#goldens/dot.png#goldens/dot_é.png#; s#'a dot'#'a dot, é'#" \
  test/dot_test.dart > test/dot_accent_test.dart
flutter test --update-goldens test/dot_accent_test.dart > /dev/null ||
  fail 'flutter test --update-goldens, dot_é'
git add -A
git commit --quiet -m 'a golden named dot_é'
dart run portable_goldens:verify --all > "$work/accent.txt" 2>&1 ||
  { cat "$work/accent.txt"; fail 'verify --all failed a golden named dot_é'; }
cat "$work/accent.txt"
# Matched without the letter itself: on Windows the Dart tools may write it
# in the console's code page. Quoted, git's way, the name starts with `"`.
grep -Eq 'verified +test/goldens/dot_[^ "]{1,2}\.png ' "$work/accent.txt" ||
  fail 'verify --all did not verify dot_é.png under its own name'
compgen -G "$cache/*/$(git rev-parse HEAD)/root@*/test/goldens/dot_*.png" > /dev/null ||
  fail 'no baseline of dot_é.png was built'
flutter test test/dot_accent_test.dart > "$work/accent_test.txt" 2>&1 ||
  { cat "$work/accent_test.txt"; fail 'flutter test failed dot_é.png'; }

step 'prune --dry-run, then prune'
dart run portable_goldens:prune --dry-run || fail 'prune --dry-run'
dart run portable_goldens:prune || fail 'prune'

if $lfs; then
  printf '\nconsumer workflow passed, with the pngs in Git LFS.\n'
else
  printf '\nconsumer workflow passed.\n'
fi
