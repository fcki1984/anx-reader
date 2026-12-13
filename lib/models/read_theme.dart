import 'dart:convert';
import 'dart:core';

class ReadTheme {
  // Optional preset on the selected preference only. Old clients can still
  // render the concrete color pair, and custom database rows stay unchanged.
  final String? paper;
  int? id;
  String backgroundColor;
  String textColor;
  String backgroundImagePath;

  ReadTheme(
      {this.id,
      this.paper,
      required this.backgroundColor,
      required this.textColor,
      required this.backgroundImagePath});

  Map<String, Object?> toMap() {
    return {
      'background_color': backgroundColor,
      'text_color': textColor,
      'background_image_path': backgroundImagePath
    };
  }

  String toJson() => jsonEncode({
        'id': id,
        if (paper != null) 'paper': paper,
        'backgroundColor': backgroundColor,
        'textColor': textColor,
        'backgroundImagePath': backgroundImagePath,
      });

  factory ReadTheme.fromJson(String json) {
    Map<String, dynamic> data = jsonDecode(json);
    return ReadTheme(
        id: data['id'],
        paper: data['paper'] as String?,
        backgroundColor: data['backgroundColor'],
        textColor: data['textColor'],
        backgroundImagePath: data['backgroundImagePath']);
  }

  factory ReadTheme.fromDb(Map<String, dynamic> map) {
    return ReadTheme(
      id: map['id'] as int?,
      backgroundColor: map['background_color'] as String? ?? 'FFFBFBF3',
      textColor: map['text_color'] as String? ?? 'FF343434',
      backgroundImagePath: map['background_image_path'] as String? ?? '',
    );
  }
}
