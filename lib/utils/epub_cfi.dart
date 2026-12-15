import 'dart:math' as math;

/// Numeric CFI paths shared by reference matching and the alternate outline.
abstract final class EpubCfi {
  static (List<int>, List<int>)? bounds(String locator) {
    if (!locator.startsWith('epubcfi(') || !locator.endsWith(')')) return null;
    final value = _stripCfiAssertions(locator.substring(8, locator.length - 1));
    final separator = value.lastIndexOf('!');
    if (separator < 0) {
      final steps = parsePath(value);
      return steps == null ? null : (steps, steps);
    }
    if (separator == 0 || separator == value.length - 1) return null;
    final package = value.substring(0, separator);
    final content = value.substring(separator + 1);
    final packageSteps = parsePath(package);
    if (packageSteps == null) return null;
    final comma = content.split(',');
    if (comma.length == 1) {
      final steps = parsePath(content);
      if (steps == null) return null;
      final position = <int>[...packageSteps, ...steps];
      return (position, position);
    }
    if (comma.length != 3) return null;
    final parent = parsePath(comma[0]);
    final start = parsePath(comma[1]);
    final end = parsePath(comma[2]);
    if (parent == null || start == null || end == null) return null;
    final prefix = <int>[...packageSteps, ...parent];
    return (<int>[...prefix, ...start], <int>[...prefix, ...end]);
  }

  static String _stripCfiAssertions(String value) {
    final result = StringBuffer();
    var assertion = false;
    var escaped = false;
    for (final char in value.split('')) {
      if (assertion) {
        if (escaped) {
          escaped = false;
        } else if (char == '^') {
          escaped = true;
        } else if (char == ']') {
          assertion = false;
        }
      } else if (char == '[') {
        assertion = true;
      } else {
        result.write(char);
      }
    }
    if (assertion || escaped) return '';
    return result.toString();
  }

  static List<int>? parsePath(String path) {
    if (path.isEmpty) return null;
    final result = <int>[];
    var offset = 0;
    final pattern = RegExp(r'/([0-9]+)(?::([0-9]+))?');
    while (offset < path.length) {
      final match = pattern.matchAsPrefix(path, offset);
      if (match == null) return null;
      final stepValue = int.parse(match[1]!);
      result.add(stepValue);
      if (match[2] != null) {
        if (stepValue.isEven) return null;
        if (offset + match[0]!.length != path.length) return null;
        result.add(int.parse(match[2]!));
      }
      offset += match[0]!.length;
    }
    return result.isEmpty ? null : result;
  }

  static int compare(List<int> a, List<int> b) {
    for (var i = 0; i < math.min(a.length, b.length); i++) {
      final c = a[i].compareTo(b[i]);
      if (c != 0) return c;
    }
    return a.length.compareTo(b.length);
  }
}
