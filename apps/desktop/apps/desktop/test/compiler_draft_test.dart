import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/compiler_draft.dart';
import 'package:orange_desktop/project_location.dart';

void main() {
  test('reject ambiguous Python lines, unrelated syntax errors and misplaced spans', () {
    const line = '    return (base + discount';
    CompilerHint hint(int column, [String detail = "'(' was never closed"]) =>
        (line: 1, column: column, code: 'SyntaxError', detail: detail);
    final col = line.indexOf('(') + 1;
    expect(compilerDraft('python', line, [hint(col)])?.after, '$line)');
    expect(compilerDraft('python', '$line\n$line', [hint(col)]), isNull);
    expect(compilerDraft('python', line, [hint(col + 1)]), isNull);
    expect(
      compilerDraft('python', line, [hint(col, 'invalid syntax')]),
      isNull,
    );
    expect(compilerDraft('python', '$line\n    + extra', [hint(col)]), isNull);
  });

  test('Dart contextual type needs matching numeric evidence at both arguments', () {
    const line = 'bool pick(int price, int fee) => max(price, fee);';
    const file = "import 'dart:math';\n$line";
    CompilerHint hint(int column, [String type = 'int']) => (
      line: 2,
      column: column,
      code: 'argument_type_not_assignable',
      detail:
          "The argument type '$type' can't be assigned to the parameter type 'Never'.",
    );
    final first = hint(line.lastIndexOf('price') + 1);
    final end = line.lastIndexOf('fee') + 1;
    expect(
      compilerDraft('dart', file, [first, hint(end)])?.after,
      line.replaceFirst('bool', 'int'),
    );
    expect(compilerDraft('dart', file, [first]), isNull);
    expect(compilerDraft('dart', file, [first, hint(end + 1)]), isNull);
    expect(compilerDraft('dart', file, [first, hint(end, 'double')]), isNull);
    expect(compilerDraft('dart', '\n$line', [first, hint(end)]), isNull);
  });

  test(
    'no code is imported from an unsupported type or an unrelated assignment',
    () {
      const function = 'function read(x: number): string {\n  return x;\n}';
      CompilerHint hint(String type) => (
        line: 2,
        column: 3,
        code: 'TS2322',
        detail: "Type '$type' is not assignable to type 'string'.",
      );
      expect(
        compilerDraft('typescript', function, [hint('UserDefinedType')]),
        isNull,
      );
      expect(
        compilerDraft(
          'typescript',
          function.replaceFirst('return', 'const a ='),
          [hint('number')],
        ),
        isNull,
      );
      expect(
        compilerDraft('typescript', function, [
          hint('number'),
          hint('boolean'),
        ]),
        isNull,
      );
    },
  );
}
