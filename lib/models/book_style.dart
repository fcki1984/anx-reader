import 'dart:convert';

class BookStyle {
  double fontSize;
  String fontFamily;
  double fontWeight;
  double lineHeight;
  double letterSpacing;
  double wordSpacing;
  double paragraphSpacing;
  double sideMargin;
  double topMargin;
  double bottomMargin;
  double indent;
  int maxColumnCount;
  double headingFontSize;
  double columnThreshold;

  BookStyle({
    this.fontSize = 1.4,
    this.fontFamily = 'Arial',
    this.fontWeight = 400,
    this.lineHeight = 1.8,
    this.letterSpacing = 0.0,
    this.wordSpacing = 0.0,
    this.paragraphSpacing = 1.0,
    this.sideMargin = 6.0,
    this.topMargin = 90.0,
    this.bottomMargin = 50.0,
    this.indent = 0,
    this.maxColumnCount = 0,
    this.headingFontSize = 1.0,
    this.columnThreshold = 720.0,
  });

  BookStyle copyWith({
    double? fontSize,
    String? fontFamily,
    double? fontWeight,
    double? lineHeight,
    double? letterSpacing,
    double? wordSpacing,
    double? paragraphSpacing,
    double? sideMargin,
    double? topMargin,
    double? bottomMargin,
    double? indent,
    int? maxColumnCount,
    double? headingFontSize,
    double? columnThreshold,
  }) {
    return BookStyle(
      fontSize: fontSize ?? this.fontSize,
      fontFamily: fontFamily ?? this.fontFamily,
      fontWeight: fontWeight ?? this.fontWeight,
      lineHeight: lineHeight ?? this.lineHeight,
      letterSpacing: letterSpacing ?? this.letterSpacing,
      wordSpacing: wordSpacing ?? this.wordSpacing,
      paragraphSpacing: paragraphSpacing ?? this.paragraphSpacing,
      sideMargin: sideMargin ?? this.sideMargin,
      topMargin: topMargin ?? this.topMargin,
      bottomMargin: bottomMargin ?? this.bottomMargin,
      indent: indent ?? this.indent,
      maxColumnCount: maxColumnCount ?? this.maxColumnCount,
      headingFontSize: headingFontSize ?? this.headingFontSize,
      columnThreshold: columnThreshold ?? this.columnThreshold,
    );
  }

  Map<String, Object> toMap() {
    return {
      'fontSize': fontSize,
      'fontFamily': fontFamily,
      'fontWeight': fontWeight,
      'lineHeight': lineHeight,
      'letterSpacing': letterSpacing,
      'wordSpacing': wordSpacing,
      'paragraphSpacing': paragraphSpacing,
      'sideMargin': sideMargin,
      'topMargin': topMargin,
      'bottomMargin': bottomMargin,
      'indent': indent,
      'maxColumnCount': maxColumnCount,
      'headingFontSize': headingFontSize,
      'columnThreshold': columnThreshold,
    };
  }

  String toJson() => jsonEncode(toMap());

  // Read legacy numeric strings and integers per property. A partial style
  // received during sync must not reset unrelated properties on this device.
  static Map<String, Object> validFields(String json,
      {bool legacyDefaults = false}) {
    final dynamic data;
    try {
      data = jsonDecode(json);
    } on FormatException {
      // The old writer interpolated this name without escaping it. Repair
      // only that one value in its known location, then parse the whole JSON.
      final match = RegExp(r'"fontFamily"\s*:\s*"(.*)"\s*,\s*"fontWeight"\s*:')
          .firstMatch(json);
      if (match == null) return {};
      final escaped = jsonEncode(match[1]);
      final repaired = json.replaceRange(
          match.start, match.end, '"fontFamily":$escaped,"fontWeight":');
      try {
        final decoded = jsonDecode(repaired);
        return decoded is Map<String, dynamic>
            ? _fields(decoded, legacyDefaults)
            : {};
      } on FormatException {
        return {};
      }
    }
    return data is Map<String, dynamic> ? _fields(data, legacyDefaults) : {};
  }

  static Map<String, Object> _fields(
      Map<String, dynamic> data, bool legacyDefaults) {
    final result = <String, Object>{};
    final family = data['fontFamily'];
    if (family is String && family.trim().isNotEmpty) {
      result['fontFamily'] = family;
    }
    void number(String key, num min, num max) {
      final raw = data[key];
      final value = raw is num
          ? raw.toDouble()
          : raw is String
              ? double.tryParse(raw)
              : null;
      if (value == null || !value.isFinite || value < min || value > max) {
        return;
      }
      if (key == 'maxColumnCount') {
        if (value == value.toInt()) result[key] = value.toInt();
      } else {
        result[key] = value;
      }
    }

    number('fontSize', 0.5, 3);
    number('fontWeight', 100, 900);
    number('lineHeight', 0, 3);
    number('letterSpacing', -3, 7);
    number('wordSpacing', -100, 100);
    number('paragraphSpacing', 0, 5);
    number('sideMargin', 0, 20);
    number('topMargin', 0, 200);
    number('bottomMargin', 0, 200);
    number('indent', -0.5, 8);
    number('maxColumnCount', 0, 2);
    number('headingFontSize', 0.5, 2);
    number('columnThreshold', 400, 1200);
    // Keep the legacy multiplier only when the old record predates this field.
    if (legacyDefaults &&
        result.isNotEmpty &&
        !data.containsKey('headingFontSize')) {
      result['headingFontSize'] = 1.5;
    }
    return result;
  }

  factory BookStyle.fromJson(String json) {
    final data = validFields(json, legacyDefaults: true);
    if (data.isEmpty) return BookStyle();
    return BookStyle().copyWith(
      fontSize: data['fontSize'] as double?,
      fontFamily: data['fontFamily'] as String?,
      fontWeight: data['fontWeight'] as double?,
      lineHeight: data['lineHeight'] as double?,
      letterSpacing: data['letterSpacing'] as double?,
      wordSpacing: data['wordSpacing'] as double?,
      paragraphSpacing: data['paragraphSpacing'] as double?,
      sideMargin: data['sideMargin'] as double?,
      topMargin: data['topMargin'] as double?,
      bottomMargin: data['bottomMargin'] as double?,
      indent: data['indent'] as double?,
      maxColumnCount: data['maxColumnCount'] as int?,
      headingFontSize: data['headingFontSize'] as double?,
      columnThreshold: data['columnThreshold'] as double?,
    );
  }
}
