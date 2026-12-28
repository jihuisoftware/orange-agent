import 'dart:convert';

import 'project_location.dart';

typedef CompilerEdit = ({String before, String after});

/// A candidate for the existing local patch editor. Never interpret compiler
/// message text as code. The only inserted tokens come from these allowlists.
CompilerEdit? compilerDraft(
  String language,
  String text,
  List<CompilerHint> hints,
) {
  if (hints.isEmpty) return null;
  final hint = hints.first;
  if (hints.length != 1 &&
      !(language == 'dart' &&
          hints.length == 2 &&
          hints.last.line == hint.line &&
          hints.every((e) => e.code == 'argument_type_not_assignable'))) {
    return null;
  }
  final lines = const LineSplitter().convert(text);
  final index = hint.line - 1;
  if (index < 0 || index >= lines.length || hint.column < 1) return null;
  final line = lines[index];
  if (line.length > 512 ||
      hint.column > line.length + 1 ||
      RegExp(r'[^\x20-\x7e]').hasMatch(line)) {
    return null;
  }

  CompilerEdit? edit(String before, String after) {
    if (before == after ||
        before.trim().isEmpty ||
        text.indexOf(before) != text.lastIndexOf(before) ||
        !text.contains(before)) {
      return null;
    }
    return (before: before, after: after);
  }

  switch (language) {
    case 'python':
      if (hint.code != 'SyntaxError' ||
          !hint.detail.contains("'(' was never closed") ||
          !RegExp(r'^ +return +[a-zA-Z0-9_ (),+*/.%-]+$').hasMatch(line)) {
        return null;
      }
      final stack = <int>[];
      for (var i = 0; i < line.length; i++) {
        if (line[i] == '(') stack.add(i);
        if (line[i] == ')') {
          if (stack.isEmpty) return null;
          stack.removeLast();
        }
      }
      if (stack.length != 1 ||
          stack.single + 1 != hint.column ||
          !RegExp(r'[a-zA-Z0-9_)]$').hasMatch(line.trimRight()) ||
          (index + 1 < lines.length && lines[index + 1].startsWith(' '))) {
        return null;
      }
      return edit(line, '${line.trimRight()})');

    case 'typescript':
      if (hint.code != 'TS2322' ||
          index == 0 ||
          index + 1 >= lines.length ||
          !RegExp(r'^ +return [a-zA-Z0-9_ (),+*/.%-]+;$').hasMatch(line) ||
          lines[index + 1].trim() != '}') {
        return null;
      }
      final type = RegExp(
        r"^Type '(number|string|boolean)' is not assignable to type '(number|string|boolean)'\.?$",
      ).firstMatch(hint.detail);
      final declaration = lines[index - 1];
      if (type == null ||
          declaration.length > 512 ||
          !RegExp(
            r'^(?:export )?function [a-zA-Z_]\w*\([\w :,]*\): (?:number|string|boolean) \{$',
          ).hasMatch(declaration) ||
          !declaration.endsWith('): ${type[2]} {')) {
        return null;
      }
      return edit(
        declaration,
        declaration.replaceFirst('): ${type[2]} {', '): ${type[1]} {'),
      );

    case 'dart':
      // A conflicting contextual return type can make min/max infer Never.
      // Require diagnostics on both arguments, with the same numeric type.
      if (hints.length == 2) {
        if (!lines.any(
          (s) =>
              s.trim() == "import 'dart:math';" ||
              s.trim() == 'import "dart:math";',
        )) {
          return null;
        }
        final signature = RegExp(
          r'^(String|bool) [a-zA-Z_]\w*\([\w ,]*\) => (?:min|max)\((\w+(?:\.\d+)?), *(\w+(?:\.\d+)?)\);$',
        ).firstMatch(line);
        if (signature == null) return null;
        final numeric = RegExp(
          r"^The argument type '(int|double|num)' can't be assigned to the parameter type 'Never'\.$",
        ).firstMatch(hint.detail.trim())?[1];
        if (numeric == null || hint.detail.trim() != hints.last.detail.trim()) {
          return null;
        }
        final first = line.indexOf('(', line.indexOf('=>')) + 1;
        final second = line.indexOf(
          signature[3]!,
          line.indexOf(',', first) + 1,
        );
        if (hint.column != first + 1 || hints.last.column != second + 1) {
          return null;
        }
        return edit(line, line.replaceFirst(signature[1]!, numeric));
      }
      if (hint.code != 'return_of_invalid_type' ||
          !RegExp(
            r'^(?:String|int|bool|double|num) [a-zA-Z_]\w*\([\w ,]*\) => [\w (),+*/.%-]+;$',
          ).hasMatch(line)) {
        return null;
      }
      final type = RegExp(
        r"^A value of type '(String|int|bool|double|num)' can't be returned from (?:the )?(?:function|method) '(\w+)' because it has a return type of '(String|int|bool|double|num)'",
      ).firstMatch(hint.detail);
      if (type == null || !line.startsWith('${type[3]} ${type[2]}(')) {
        return null;
      }
      return edit(line, line.replaceFirst(type[3]!, type[1]!));

    case 'rust':
      if (hint.code != 'E0308' ||
          !RegExp(
            r'^(?:pub )?fn [a-zA-Z_]\w*\([\w :,]*\) *-> *\w+ *\{[\w (),+*/.%-]+\}$',
          ).hasMatch(line)) {
        return null;
      }
      const types = r'(bool|[iu](?:8|16|32|64|128|size)|f32|f64)';
      final type = RegExp('expected `$types`, found `$types`')
          .firstMatch(hint.detail);
      if (type == null) return null;
      final start = line.indexOf('->') + 2;
      final brace = line.indexOf('{', start);
      if (line.substring(start, brace).trim() != type[1] ||
          hint.column <= brace) {
        return null;
      }
      return edit(line, line.replaceFirst(type[1]!, type[2]!, start));
    default:
      return null;
  }
}
