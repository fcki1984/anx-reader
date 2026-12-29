import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/constants/note_annotations.dart';
import 'package:anx_reader/enums/ai_reading_persona.dart';
import 'package:anx_reader/enums/ai_reasoning_effort.dart';
import 'package:anx_reader/enums/bgimg_fit.dart';
import 'package:anx_reader/enums/bgimg_type.dart';
import 'package:anx_reader/enums/bookshelf_folder_style.dart';
import 'package:anx_reader/enums/code_highlight_theme.dart';
import 'package:anx_reader/enums/convert_chinese_mode.dart';
import 'package:anx_reader/enums/excerpt_share_template.dart';
import 'package:anx_reader/enums/lang_list.dart';
import 'package:anx_reader/enums/sort_field.dart';
import 'package:anx_reader/enums/sort_order.dart';
import 'package:anx_reader/enums/text_alignment.dart';
import 'package:anx_reader/enums/writing_mode.dart';
import 'package:anx_reader/models/ai_provider.dart';
import 'package:anx_reader/models/bgimg.dart';
import 'package:anx_reader/models/book_notes_state.dart';
import 'package:anx_reader/models/book_style.dart';
import 'package:anx_reader/models/font_model.dart';
import 'package:anx_reader/models/pdf_config.dart';
import 'package:anx_reader/models/read_theme.dart';
import 'package:anx_reader/models/reading_info.dart';
import 'package:anx_reader/models/reading_rules.dart';
import 'package:anx_reader/models/user_prompt.dart';
import 'package:anx_reader/providers/ai_providers.dart';
import 'package:anx_reader/service/font.dart';
import 'package:anx_reader/service/translate/index.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/reader_palette.dart';
import 'package:anx_reader/widgets/reading_page/more_settings/page_turning/types_and_icons.dart';
import 'package:anx_reader/widgets/statistic/dashboard_tiles/dashboard_tile_registry.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Wire values use the same primitive types as SharedPreferences. Project
/// nested JSON in both directions. Never grant a permission by copying an
/// entire local record, even from a peer running the same app version.
abstract final class WorkPreferencesCodec {
  static const Set<String> translationKeys = {
    'translateService',
    'translationServices',
    'translateFrom',
    'translateTo',
    'fullTextTranslateService',
    'fullTextTranslateFrom',
    'fullTextTranslateTo',
    'translationRequirements',
    'aiPrompt_fullTextTranslate',
    'aiPrompt_translate',
  };
  static const Set<String> readingKeys = {
    'readStyle',
    'bookStyle',
    'readTheme',
    'font',
    'bgimg',
    'bgimgFit',
    'autoAdjustReadingTheme',
    'pageTurnStyle',
    'pageCurlEnabled',
    'pageTurningType',
    'pageTurnMode',
    'customPageTurnConfig',
    'swapPageTurnArea',
    'writingMode',
    'textAlignment',
    'useBookStyles',
    'epubIsolatedExercises',
    'readingInfo',
    'readingRules',
    'codeHighlightTheme',
    'customCSS',
    'annotationType',
    'annotationColor',
  };
  static const Set<String> shelfKeys = {
    'bookshelfListView',
    'bookshelfFolderStyle',
    'sortField',
    'sortOrder',
    'useOriginalCoverRatio',
    'showBookTitleOnDefaultCover',
    'showAuthorOnDefaultCover',
    'openBookAnimation',
    'statisticsDashboardTiles',
    'bottomNavigatorShowStatistics',
    'bottomNavigatorShowAI',
    'bottomNavigatorShowNote',
    'autoHideBottomBar',
  };
  static const Set<String> notesKeys = {
    'notesLayout',
    'notesViewSortField',
    'notesViewSortDirection',
    'notesExportMergeChapters',
    'notesExportSortField',
    'notesExportSortDirection',
    'showThoughtCounts',
    'excerptShareTemplate',
    'excerptShareFont',
    'excerptShareColorIndex',
    'excerptShareBgimgIndex',
  };
  static const Set<String> comicPdfKeys = {
    'comicDefaultMode',
    'comicDefaultLayout',
    'comicDefaultTrim',
    'comicDefaultWidth',
    'pdfConfig',
  };
  static const _role = 'localReadingSkill.selectedRole';
  static const Set<String> aiKeys = {
    'aiReadingPersona',
    _role,
    'aiCustomSystemPrompt',
    'userPrompts',
    'aiPrompt_test',
    'aiPrompt_ocr',
    'selectedAiService',
    'aiTranslateProviderId',
    'aiVisionProviderId',
    'aiTranslateServiceId',
    'aiVisionServiceId',
    'aiRoute_chat',
    'aiRoute_inline',
    'aiRoute_translate',
    'aiRoute_ocr',
    'aiRoute_title',
    'aiEffort_chat',
    'aiEffort_inline',
    'aiEffort_translate',
    'aiEffort_ocr',
    'aiEffort_title',
    'aiEffort_followUp',
    'aiEffort_book',
  };

  static const _keys = {
    'translation': translationKeys,
    'reading': readingKeys,
    'shelf': shelfKeys,
    'notes': notesKeys,
    'comicPdf': comicPdfKeys,
    'ai': aiKeys,
  };
  static const _invalid = FormatException('Invalid work preference');
  static final _id = RegExp(r'^[a-zA-Z0-9_.-]{1,256}$');
  static final _color = RegExp(r'^[a-fA-F0-9]{8}$');
  static final _unsafeCss = RegExp(
      r'[@\\]|/\*|url\s*\(|image(-set)?\s*\(|src\s*\(|://|file:|data:',
      caseSensitive: false);

  static bool matchesKey(String group, String key) =>
      _keys[group]?.contains(key) == true ||
      group == 'ai' &&
          key.startsWith(aiDefaultModelPrefix) &&
          _id.hasMatch(key.substring(aiDefaultModelPrefix.length));

  static Map<String, dynamic> encode(String group, Map<String, dynamic> local,
      {Set<String> removedProviders = const {},
      Set<String> removedTranslations = const {}}) {
    final fields = <String, dynamic>{
      for (final entry in local.entries)
        if (matchesKey(group, entry.key) && entry.value != null)
          entry.key: entry.value,
    };
    if (group == 'translation') {
      if (fields['translationServices'] case List added) {
        fields['translationServices'] =
            added.where((id) => !removedTranslations.contains(id)).toList();
      }
      for (final old in ['aiPrompt_fullTextTranslate', 'aiPrompt_translate']) {
        final value = fields.remove(old);
        if (value is String && value.trim().isNotEmpty) {
          fields.putIfAbsent('translationRequirements', value.trim);
        }
      }
    }
    if (group == 'reading' && fields.containsKey('bookStyle')) {
      final old = fields.remove('bookStyle');
      fields.putIfAbsent('readStyle', () => old);
    }
    if (group == 'ai') {
      for (final id in removedProviders) {
        fields.remove('$aiDefaultModelPrefix$id');
      }
      for (final provider in _providers(local).values) {
        if (removedProviders.contains(provider.id)) continue;
        if (provider.model.trim().isNotEmpty && _id.hasMatch(provider.id)) {
          fields.putIfAbsent(
              aiDefaultModelPrefix + provider.id, provider.model.trim);
        }
      }
    }
    return _project(group, fields);
  }

  /// Keep wire references intact when storing conflicts and device snapshots.
  static Map<String, dynamic> sanitize(
          String group, Map<String, dynamic> remote) =>
      _project(group, remote, sanitizing: true);

  /// Missing resource keys contain no file names, URLs or credentials.
  /// A missing model must remain an explicit, unresolved choice. Omitting it
  /// would silently route later requests to an unrelated local default.
  static Map<String, dynamic> decode(
      String group, Map<String, dynamic> remote, Map<String, dynamic> local,
      {Set<String>? unavailable, Set<String> removedTranslations = const {}}) {
    final result =
        _project(group, remote, local: local, unavailable: unavailable);
    if (unavailable != null && (group == 'ai' || group == 'translation')) {
      _checkDestinations(result, local, unavailable);
      for (final key in ['translateService', 'fullTextTranslateService']) {
        if (removedTranslations.contains(result[key])) unavailable.add(key);
      }
    }
    return result;
  }

  static Set<String> missingResources(
      String group, Map<String, dynamic> remote, Map<String, dynamic> local) {
    final missing = <String>{};
    decode(group, remote, local, unavailable: missing);
    return missing;
  }

  static Map<String, dynamic> _project(
      String group, Map<String, dynamic> fields,
      {Map<String, dynamic>? local,
      Set<String>? unavailable,
      bool sanitizing = false}) {
    final result = <String, dynamic>{};
    for (final entry in fields.entries) {
      final key = entry.key;
      if (!matchesKey(group, key) ||
          const {
            'aiPrompt_fullTextTranslate',
            'aiPrompt_translate',
            'bookStyle'
          }.contains(key)) {
        continue;
      }
      final value = entry.value;
      // Older native pickers offered Auto as a target. It cannot be sent to
      // a provider or shared as a target. Treat it as following the default.
      final legacyTarget =
          (key == 'translateTo' || key == 'fullTextTranslateTo') &&
              (value == 'Auto' || value == 'auto');
      if (value == null || legacyTarget) {
        if (local != null || sanitizing) result[key] = null;
        continue;
      }
      try {
        final projected = _value(key, value, local, sanitizing);
        if (projected != null) {
          result[key] = projected;
        } else {
          unavailable?.add(key);
        }
      } on FormatException {
        throw _invalid;
      } on TypeError {
        throw _invalid;
      } on ArgumentError {
        throw _invalid;
      } on UnsupportedError {
        throw _invalid;
      }
    }
    return result;
  }

  static final _choices = <String, Iterable<String>>{
    'bgimgFit': BgimgFitEnum.values.map((e) => e.code),
    'pageTurnStyle': const ['noAnimation', 'slide', 'curl', 'scroll'],
    'pageTurnMode': const ['simple', 'custom'],
    'writingMode': WritingModeEnum.values.map((e) => e.code),
    'textAlignment': TextAlignmentEnum.values.map((e) => e.code),
    'codeHighlightTheme': CodeHighlightThemeEnum.values.map((e) => e.code),
    'annotationType': notesType.map((e) => e.type),
    'bookshelfFolderStyle': BookshelfFolderStyle.values.map((e) => e.code),
    'sortField': SortFieldEnum.values.map((e) => e.name),
    'sortOrder': SortOrderEnum.values.map((e) => e.name),
    'notesLayout': NoteLayout.values.map((e) => e.name),
    for (final group in ['notesView', 'notesExport']) ...{
      '${group}SortField': NotesSortField.values.map((e) => e.name),
      '${group}SortDirection': SortDirection.values.map((e) => e.name),
    },
    'excerptShareTemplate': ExcerptShareTemplateEnum.values.map((e) => e.name),
    'comicDefaultMode': const ['ltr', 'rtl', 'strip'],
    'comicDefaultLayout': const ['single', 'split', 'pair'],
    'aiReadingPersona': AiReadingPersona.values.map((e) => e.code),
  };

  static Object? _value(
      String key, Object value, Map<String, dynamic>? local, bool sanitizing) {
    // Match the reader's fallback for the old 'none' value.
    if (key == 'pageTurnStyle' && value == 'none') return 'slide';
    final choices = _choices[key];
    if (choices != null) return _choice(value, choices);
    if (key.startsWith('aiEffort_')) {
      return _choice(
          value, ['', ...AiReasoningEffort.values.map((e) => e.code)]);
    }
    if (key.startsWith('aiRoute_')) {
      if (value == '') return '';
      final route = _map(value);
      return jsonEncode({
        'providerId': _identifier(route['providerId']),
        'model': _model(route['model']),
      });
    }
    if (key.startsWith(aiDefaultModelPrefix)) return _model(value);
    switch (key) {
      case 'translationServices':
        final names = TranslateService.values.map((e) => e.name);
        return (value as List)
            .map((v) => _choice(v == 'microsoft' ? 'microsoftApi' : v, names))
            .toSet()
            .toList();
      case 'translateService':
      case 'fullTextTranslateService':
        return _choice(
            value == 'microsoft' ? 'microsoftApi' : value,
            TranslateService.values
                .where((s) => key == 'translateService' || !s.isWebView)
                .map((s) => s.name));
      case 'translateFrom':
      case 'translateTo':
      case 'fullTextTranslateFrom':
      case 'fullTextTranslateTo':
        final language = switch (value) {
          'auto' => 'Auto',
          'en-US' => 'en',
          _ => value,
        };
        return _choice(language, LangListEnum.values.map((e) => e.code));
      case 'translationRequirements':
      case 'aiPrompt_ocr':
      case 'aiPrompt_test':
      case 'aiCustomSystemPrompt':
        return value as String;
      case 'customCSS':
        return _unsafeCss.hasMatch(value as String) ? null : value;
      case 'readStyle':
        final data = BookStyle.validFields(value as String);
        final family = data['fontFamily'] as String?;
        if (family != null &&
            RegExp(r'[/\x00-\x1f]|^[A-Za-z]:|^\\|\\\\').hasMatch(family)) {
          data.remove('fontFamily');
        }
        if (data.isEmpty) return null;
        if (local?['readStyle'] case String old) {
          return jsonEncode({...BookStyle.fromJson(old).toMap(), ...data});
        }
        return jsonEncode(data);
      case 'readTheme':
        final theme = _map(value);
        for (final field in ['backgroundColor', 'textColor']) {
          if (!_color.hasMatch(theme[field] as String)) throw _invalid;
        }
        final paper = theme['paper'];
        if (paper != null) {
          _choice(paper, ['app', ...ReaderPalette.values.map((e) => e.name)]);
        }
        return ReadTheme(
                paper: paper,
                backgroundColor: theme['backgroundColor'],
                textColor: theme['textColor'],
                backgroundImagePath: '')
            .toJson();
      case 'font':
      case 'excerptShareFont':
        return _font(value, local != null, sanitizing,
            excerpt: key == 'excerptShareFont');
      case 'bgimg':
        return _background(value, local != null, sanitizing);
      case 'pageTurningType':
        return _integer(value, 0, pageTurningTypes.length - 1);
      case 'customPageTurnConfig':
        if (!RegExp(r'^[0-3](,[0-3]){8}$').hasMatch(value as String)) {
          throw _invalid;
        }
        return value;
      case 'readingInfo':
        return _readingInfo(_map(value));
      case 'readingRules':
        final rules = _map(value);
        return ReadingRules(
          convertChineseMode:
              ConvertChineseMode.values.byName(rules['convertChineseMode']),
          bionicReading: rules['bionicReading'],
        ).toJson();
      case 'annotationColor':
        if (!RegExp(r'^[a-fA-F0-9]{6}$').hasMatch(value as String)) {
          throw _invalid;
        }
        return value;
      case 'statisticsDashboardTiles':
        final tiles = (value as List)
            .map((v) => _choice(
                v, StatisticsDashboardTileType.values.map((e) => e.name)))
            .toList();
        if (tiles.toSet().length != tiles.length) throw _invalid;
        return tiles;
      case 'excerptShareColorIndex':
        return _integer(value, 0, 5);
      case 'excerptShareBgimgIndex':
        return _integer(value, 0, 7);
      case 'comicDefaultWidth':
        return _integer(value, 20, 100);
      case 'pdfConfig':
        return _pdf(_map(value));
      case 'userPrompts':
        return _prompts(value, local);
      case _role:
        final id = _identifier(value);
        if (local != null) {
          final role = _tryMap(local['localReadingSkill.catalog.$id']);
          if (role?['skill'] != false ||
              role?['name'] is! String ||
              role?['body'] is! String ||
              (role!['body'] as String).trim().isEmpty) {
            return null;
          }
        }
        return id;
      case 'selectedAiService':
      case 'aiTranslateProviderId':
      case 'aiVisionProviderId':
      case 'aiTranslateServiceId':
      case 'aiVisionServiceId':
        return _identifier(value);
      default:
        // All remaining explicitly listed keys are booleans.
        return value as bool;
    }
  }

  static String _choice(Object? value, Iterable<String> allowed) {
    if (value is! String || !allowed.contains(value)) throw _invalid;
    return value;
  }

  static int _integer(Object value, int min, int max) {
    if (value is! int || value < min || value > max) throw _invalid;
    return value;
  }

  static String _identifier(Object? value) {
    if (value is! String || !_id.hasMatch(value)) throw _invalid;
    return value;
  }

  static String _model(Object? value) {
    if (value is! String ||
        value.trim().isEmpty ||
        RegExp(r'[:][/\\]|^[/\\]|[\x00-\x1f]').hasMatch(value)) {
      throw _invalid;
    }
    return value.trim();
  }

  static Map<String, dynamic> _map(Object value) =>
      jsonDecode(value as String) as Map<String, dynamic>;

  static Map<String, dynamic>? _tryMap(Object? value) {
    if (value is! String) return null;
    try {
      final data = jsonDecode(value);
      return data is Map<String, dynamic> ? data : null;
    } on FormatException {
      return null;
    }
  }

  static String _pdf(Map<String, dynamic> data) {
    if (data.containsKey('rotationQuarterTurns') &&
        data['rotationQuarterTurns'] is! int) {
      throw _invalid;
    }
    final config = PdfConfig.fromJson(data);
    final clean = config.toJson();
    // Reject invalid enum names, out-of-range slider values and wrong types
    // instead of silently turning them into the defaults for this device.
    if (!data.keys.any(clean.containsKey) ||
        data.entries
            .any((e) => clean.containsKey(e.key) && clean[e.key] != e.value)) {
      throw _invalid;
    }
    return jsonEncode(clean);
  }

  static String _readingInfo(Map<String, dynamic> data) {
    if (!data.containsKey('header') && !data.containsKey('footer')) {
      // Legacy flat values used separate device-specific margin keys.
      data = {
        for (final section in ['header', 'footer'])
          section: {
            for (final side in ['Left', 'Center', 'Right'])
              if (data.containsKey(section + side))
                side.toLowerCase(): data[section + side],
          },
      };
      if (data.values.every((v) => (v as Map).isEmpty)) throw _invalid;
    }
    final info = ReadingInfoModel.fromJson(data);
    for (final section in [info.header, info.footer]) {
      if (section.fontSize < 8 ||
          section.fontSize > 24 ||
          [section.leftMargin, section.rightMargin, section.verticalMargin]
              .any((v) => v < 0 || v > 80)) {
        throw _invalid;
      }
    }
    return jsonEncode(info.toJson());
  }

  static String _prompts(Object raw, Map<String, dynamic>? local) {
    final previous = <String, UserPrompt>{};
    if (local?['userPrompts'] case String old) {
      for (final entry in jsonDecode(old) as List) {
        final prompt = UserPrompt.fromJson(entry);
        previous[prompt.id] = prompt;
      }
    }
    final ids = <String>{};
    final result = <Map<String, dynamic>>[];
    for (final item in jsonDecode(raw as String) as List) {
      if (item is! Map<String, dynamic> || item['order'] is! int) {
        throw _invalid;
      }
      final normalized = {...item}
        ..remove('enabled')
        ..remove('allowTool');
      final prompt = UserPrompt.fromJson(normalized);
      if (!ids.add(_identifier(prompt.id))) throw _invalid;
      final data = prompt.toJson();
      if (local == null) {
        data.remove('enabled');
        data.remove('allowTool');
      } else {
        data['enabled'] = previous[prompt.id]?.enabled ?? false;
        data['allowTool'] = previous[prompt.id]?.allowTool ?? false;
      }
      result.add(data);
    }
    return jsonEncode(result);
  }

  // Local resources have no shared paths. Match an opaque reference only
  // against the app's own directory, never open a path supplied by a peer.
  static String _fileName(String path) {
    final name = path.replaceAll('\\', '/').split('/').last;
    if (name.isEmpty || name == '.' || name == '..') throw _invalid;
    return name;
  }

  static String? _font(Object raw, bool receiving, bool sanitizing,
      {required bool excerpt}) {
    final data = _map(raw);
    final String name = data['name'];
    if (name == 'system' || name == 'book') {
      return FontModel(label: name, name: name, path: name).toJson();
    }
    const bundled = 'SourceHanSerifSC-Regular.otf';
    if (!receiving && !sanitizing) {
      final fileName = _fileName(data['path']);
      return jsonEncode({'name': FontModel.cssFamilyForFileName(fileName)});
    }
    if (!RegExp(r'^anxFont_[0-9a-f]{12}$').hasMatch(name)) throw _invalid;
    if (sanitizing) return jsonEncode({'name': name});
    if (excerpt && name == FontModel.cssFamilyForFileName(bundled)) {
      return FontModel(label: 'SourceHanSerif', name: name, path: bundled)
          .toJson();
    }
    if (documentPath.isEmpty) return null;
    try {
      for (final file in listLocalFontFiles()) {
        final fileName = p.basename(file.path);
        if (FontModel.cssFamilyForFileName(fileName) == name) {
          return FontModel(
                  label: p.basenameWithoutExtension(fileName),
                  name: name,
                  path: fileName)
              .toJson();
        }
      }
    } on FileSystemException {
      return null;
    }
    return null;
  }

  static String _imageId(String name) =>
      sha256.convert(utf8.encode(name)).toString();
  static final _assets = {
    for (int i = 1; i <= 6; i++) 'bg$i.jpg',
    for (final palette in ReaderPalette.values)
      for (final suffix in ['', '_night']) 'paper_${palette.name}$suffix.jpg',
  };
  static String? _background(Object raw, bool receiving, bool sanitizing) {
    final image = BgimgModel.fromJson(_map(raw));
    if (image.blur < 0 ||
        image.blur > 20 ||
        image.opacity < .1 ||
        image.opacity > 1) {
      throw _invalid;
    }
    String? resolve(String ref) {
      switch (image.type) {
        case BgimgType.none:
          return 'none';
        case BgimgType.assets:
          const prefix = 'assets/images/bgimg/';
          final name =
              _choice(receiving || sanitizing ? ref : _fileName(ref), _assets);
          return receiving ? prefix + name : name;
        case BgimgType.localFile:
          if (!receiving && !sanitizing) return _imageId(_fileName(ref));
          if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(ref)) throw _invalid;
          if (sanitizing) return ref;
          if (documentPath.isEmpty) return null;
          try {
            for (final file in getBgimgDir()
                .listSync(followLinks: false)
                .whereType<File>()) {
              final name = p.basename(file.path);
              if (_imageId(name) == ref) return name;
            }
          } on FileSystemException {
            return null;
          }
          return null;
      }
    }

    final day = resolve(image.path);
    final night = image.nightPath == null ? null : resolve(image.nightPath!);
    if (day == null || night == null && image.nightPath != null) return null;
    return jsonEncode(image.copyWith(path: day, nightPath: night).toJson());
  }

  static Map<String, AiProvider> _providers(Map<String, dynamic> local) {
    final raw = local['aiProviders'];
    if (raw is! String) return {};
    try {
      final data = jsonDecode(raw);
      if (data is List) {
        return {for (final p in effectiveAiProviders(data)) p.id: p};
      }
    } on FormatException {
      return {};
    }
    return {};
  }

  static void _checkDestinations(Map<String, dynamic> patch,
      Map<String, dynamic> local, Set<String> missing) {
    final providers = _providers(local);
    final after = {...local, ...patch};
    bool available(Object? id, [Object? explicit]) {
      final p = providers[id];
      if (p == null || !p.enabled || !p.hasValidKey || p.url.trim().isEmpty) {
        return false;
      }
      final model = explicit ?? after['$aiDefaultModelPrefix$id'] ?? p.model;
      return p.availableModels.contains(model);
    }

    for (final entry in patch.entries) {
      final key = entry.key;
      final value = entry.value;
      if (value == null || value == '') continue;
      if (key.startsWith('aiRoute_')) {
        final route = _map(value);
        if (!available(route['providerId'], route['model'])) missing.add(key);
      } else if (key.startsWith(aiDefaultModelPrefix)) {
        if (!available(key.substring(aiDefaultModelPrefix.length), value)) {
          missing.add(key);
        }
      } else if (const {
        'selectedAiService',
        'aiTranslateProviderId',
        'aiVisionProviderId'
      }.contains(key)) {
        if (!available(value)) missing.add(key);
      } else if (key == 'translateService' ||
          key == 'fullTextTranslateService') {
        if (value == 'ai') {
          final raw = after['aiRoute_translate'];
          final route = _tryMap(raw);
          final provider = route?['providerId'] ??
              (raw == null ? after['aiTranslateProviderId'] : null) ??
              after['selectedAiService'] ??
              providers.values.where((p) => p.enabled).firstOrNull?.id;
          if (!available(provider, route?['model'])) missing.add(key);
        } else if (value != 'googleWeb' && value != 'bingWeb') {
          final apiKey =
              _tryMap(local['translateServiceConfig_$value'])?['api_key'];
          if (apiKey is! String || apiKey.trim().isEmpty) missing.add(key);
        }
      }
    }
  }
}
