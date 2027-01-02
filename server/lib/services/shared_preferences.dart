import 'dart:convert';
import 'package:crypto/crypto.dart';

import 'package:anx_sync_core/anx_sync_core.dart';
import 'package:anx_sync_core/reading_roles.dart';

import '../db/cloud_database.dart';
import 'preference_policy.dart';

/// The web UI edits individual display fields. Keep native register metadata
/// server-side and never expose an arbitrary preference key as a UI setting.
class SharedPreferences {
  SharedPreferences(this.db, this.group);
  final CloudDatabase db;
  final String group;

  static const groups = {
    'appearance',
    'shelf',
    'reading',
    'comicPdf',
    'notes',
    'translation',
    'narration',
    'ai'
  };
  static const _fields = {
    'ai': {
      'aiReadingPersona',
      'aiCustomSystemPrompt',
      'localReadingSkill.selectedRole'
    },
    'translation': {
      'translationRequirements',
      'translateFrom',
      'translateTo',
      'fullTextTranslateFrom',
      'fullTextTranslateTo',
      'translateService',
      'translationServices',
      'fullTextTranslateService',
    },
    'narration': {'ttsRate', 'ttsPitch'},
    'appearance': {
      'themeColor',
      'themeMode',
      'eInkMode',
      'trueDarkMode',
      'interfaceFont',
      'reduceMotion',
      'showActionLabels',
    },
    'shelf': {
      'webShelfHome',
      'webShelfGridDescription',
      'webShelfCabinetMode',
      'webShelfBookCabinet',
      'webShelfComicCabinet',
      'webShelfRecentCount',
      'bookCoverWidth',
      'bottomNavigatorShowStatistics',
      'bottomNavigatorShowAI',
      'bottomNavigatorShowNote',
      'autoHideBottomBar',
      'bookshelfListView',
      'sortField',
      'sortOrder',
      'bookshelfFolderStyle',
      'useOriginalCoverRatio',
      'showBookTitleOnDefaultCover',
      'showAuthorOnDefaultCover',
      'openBookAnimation',
      'statisticsDashboardTiles',
    },
    'reading': {
      'readStyle',
      'readTheme',
      'font',
      'bgimg',
      'bgimgFit',
      'pageTurnStyle',
      'pageTurnMode',
      'pageTurningType',
      'swapPageTurnArea',
      'customPageTurnConfig',
      'readingInfo',
      'writingMode',
      'textAlignment',
      'codeHighlightTheme',
      'useBookStyles',
      'epubIsolatedExercises',
      'customCSS',
      'customCSSEnabled',
      'readingRules',
      'autoAdjustReadingTheme',
      'followReadingAppearance',
      'pageCurlEnabled',
      'annotationType',
      'annotationColor'
    },
    'comicPdf': {
      'comicDefaultMode',
      'comicDefaultLayout',
      'comicDefaultTrim',
      'comicDefaultWidth',
      'comicAutoFlipSeconds',
      'pdfConfig'
    },
    'notes': {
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
    },
  };

  static const _translationServices = {
    'bingWeb',
    'googleWeb',
    'microsoftApi',
    'microsoft',
    'googleApi',
    'deepl',
    'ai'
  };
  static const _languages = {
    'en',
    'zh-CN',
    'zh-TW',
    'ar',
    'bg',
    'ca',
    'crh-Latn',
    'crh',
    'hr',
    'cs',
    'da',
    'nl',
    'fi',
    'fr',
    'de',
    'el',
    'hi',
    'hu',
    'id',
    'it',
    'ja',
    'ko',
    'ms',
    'mt',
    'nb',
    'pl',
    'pt',
    'ro',
    'ru',
    'sk',
    'sl',
    'es',
    'sv',
    'ta',
    'te',
    'th',
    'tr',
    'uk',
    'vi'
  };
  static const _choices = {
    'webShelfHome': {'book', 'comic', 'all'},
    'themeMode': {'system', 'dark', 'light'},
    'sortField': {'title', 'author', 'lastReadTime', 'progress', 'importTime'},
    'sortOrder': {'ascending', 'descending'},
    'bookshelfFolderStyle': {'stacked', 'grid2x2'},
    'comicDefaultMode': {'ltr', 'rtl', 'strip'},
    'comicDefaultLayout': {'single', 'split', 'pair'},
    'notesLayout': {'cards', 'compact', 'journal'},
    'excerptShareTemplate': {
      'defaultTemplate',
      'simpleTemplate',
      'elegantTemplate',
      'verticalTemplate',
    },
    'notesViewSortField': {'createdTime', 'cfi'},
    'notesExportSortField': {'createdTime', 'cfi'},
    'notesViewSortDirection': {'asc', 'desc'},
    'notesExportSortDirection': {'asc', 'desc'},
    'pageTurnMode': {'simple', 'custom'},
    'pageTurnStyle': {'noAnimation', 'slide', 'curl', 'scroll'},
    'writingMode': {
      'auto',
      'vertical-rl',
      'vertical-lr',
      'horizontal-tb',
      'horizontal-lr'
    },
    'textAlignment': {'auto', 'left', 'center', 'right', 'justify'},
    'codeHighlightTheme': {
      'off',
      'default',
      'github',
      'one-light',
      'material-light',
      'vs-dark',
      'one-dark',
      'dracula',
      'material-dark',
      'nord',
      'night-owl',
      'solarized-dark',
      'atom-dark'
    },
    'bgimgFit': {'cover', 'stretch'},
  };
  static const _tiles = {
    'totalTime',
    'libraryTotals',
    'periodSummary',
    'booksTotal',
    'readingDaysTotal',
    'notesTotal',
    'readingStreak',
    'randomHighlight',
    'readingDurationLast7',
    'readingDurationLast30',
    'completionProgress',
    'topBook',
    'continueReading'
  };
  static final _unsafeCss = RegExp(
    r'[@\\]|/\*|url\s*\(|image(-set)?\s*\(|src\s*\(|://|file:|data:',
    caseSensitive: false,
  );
  String get wire => group == 'appearance' ? 'legacy_settings' : 'group_$group';

  bool _valid(String field, dynamic value) {
    if (group == 'books') {
      return RegExp(r'^md5:[a-f0-9]{32}$').hasMatch(field) &&
          (value == null ||
              value is Map &&
                  value.length == 1 &&
                  value.values.single is Map &&
                  _validBook(value.keys.single, value.values.single));
    }
    if (_fields[group]?.contains(field) != true) return false;
    if (_choices.containsKey(field)) return _choices[field]!.contains(value);
    switch (field) {
      case 'translateService':
        return _translationServices.contains(value);
      case 'fullTextTranslateService':
        return _translationServices.contains(value) &&
            !{'bingWeb', 'googleWeb'}.contains(value);
      case 'translationServices':
        return value is List &&
            value.length <= _translationServices.length &&
            value.every(_translationServices.contains);
      case 'translateFrom':
      case 'fullTextTranslateFrom':
        return value == null ||
            {'Auto', 'auto'}.contains(value) ||
            _languages.contains(value);
      case 'translateTo':
      case 'fullTextTranslateTo':
        return value == null || _languages.contains(value);
      case 'statisticsDashboardTiles':
        return value is List &&
            value.toSet().length == value.length &&
            value.every(_tiles.contains);
      case 'ttsRate':
      case 'ttsPitch':
        return value is num &&
            value.isFinite &&
            value >= (field == 'ttsRate' ? 0 : .5) &&
            value <= 2;
      case 'excerptShareColorIndex':
        return value is int && value >= 0 && value <= 5;
      case 'excerptShareBgimgIndex':
        return value is int && value >= 0 && value <= 7;
      case 'webShelfRecentCount':
        return value == null ||
            value is int && value >= 0 && value <= 9007199254740991;
      case 'webShelfBookCabinet':
      case 'webShelfComicCabinet':
        return value == null ||
            value == 'unfiled' ||
            value is String &&
                RegExp(r'^[a-f0-9-]{36}(/[a-f0-9-]{36})?$').hasMatch(value);
      case 'bookCoverWidth':
        return value is int && value >= 80 && value <= 260 && value % 10 == 0;
      case 'comicDefaultWidth':
        return value is int && value >= 20 && value <= 100;
      case 'comicAutoFlipSeconds':
        return _validFlipInterval(value);
      case 'interfaceFont':
        return value is String &&
            (value == 'system' ||
                RegExp(r'^anxFont_[a-f0-9]{12}$').hasMatch(value));
      case 'themeColor':
        return value is int && value >= 0 && value <= 0xffffffff;
      case 'aiReadingPersona':
        return value is String && readingRoles.containsKey(value);
      case 'localReadingSkill.selectedRole':
        return value == null ||
            value is String &&
                RegExp(r'^[a-zA-Z0-9_.-]{1,256}$').hasMatch(value);
      case 'aiCustomSystemPrompt':
      case 'translationRequirements':
        return value is String;
      case 'customCSS':
        return value is String && !_unsafeCss.hasMatch(value);
      case 'pageTurningType':
        return value is int && value >= 0 && value <= 4;
      case 'customPageTurnConfig':
        return value is String && RegExp(r'^[0-3](,[0-3]){8}$').hasMatch(value);
      case 'annotationColor':
        return value is String && RegExp(r'^[a-fA-F0-9]{6}$').hasMatch(value);
      case 'annotationType':
        return value is String && {'highlight', 'underline'}.contains(value);
      case 'readingInfo':
      case 'readStyle':
      case 'readTheme':
      case 'readingRules':
      case 'excerptShareFont':
      case 'font':
      case 'bgimg':
      case 'pdfConfig':
        if (value is! String || value.length > 32768) return false;
        final json = jsonDecode(value);
        return json is Map && json.isNotEmpty && _validObject(field, json);
      default:
        return value is bool;
    }
  }

  // Only accept the portable display fields understood by native readers.
  // Local resources use opaque IDs, never paths, arbitrary URLs or grants.
  static bool _validObject(String field, Map data) {
    bool only(Set<String> keys) => data.keys.every(keys.contains);
    bool number(Object? n, num min, num max) =>
        n is num && n >= min && n <= max;
    switch (field) {
      case 'readingInfo':
        return only({'header', 'footer'}) &&
            data.values.every((row) =>
                row is Map &&
                row.entries.every((e) => switch (e.key) {
                      'left' || 'center' || 'right' => {
                          'none',
                          'chapterTitle',
                          'chapterProgress',
                          'bookProgress',
                          'battery',
                          'time',
                          'batteryAndTime'
                        }.contains(e.value),
                      'verticalMargin' || 'leftMargin' || 'rightMargin' =>
                        number(e.value, 0, 80),
                      'fontSize' => number(e.value, 8, 24),
                      _ => false,
                    }));
      case 'readStyle':
        const keys = {
          'fontSize',
          'fontFamily',
          'fontWeight',
          'lineHeight',
          'letterSpacing',
          'wordSpacing',
          'paragraphSpacing',
          'sideMargin',
          'topMargin',
          'bottomMargin',
          'indent',
          'maxColumnCount',
          'headingFontSize',
          'columnThreshold'
        };
        return only(keys) &&
            data.entries.every((e) => e.key == 'fontFamily'
                ? e.value is String &&
                    !RegExp(r'[/\\\x00-\x1f]').hasMatch(e.value)
                : e.value is num);
      case 'readTheme':
        final color = RegExp(r'^[a-fA-F0-9]{8}$');
        return only({
              'id',
              'paper',
              'backgroundColor',
              'textColor',
              'backgroundImagePath'
            }) &&
            (data['backgroundImagePath'] ?? '') == '' &&
            {null, 'app', 'pine', 'indigo', 'clay', 'violet', 'sea', 'amber'}
                .contains(data['paper']) &&
            ['textColor', 'backgroundColor']
                .every((k) => data[k] is String && color.hasMatch(data[k]));
      case 'excerptShareFont':
      case 'font':
        final name = data['name'];
        if (name == 'system' || name == 'book') {
          return only({'name', 'label', 'path'}) &&
              data.values.every((v) => v == name);
        }
        return only({'name'}) &&
            name is String &&
            RegExp(r'^anxFont_[a-f0-9]{12}$').hasMatch(name);
      case 'bgimg':
        bool resource(Object? name) =>
            name is String &&
            switch (data['type']) {
              'none' => name == 'none',
              'localFile' => RegExp(r'^[a-f0-9]{64}$').hasMatch(name),
              'assets' => RegExp(
                      r'^(bg[1-6]|paper_(pine|indigo|clay|violet|sea|amber)(_night)?)\.jpg$')
                  .hasMatch(name),
              _ => false,
            };
        return only({
              'type',
              'path',
              'nightPath',
              'enabled',
              'alignment',
              'selectedMode',
              'blur',
              'opacity'
            }) &&
            resource(data['path']) &&
            (!data.containsKey('enabled') || data['enabled'] is bool) &&
            (data['nightPath'] == null || resource(data['nightPath'])) &&
            {null, 'day', 'night'}.contains(data['selectedMode']) &&
            {'center', 'top', 'bottom', 'left', 'right'}
                .contains(data['alignment']) &&
            number(data['blur'] ?? 0, 0, 20) &&
            number(data['opacity'] ?? 1, .1, 1);
      case 'readingRules':
        return only({'convertChineseMode', 'bionicReading'}) &&
            data['bionicReading'] is bool &&
            {'none', 's2t', 't2s'}.contains(data['convertChineseMode']);
      case 'pdfConfig':
        return data.entries.every((e) => switch (e.key) {
              'viewMode' => {
                  'verticalScroll',
                  'horizontalScroll',
                  'facingPages'
                }.contains(e.value),
              'colorMode' => {'original', 'darkInvert', 'sepia', 'followTheme'}
                  .contains(e.value),
              'marginCropMode' => {'off', 'auto', 'manual'}.contains(e.value),
              'columnOrder' => {'auto', 'original', 'leftFirst', 'rightFirst'}
                  .contains(e.value),
              'readingDirection' => {'ltr', 'rtl'}.contains(e.value),
              'horizontalScrollLock' ||
              'useOddEvenCrop' ||
              'coverPageSeparate' =>
                e.value is bool,
              'rotationQuarterTurns' => e.value is int && number(e.value, 0, 3),
              'manualCropPercent' ||
              'rightCropPercent' =>
                number(e.value, 0, .22),
              'reflowFontSize' => number(e.value, 12, 32),
              _ => false,
            });
      default:
        return false;
    }
  }

  // Only an edition verified against the actual stored original can use a
  // native book override. A TXT digest does not identify its generated EPUB.
  String? _bookKind(String key, String? sha) {
    final row = db.getBook(key);
    if (row == null ||
        row.record.isDeleted ||
        sha == null ||
        row.fileSha256 != sha ||
        !RegExp(r'^md5:[a-f0-9]{32}$').hasMatch(key) ||
        key != 'md5:${row.record.fileMd5?.toLowerCase()}' ||
        db.getBlobBySha256(sha)?['md5'] != key.substring(4)) {
      return null;
    }
    return switch (row.format) {
      'pdf' => 'pdf',
      'cbz' => 'comic',
      'epub' || 'mobi' || 'fb2' || 'txt' || 'md' || 'markdown' => 'epub',
      _ => null
    };
  }

  static bool _validFlipInterval(Object? value) =>
      value is int && (value == 0 || (value >= 5 && value <= 3600));

  static bool _validBook(String kind, Map data) {
    if (data.isEmpty) return false;
    return switch (kind) {
      'pdf' => _validObject('pdfConfig', data),
      'epub' => data.keys.every({'mode', 'stacked'}.contains) &&
          {'parallel', 'bilingual', 'sentence', 'translation-only'}
              .contains(data['mode']) &&
          (!data.containsKey('stacked') || data['stacked'] is bool),
      'comic' => data.entries.every((e) => switch (e.key) {
            'mode' => _choices['comicDefaultMode']!.contains(e.value),
            'layout' => _choices['comicDefaultLayout']!.contains(e.value),
            'trim' => e.value is bool,
            'comicAutoFlipSeconds' => _validFlipInterval(e.value),
            'width' => e.value is int && e.value >= 20 && e.value <= 100,
            _ => false,
          }),
      _ => false,
    };
  }

  Map<String, dynamic> readBook(String key, String? sha) {
    final kind = _bookKind(key, sha);
    if (kind == null) return {'verified': false};
    final raw = _snapshot()['entries']?[key];
    try {
      final item = raw == null ? null : ThoughtVersions.fromJson(raw as Map);
      if (item?.pending == true) return {'verified': true, 'conflict': true};
      final text = item?.visible;
      final data = text == null ? null : jsonDecode(text);
      if (data != null &&
          (data is! Map ||
              data.length != 1 ||
              data[kind] is! Map ||
              !_validBook(kind, data[kind] as Map))) {
        return {'verified': true, 'conflict': true};
      }
      return {
        'verified': true,
        'kind': kind,
        'revision': item?.primary.encode() ?? '',
        'values': data?[kind],
      };
    } on FormatException {
      return {'verified': true, 'conflict': true};
    } on TypeError {
      return {'verified': true, 'conflict': true};
    }
  }

  int writeBook(
      String key, String? sha, Map<String, dynamic> body, String device) {
    final before = readBook(key, sha);
    if (before['verified'] != true ||
        before['conflict'] == true ||
        before['revision'] != body['revision']) {
      throw StateError('Book preference changed');
    }
    final kind = before['kind'] as String;
    final patch = body['patch'];
    if (body.length != 2 ||
        !body.containsKey('patch') ||
        (patch != null && (patch is! Map || patch.isEmpty))) {
      throw const FormatException();
    }
    final value = patch == null
        ? null
        : <String, dynamic>{
            ...?before['values'] as Map<String, dynamic>?,
            ...patch as Map<String, dynamic>,
          };
    if (value != null && !_validBook(kind, value))
      throw const FormatException();
    // Native readers encode a plain bilingual layout as the absence of an override.
    final reset = value == null ||
        kind == 'epub' &&
            value['mode'] == 'bilingual' &&
            value['stacked'] != true;
    return write({
      key: reset ? null : {kind: value}
    }, device);
  }

  Map<String, dynamic> _snapshot() => PreferencePolicy.filter(
      wire, db.getPreferenceGroup(wire)?['payload'] as Map? ?? {});

  // Legacy file paths are never opened. Match the filename-derived IDs
  // in WorkPreferencesCodec, including separate day and night images.
  static String _portableLegacyReading(String field, String value) {
    String fileName(String raw) {
      final name = raw.replaceAll('\\', '/').split('/').last;
      if (name.isEmpty || name == '.' || name == '..')
        throw const FormatException();
      return name;
    }

    if (field == 'font' || field == 'excerptShareFont') {
      final data = jsonDecode(value) as Map;
      final name = data['name'];
      if (name == 'book' || name == 'system') {
        return jsonEncode({'name': name, 'label': name, 'path': name});
      }
      if (data['path'] is! String) return value;
      final bytes = utf8.encode(fileName(data['path']));
      return jsonEncode({
        'name': 'anxFont_${sha1.convert(bytes).toString().substring(0, 12)}'
      });
    }
    if (field == 'readTheme') {
      final theme = jsonDecode(value) as Map;
      theme['backgroundImagePath'] = '';
      return jsonEncode(theme);
    }
    if (field == 'bgimg') {
      final image = jsonDecode(value) as Map;
      for (final key in ['path', 'nightPath']) {
        final path = image[key];
        if (path == null) continue;
        if (image['type'] == 'assets') {
          image[key] = fileName(path);
        } else if (image['type'] == 'localFile') {
          image[key] = sha256.convert(utf8.encode(fileName(path))).toString();
        }
      }
      return jsonEncode(image);
    }
    if (field != 'readingInfo') return value;
    final flat = jsonDecode(value);
    if (flat is! Map ||
        flat.containsKey('header') ||
        flat.containsKey('footer')) {
      return value;
    }
    const defaults = {
      'headerLeft': 'chapterTitle',
      'headerCenter': 'none',
      'headerRight': 'none',
      'footerLeft': 'batteryAndTime',
      'footerCenter': 'chapterProgress',
      'footerRight': 'bookProgress',
    };
    if (!flat.keys.any(defaults.containsKey)) return value;
    return jsonEncode({
      for (final section in ['header', 'footer'])
        section: {
          for (final side in ['Left', 'Center', 'Right'])
            side.toLowerCase():
                flat[section + side] ?? defaults[section + side],
        }
    });
  }

  Map<String, dynamic> read() {
    final values = <String, dynamic>{};
    final conflicts = <String>[];
    final entries = _snapshot()['entries'] as Map? ?? {};
    final legacy = group == 'ai' || group == 'translation' || group == 'reading'
        ? PreferencePolicy.filter(
            'legacy_settings',
            db.getPreferenceGroup('legacy_settings')?['payload'] as Map? ??
                {})['entries'] as Map?
        : null;
    for (final field in _fields[group]!) {
      final item = entries[field];
      try {
        dynamic value;
        if (item is! Map) {
          if (entries.containsKey(field)) continue;
          final old = legacy?[field];
          if (old is! Map || old['entry'] is! Map) continue;
          value = old['entry']['value'];
          if (group == 'reading' && value is String && value.length <= 32768) {
            value = _portableLegacyReading(field, value);
          }
          if (_valid(field, value)) values[field] = value;
          continue;
        }
        if (group == 'appearance') {
          value = (item['entry'] as Map)['value'];
        } else {
          final register = ThoughtVersions.fromJson(item);
          if (register.pending) {
            conflicts.add(field);
            continue;
          }
          if (register.visible == null) continue;
          value = jsonDecode(register.visible!);
        }
        if (_valid(field, value)) {
          values[field] = value;
        } else if (group == 'translation') {
          // A malformed destination must not silently switch to the default.
          conflicts.add(field);
        }
      } on FormatException {
        conflicts.add(field);
      } on TypeError {
        conflicts.add(field);
      }
    }
    // Match WorkPreferencesCodec's migration order without reviving an old
    // prompt after an explicit reset or a conflict in the current register.
    if (group == 'translation' && !entries.containsKey('translationRequirements')) {
      for (final name in ['aiPrompt_fullTextTranslate', 'aiPrompt_translate']) {
        final raw = entries[name];
        if (raw is! Map) continue;
        try {
          final item = ThoughtVersions.fromJson(raw);
          if (item.pending) {
            conflicts.add('translationRequirements');
            break;
          }
          final value = jsonDecode(item.visible ?? 'null');
          if (value is String && value.trim().isNotEmpty &&
              _valid('translationRequirements', value)) {
            values['translationRequirements'] = value.trim();
            break;
          }
        } on FormatException {
          conflicts.add('translationRequirements');
          break;
        } on TypeError {
          conflicts.add('translationRequirements');
          break;
        }
      }
    }
    return {'values': values, 'conflicts': conflicts};
  }

  // Expose the competing values of editable Web settings only. Keep the
  // register, device identifiers, grants and provider configuration private.
  static const _destinationFields = {
    'translateService',
    'fullTextTranslateService',
    'translationServices',
  };

  Map<String, dynamic>? _review(String field, ThoughtVersions current,
      {String? book, String? sha}) {
    if (!current.pending || group == 'appearance') return null;
    final kind = group == 'books' && field == book ? _bookKind(field, sha) : null;
    if (group == 'books'
        ? kind == null
        : _fields[group]?.contains(field) != true ||
            _destinationFields.contains(field)) {
      return null;
    }
    final choices = <Map<String, dynamic>>[];
    for (final stamp in current.ordered) {
      final raw = current.heads[stamp];
      final value = raw == null ? null : jsonDecode(raw);
      if (raw != null && !_valid(field, value)) return null;
      if (kind != null && value != null && value[kind] == null) return null;
      choices.add({
        'time': stamp.wallTimeMs,
        'value': kind == null ? value : value?[kind],
      });
    }
    return {
      'field': field,
      'revision': sha256.convert(utf8.encode(jsonEncode(current.toJson()))).toString(),
      'choices': choices,
    };
  }

  List<Map<String, dynamic>> reviews({String? book, String? sha}) {
    final entries = _snapshot()['entries'] as Map? ?? {};
    final result = <Map<String, dynamic>>[];
    for (final field in group == 'books' ? [book] : _fields[group]!) {
      if (field is! String || entries[field] is! Map) continue;
      try {
        final review = _review(field, ThoughtVersions.fromJson(entries[field]),
            book: book, sha: sha);
        if (review != null) result.add(review);
      } on FormatException {
        continue;
      } on TypeError {
        continue;
      }
    }
    return result;
  }

  // Called in a write transaction. Resolve by reviewed index, never by
  // accepting a replacement value from the browser.
  int resolve(Map<String, dynamic> choice, String device,
      {String? book, String? sha}) {
    final field = choice['field'];
    final index = choice['index'];
    if (choice.length != 3 || field is! String || index is! int || index < 0 ||
        choice['revision'] is! String) {
      throw const FormatException();
    }
    final snapshot = _snapshot();
    final entries = Map<String, dynamic>.from(snapshot['entries'] as Map? ?? {});
    if (entries[field] is! Map) throw StateError('Setting changed');
    final current = ThoughtVersions.fromJson(entries[field]);
    final review = _review(field, current, book: book, sha: sha);
    if (review == null || review['revision'] != choice['revision'] ||
        index >= current.heads.length) {
      throw StateError('Versions changed');
    }
    final selected = current.heads[current.ordered[index]];
    if (field == 'localReadingSkill.selectedRole' && selected != null) {
      final role = jsonDecode(selected);
      if (role is String) _requireRole(role);
    }
    final stamp = db.nextServerHlc(nodeId: device, observe: current.ordered.first);
    entries[field] = current.write(stamp, selected).toJson();
    return _save(snapshot, entries, [field], device);
  }

  void _requireRole(String value) {
    final row = db.db.select(
        'SELECT payload_json FROM reading_data_items WHERE kind = ? AND item_key = ?',
        ['roles', value]);
    if (row.isEmpty) throw StateError('Unknown role');
    final role = ThoughtVersions.fromJson(
        jsonDecode(row.single['payload_json'] as String));
    if (role.deleted || role.pending) throw StateError('Unavailable role');
  }

  // The native wire format keeps a whole typography or rule object in one
  // register. Concurrent Web edits to different children must both survive.
  // Compare only the user's changed children against the value they saw.
  static Object? _mergeReadingValue(Object? base, Object? edit, Object? current) {
    if (edit == base) return current;
    if (current == base || edit == current) return edit;
    if (edit is Map && current is Map && (base == null || base is Map)) {
      final original = base as Map? ?? {};
      final result = Map<String, dynamic>.from(current);
      for (final key in {...original.keys, ...edit.keys}) {
        if (original[key] == edit[key] &&
            original.containsKey(key) == edit.containsKey(key)) {
          continue;
        }
        final merged = _mergeReadingValue(original[key], edit[key], current[key]);
        if (merged == null && !edit.containsKey(key)) {
          result.remove(key);
        } else {
          result[key as String] = merged;
        }
      }
      return result;
    }
    throw StateError('Reading setting changed');
  }

  Map<String, dynamic> _mergeReadingEdits(Map<String, dynamic> patch) {
    final edits = {...patch};
    final base = edits.remove('_readingBase');
    if (group != 'reading' || base is! Map || base.isEmpty) {
      throw const FormatException();
    }
    final current = read()['values'] as Map;
    for (final entry in base.entries) {
      final key = entry.key;
      final before = entry.value;
      final after = edits[key];
      if (!const {'readStyle', 'readingInfo', 'readingRules', 'bgimg'}.contains(key) ||
          (before != null && !_valid(key, before)) || !_valid(key, after)) {
        throw const FormatException();
      }
      if (current[key] == before) continue;
      edits[key] = jsonEncode(_mergeReadingValue(
          before == null ? null : jsonDecode(before),
          jsonDecode(after),
          current[key] == null ? null : jsonDecode(current[key])));
    }
    return edits;
  }

  int write(Map<String, dynamic> patch, String device) {
    if (patch.containsKey('_readingBase')) patch = _mergeReadingEdits(patch);
    final snapshot = _snapshot();
    final entries =
        Map<String, dynamic>.from(snapshot['entries'] as Map? ?? {});
    if (patch.isEmpty) throw const FormatException();
    for (final field in patch.keys) {
      final value = patch[field];
      // The service chosen on a device is informative. A Web language edit
      // must not change a native destination, available services, or grants.
      if (group == 'translation' &&
          _destinationFields.contains(field)) {
        throw const FormatException();
      }
      if (!_valid(field, value)) throw const FormatException();
      final previous = entries[field];
      if (group == 'appearance') {
        final stamp = db.nextServerHlc(
            nodeId: device,
            observe: HlcTimestamp.parse(
                previous is Map ? previous['hlc']?.toString() : null));
        entries[field] = {
          'hlc': stamp.encode(),
          'entry': {
            'type': value is int
                ? 'int'
                : value is bool
                    ? 'bool'
                    : 'string',
            'value': value
          },
        };
      } else {
        final register =
            previous == null ? null : ThoughtVersions.fromJson(previous as Map);
        if (register?.pending == true)
          throw StateError('Conflicting preference');
        final stamp =
            db.nextServerHlc(nodeId: device, observe: register?.primary);
        // Clearing the default custom role must be visible to existing native
        // clients. A register deletion suppresses both stale and legacy values.
        if (field == 'localReadingSkill.selectedRole' && value is String) {
          _requireRole(value);
        }
        final encoded = value == null
            ? null
            : jsonEncode(
                group == 'narration' ? (value as num).toDouble() : value);
        entries[field] = (register?.write(stamp, encoded) ??
                ThoughtVersions.initial(stamp, encoded))
            .toJson();
      }
    }
    return _save(snapshot, entries, patch.keys, device);
  }

  int _save(Map<String, dynamic> snapshot, Map<String, dynamic> entries,
      Iterable<String> fields, String device) {
    final result = PreferencePolicy.filter(wire, {
      ...snapshot,
      if (group == 'appearance')
        'deviceId': device
      else ...{
        'version': 1,
        'device': device,
        'names': {...?snapshot['names'] as Map?, device: 'Web'},
      },
      'entries': entries,
    });
    if (!fields.every((result['entries'] as Map).containsKey)) {
      throw const FormatException();
    }
    return db.upsertPreferenceInTxn(
        prefGroup: wire,
        payload: result,
        hlc: db.nextServerHlc(nodeId: device),
        sourceDevice: device);
  }
}
