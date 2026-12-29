import 'dart:convert';

import 'package:anx_sync_core/anx_sync_core.dart';

/// Native registers may contain JSON inside a serialized version head. Do
/// not let an old snapshot or a generic preference route carry credentials.
abstract final class PreferencePolicy {
  static const groups = {
    'group_narration',
    'group_search',
    'group_translation',
    'group_reading',
    'group_shelf',
    'group_notes',
    'group_comicPdf',
    'group_ai',
    'group_books',
    'legacy_settings',
    'web_appearance',
  };
  static const _appearance = {
    'paletteId',
    'themeMode',
    'trueDark',
    'eInk',
    'reduceMotion',
    'showStatisticsTab',
    'showAiTab',
    'showNotesTab',
  };
  static const _legacy = {
    'locale',
    'aiReadingPersona',
    'aiCustomSystemPrompt',
    'selectedAiService',
    'aiTranslateServiceId',
    'aiVisionServiceId',
    'aiTranslateProviderId',
    'aiVisionProviderId',
    'aiRoute_chat',
    'aiRoute_inline',
    'aiRoute_translate',
    'aiRoute_ocr',
    'aiRoute_title',
    'translateService',
    'translateFrom',
    'translateTo',
    'fullTextTranslateService',
    'ttsService',
    'ttsRate',
    'ttsPitch',
    'bookshelfListView',
    'themeMode',
    'themeColor',
    'trueDarkMode',
    'interfaceFont',
    'reduceMotion',
    'showActionLabels',
    'eInkMode',
    'bookStyle',
    'readStyle',
    'readTheme',
    'font',
    'pageTurnStyle',
    'pageCurlEnabled',
    'pageTurningType',
    'pageTurnMode',
    'customPageTurnConfig',
    'swapPageTurnArea',
    'writingMode',
    'textAlignment',
    'useBookStyles',
    'customCSS',
    'customCSSEnabled',
    'readingInfo',
    'bgimg',
    'bgimgFit',
    'autoAdjustReadingTheme',
    'annotationType',
    'annotationColor',
    'hideStatusBar',
    'awakeTime',
    'openBookAnimation'
  };
  static final _private = RegExp(
    r'(^key$|secret|token$|password|apikey|appkey|accesskey|authorization|bearer|aiproviders|aiconfig|translateserviceconfig|localservicekeys|anxcloudinfo|webdavinfo|httpproxy|s3info|credential)',
    caseSensitive: false,
  );

  static bool _sensitive(Object? value, [int depth = 0]) {
    if (depth > 18) return true;
    if (value is Map) {
      return value.entries.any((e) =>
          _private.hasMatch(
              e.key.toString().replaceAll(RegExp('[^a-zA-Z0-9]'), '')) ||
          _sensitive(e.value, depth + 1));
    }
    if (value is List) return value.any((e) => _sensitive(e, depth + 1));
    if (value is String) {
      final s = value.trimLeft();
      if (RegExp(r'(?:^|://)[^/\s@]+:[^/\s@]*@').hasMatch(s)) return true;
      if (s.startsWith('{') || s.startsWith('[') || s.startsWith('"')) {
        try {
          return _sensitive(jsonDecode(s), depth + 1);
        } on FormatException {
          return false;
        }
      }
    }
    return false;
  }

  static Map<String, dynamic> filter(String group, Map data) {
    if (!groups.contains(group)) return {};
    if (group == 'web_appearance') {
      return {
        for (final e in data.entries)
          if (_appearance.contains(e.key) &&
              (e.value is bool || e.value is String))
            e.key.toString(): e.value,
      };
    }
    return {
      for (final key in [
        'version',
        'schemaVersion',
        'device',
        'deviceId',
        'names'
      ])
        if (data.containsKey(key) && !_sensitive(data[key])) key: data[key],
      if (data['entries'] is Map)
        'entries': {
          for (final e in (data['entries'] as Map).entries)
            if ((group != 'legacy_settings' || _legacy.contains(e.key)) &&
                !_sensitive({e.key: e.value}))
              e.key.toString(): e.value,
        },
    };
  }

  /// A native PUT may have been prepared before another device edited one
  /// display field. Merge the registers in the same transaction as the write.
  static Map<String, dynamic> merge(String group, Map existing, Map incoming) {
    final update = filter(group, incoming);
    if (!const {
      'group_reading',
      'group_shelf',
      'group_comicPdf',
      'group_notes',
      'group_narration',
      'group_ai',
      'group_translation',
      'group_books',
      'legacy_settings'
    }.contains(group)) return update;
    final previous = filter(group, existing);
    final entries =
        Map<String, dynamic>.from(previous['entries'] as Map? ?? {});
    for (final item in (update['entries'] as Map? ?? {}).entries) {
      final old = entries[item.key];
      final next = item.value;
      if (next is! Map) continue;
      if (old is! Map) {
        entries[item.key] = next;
      } else if (group == 'legacy_settings') {
        if (HlcTimestamp.parse(next['hlc']?.toString()) >
            HlcTimestamp.parse(old['hlc']?.toString())) {
          entries[item.key] = next;
        }
      } else {
        entries[item.key] = ThoughtVersions.fromJson(old)
            .merge(ThoughtVersions.fromJson(next))
            .toJson();
      }
    }
    return {
      ...previous,
      ...update,
      if (group != 'legacy_settings')
        'names': {...?previous['names'] as Map?, ...?update['names'] as Map?},
      'entries': entries,
    };
  }

  static Map<String, dynamic> publicList(Map<String, dynamic> all) => {
        for (final e in all.entries)
          if (groups.contains(e.key) &&
              e.value is Map &&
              e.value['payload'] is Map)
            e.key: {
              'hlc': e.value['hlc'],
              'payload': filter(e.key, e.value['payload'] as Map)
            },
      };
}
