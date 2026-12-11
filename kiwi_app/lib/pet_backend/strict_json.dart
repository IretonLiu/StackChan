import 'dart:convert';

/// Bounded JSON decoder that rejects duplicate object keys, including escaped
/// aliases. Unlike jsonDecode, it never silently keeps the last duplicate.
Object? decodeStrictJson(String source, {int maxDepth = 32}) {
  if (source.length > 65536) throw const FormatException('JSON too large');
  return _Parser(source, maxDepth).parse();
}

class _Parser {
  _Parser(this.source, this.maxDepth);
  final String source;
  final int maxDepth;
  int position = 0;

  Never _bad() => throw const FormatException('Invalid JSON');
  void _space() {
    while (position < source.length && ' \t\r\n'.contains(source[position])) {
      position++;
    }
  }

  Object? parse() {
    final result = _value(0);
    _space();
    if (position != source.length) _bad();
    return result;
  }

  Object? _value(int depth) {
    if (depth > maxDepth) _bad();
    _space();
    if (position >= source.length) _bad();
    final ch = source[position];
    if (ch == '{') return _object(depth + 1);
    if (ch == '[') return _array(depth + 1);
    if (ch == '"') return _string();
    for (final literal in ['true', 'false', 'null']) {
      if (source.startsWith(literal, position)) {
        position += literal.length;
        return literal == 'null' ? null : literal == 'true';
      }
    }
    final number = RegExp(
      r'-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+\-]?[0-9]+)?',
    ).matchAsPrefix(source, position);
    if (number == null) _bad();
    position = number.end;
    final value = num.tryParse(number.group(0)!);
    if (value == null || !value.isFinite) _bad();
    return value;
  }

  String _string() {
    final start = position++;
    var escaped = false;
    while (position < source.length) {
      final ch = source[position++];
      if (!escaped && ch == '"') {
        final value = jsonDecode(source.substring(start, position));
        if (value is! String) _bad();
        return value;
      }
      if (!escaped && ch == r'\') {
        escaped = true;
      } else {
        escaped = false;
      }
    }
    _bad();
  }

  Map<String, Object?> _object(int depth) {
    position++;
    final result = <String, Object?>{};
    _space();
    if (position < source.length && source[position] == '}') {
      position++;
      return result;
    }
    while (true) {
      _space();
      if (position >= source.length || source[position] != '"') _bad();
      final key = _string();
      if (result.containsKey(key)) _bad();
      _space();
      if (position >= source.length || source[position++] != ':') _bad();
      result[key] = _value(depth);
      _space();
      if (position >= source.length) _bad();
      final delimiter = source[position++];
      if (delimiter == '}') return result;
      if (delimiter != ',') _bad();
    }
  }

  List<Object?> _array(int depth) {
    position++;
    final result = <Object?>[];
    _space();
    if (position < source.length && source[position] == ']') {
      position++;
      return result;
    }
    while (true) {
      result.add(_value(depth));
      _space();
      if (position >= source.length) _bad();
      final delimiter = source[position++];
      if (delimiter == ']') return result;
      if (delimiter != ',') _bad();
    }
  }
}
