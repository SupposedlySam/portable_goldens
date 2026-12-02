import 'package:flutter_test/flutter_test.dart';
import 'package:portable_goldens/src/cli/argument_parser.dart';
import 'package:portable_goldens/src/cli/cli_option.dart';

void main() {
  const goldens = ValueOption(
    name: 'goldens',
    valueName: 'pathspec',
    help: 'which pngs',
    defaultValue: 'default/**',
  );
  const json = FlagOption(name: 'json', help: 'as json');
  const days = ValueOption(
    name: 'days',
    valueName: 'n',
    help: 'how many',
    defaultValue: 'none',
    check: _positive,
  );
  const paths = ValueOption(
    name: 'paths',
    valueName: 'glob',
    help: 'which',
    defaultValue: 'all',
    check: _positive,
    repeatable: true,
  );
  const parser = ArgumentParser([goldens, json, days, paths]);

  Parsed parsed(List<String> args) => parser.parse(args) as Parsed;

  String error(List<String> args) => switch (parser.parse(args)) {
    UsageError(:final message) => message,
    final other => fail('expected a usage error, got $other'),
  };

  test('nothing given: every default', () {
    final arguments = parsed(const []).arguments;
    expect(arguments.value(goldens), 'default/**');
    expect(arguments.flag(json), isFalse);
  });

  test('a value as the next argument or after =, and a flag', () {
    expect(parsed(['--goldens', 'a/**']).arguments.value(goldens), 'a/**');
    expect(parsed(['--goldens=a=b']).arguments.value(goldens), 'a=b');
    expect(parsed(['--json']).arguments.flag(json), isTrue);
    final both = parsed(['--json', '--goldens', 'x']).arguments;
    expect(both.flag(json), isTrue);
    expect(both.value(goldens), 'x');
  });

  test('--help or -h anywhere wins over everything else', () {
    expect(parser.parse(['--goldens', 'x', '--help']), isA<HelpRequested>());
    expect(parser.parse(['--nonsense', '-h']), isA<HelpRequested>());
  });

  test('each malformed command line says what is wrong', () {
    expect(error(['--nope']), 'unknown option --nope');
    expect(error(['stray']), 'unexpected "stray"');
    expect(error(['--goldens']), '--goldens needs a value');
    expect(error(['--goldens=']), '--goldens needs a value');
    expect(error(['--json=yes']), '--json takes no value');
    expect(
      error(['--goldens', 'a', '--goldens', 'b']),
      '--goldens is given twice',
    );
  });

  test('a repeatable option keeps every value, in order, each checked; its '
      'default when absent', () {
    expect(
      parsed(['--paths', '3', '--json', '--paths=1', '--paths', '2']).arguments
          .values(paths),
      ['3', '1', '2'],
    );
    expect(parsed(const []).arguments.values(paths), ['all']);
    expect(
      error(['--paths', '1', '--paths', 'x']),
      '--paths must be positive, not "x"',
    );
    expect(paths.synopsis, '--paths <glob>...');
    expect(paths.described, 'which (default: all; may be repeated)');
    expect(goldens.described, 'which pngs (default: default/**)');
  });

  test('a value its option checks is a usage error when wrong, either way it '
      'is given; the default is not checked', () {
    expect(error(['--days', '0']), '--days must be positive, not "0"');
    expect(error(['--days=x']), '--days must be positive, not "x"');
    expect(parsed(['--days', '3']).arguments.value(days), '3');
    expect(parsed(const []).arguments.value(days), 'none');
  });
}

String? _positive(String value) =>
    (int.tryParse(value) ?? 0) > 0 ? null : 'must be positive';
