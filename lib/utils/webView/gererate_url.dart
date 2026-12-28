import 'dart:convert';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/service/book_player/book_player_server.dart';
import 'package:anx_reader/service/font.dart';
import 'package:anx_reader/utils/js/convert_dart_color_to_js.dart';

String generateUrl(
  String url,
  String cfi, {
  String? initialTargetText,
  BookStyle? bookStyle,
  int? textIndent,
  String? textColor,
  String? fontName,
  String? fontPath,
  String? backgroundColor,
  bool? importing,
  bool isDarkMode = false,
  bool replaceText = false,
  bool allowBookScripts = false,
  bool reduceMotion = false,
  double navigationInset = 0,
}) {
  String indexHtmlPath =
      "http://127.0.0.1:${Server().port}/foliate-js/index.html";

  ReadTheme readTheme = Prefs().readTheme;
  bookStyle ??= Prefs().bookStyle;
  textColor ??= readTheme.textColor;
  if (fontName == null || fontPath == null) {
    final font = localReadingFont();
    fontName ??= font.name;
    fontPath ??= font.path;
  }
  backgroundColor ??= readTheme.backgroundColor;
  importing ??= false;

  textColor = convertDartColorToJs(textColor);
  backgroundColor = convertDartColorToJs(backgroundColor);

  // Get effective background image URL using the new method
  String bgimgUrl = Prefs().bgimg.getEffectiveUrl(
        isDarkMode: isDarkMode,
        autoAdjust: Prefs().autoAdjustReadingTheme,
      );
  // const importing = $importing
  // const url = '${replaceSingleQuote(url)}'
  // let initialCfi = '${replaceSingleQuote(cfi)}'
  // let style = {
  //     fontSize: ${bookStyle.fontSize},
  //     fontName: '${replaceSingleQuote(fontName)}',
  //     fontPath: '${replaceSingleQuote(fontPath)}',
  //     fontWeight: ${bookStyle.fontWeight},
  //     letterSpacing: ${bookStyle.letterSpacing},
  //     spacing: ${bookStyle.lineHeight},
  //     paragraphSpacing: ${bookStyle.paragraphSpacing},
  //     textIndent: ${bookStyle.indent},
  //     fontColor: '#$textColor',
  //     backgroundColor: '#$backgroundColor',
  //     topMargin: ${bookStyle.topMargin},
  //     bottomMargin: ${bookStyle.bottomMargin},
  //     sideMargin: ${bookStyle.sideMargin},
  //     justify: true,
  //     hyphenate: true,
  //     pageTurnStyle: '${Prefs().pageTurnStyle.name}',
  //     maxColumnCount: ${bookStyle.maxColumnCount},
  // }

  // let readingRules = {
  //   convertChineseMode: '${Prefs().readingRules.convertChineseMode.name}',
  //   bionicReadingMode: ${Prefs().readingRules.bionicReading},
  // }

  Map<String, dynamic> style = {
    'reduceMotion': reduceMotion,
    if (navigationInset > 0) 'navigationInset': navigationInset,
    'fontSize': bookStyle.fontSize,
    'fontName': fontName,
    'fontPath': fontPath,
    'fontWeight': bookStyle.fontWeight,
    'letterSpacing': bookStyle.letterSpacing,
    'spacing': bookStyle.lineHeight,
    'paragraphSpacing': bookStyle.paragraphSpacing,
    'textIndent': bookStyle.indent,
    'fontColor': '#$textColor',
    'backgroundColor': '#$backgroundColor',
    'topMargin': bookStyle.topMargin,
    'bottomMargin': bookStyle.bottomMargin,
    'sideMargin': bookStyle.sideMargin,
    'justify': true,
    'hyphenate': false,
    'pageTurnStyle': Prefs().pageTurnStyle.name,
    'maxColumnCount': bookStyle.maxColumnCount,
    'columnThreshold': bookStyle.columnThreshold,
    'writingMode': Prefs().writingMode.code,
    'textAlign': Prefs().textAlignment.code,
    'backgroundImage': bgimgUrl,
    'bgimgBlur': Prefs().bgimg.blur,
    'bgimgOpacity': Prefs().bgimg.opacity,
    'bgimgFit': Prefs().bgimgFit.code,
    'allowScript': allowBookScripts && importing != true,
    'customCSS': Prefs().customCSS,
    'customCSSEnabled': Prefs().customCSSEnabled,
    'useBookStyles': Prefs().useBookStyles,
    'headingFontSize': bookStyle.headingFontSize,
    'codeHighlightTheme': Prefs().codeHighlightTheme.code,
  };

  Map<String, dynamic> readingRules = {
    if (replaceText) 'replaceText': true,
    'convertChineseMode': Prefs().readingRules.convertChineseMode.name,
    'bionicReadingMode': Prefs().readingRules.bionicReading,
  };

  Map<String, dynamic> params = {
    'importing': importing,
    'url': url,
    'initialCfi': cfi,
    'initialTargetText': initialTargetText,
    'style': style,
    'readingRules': readingRules,
  };

  String query = '';

  for (var key in params.keys) {
    query += '$key=${Uri.encodeComponent(jsonEncode(params[key]))}&';
  }
  //remove last &
  query = query.substring(0, query.length - 1);

  // query += 'importing=$importing';
  // query += '&url=$url';
  // query += '&initialCfi=$cfi';
  // query += '&style=$style';
  // query += '&readingRules=$readingRules';
  // query += '&style=$style';
  // query += '&readingRules=$readingRules';

  final uri = '$indexHtmlPath?$query';

  return uri;
}
