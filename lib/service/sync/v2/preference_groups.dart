import 'package:anx_reader/config/shared_preference_provider.dart';

import 'book_settings_codec.dart';
import 'provider_settings_sync.dart';
import 'service_settings_codec.dart';
import 'work_preferences_codec.dart';

enum PreferenceGroup {
  narration,
  search,
  translation,
  reading,
  shelf,
  notes,
  comicPdf,
  ai,
  books,
  credentials;

  bool get service => this == narration || this == search;

  bool matches(String key) => switch (this) {
        narration => ServiceSettingsCodec.narrationKeys.contains(key),
        search => ServiceSettingsCodec.searchKeys.contains(key),
        books => BookSettingsCodec.matchesKey(key),
        credentials => key == 'aiProviders' ||
            key.startsWith('translateServiceConfig_') ||
            key.startsWith('aiConfig_') ||
            key.startsWith('aiProvidersV1'),
        _ => WorkPreferencesCodec.matchesKey(name, key),
      };

  Map<String, dynamic> encode(Map<String, dynamic> local,
          {Map<int, String> books = const {},
          bool includeKeys = false,
          Set<String> removedProviders = const {},
          Set<String> removedTranslations = const {}}) =>
      switch (this) {
        narration || search => ServiceSettingsCodec.encode(local,
            narration: this == narration, includeKeys: includeKeys),
        PreferenceGroup.books => BookSettingsCodec.encode(local, books),
        credentials => ProviderCredentialsCodec.encode(local,
            removedProviders: removedProviders,
            removedTranslations: removedTranslations),
        _ => WorkPreferencesCodec.encode(name, local,
            removedProviders: removedProviders,
            removedTranslations: removedTranslations),
      };

  Map<String, dynamic> sanitize(Map<String, dynamic> remote,
          {bool includeKeys = false}) =>
      switch (this) {
        narration || search => ServiceSettingsCodec.sanitize(remote,
            narration: this == narration, includeKeys: includeKeys),
        books => BookSettingsCodec.sanitize(remote),
        credentials => ProviderCredentialsCodec.sanitize(remote),
        _ => WorkPreferencesCodec.sanitize(name, remote),
      };
}

// These additional grants let the account client revoke a prepared upload
// when e.g. an old general grant has been narrowed to just one service.
enum _Access {
  secrets,
  oldNarration,
  oldTranslation,
  oldReading,
  oldShelf,
  oldAi
}

enum _Following {
  narration,
  search,
  translation,
  reading,
  shelf,
  notes,
  comicPdf,
  ai,
  books
}

class PreferenceAccess {
  final String? scope;
  final Set<PreferenceGroup> active;
  final Set<PreferenceGroup> _configured;
  final Set<PreferenceGroup> _paused;
  final bool includeServiceKeys;
  final bool general, appearance;
  PreferenceAccess._(this.scope, this.active, this._configured, this._paused,
      this.includeServiceKeys, this.general, this.appearance);

  static String _key(String scope, String key) =>
      'localSyncAccount.$scope.preference.$key';
  factory PreferenceAccess.current() {
    final p = Prefs();
    final scope = p.syncAccountScope;
    bool? choice(String name) =>
        scope == null ? null : p.prefs.getBool(_key(scope, name));
    final active = <PreferenceGroup>{};
    final configured = <PreferenceGroup>{};
    final paused = <PreferenceGroup>{};
    for (final g in PreferenceGroup.values) {
      if (g == PreferenceGroup.credentials) {
        continue;
      }
      final v = choice(g.name);
      if (scope != null) configured.add(g);
      if (scope != null && v != false) active.add(g);
      if (choice('follow.${g.name}') == false) paused.add(g);
    }
    return PreferenceAccess._(scope, Set.unmodifiable(active), configured,
        paused, false, p.syncGeneralSettings, p.syncAppearanceSettings);
  }

  bool enabled(PreferenceGroup g) => active.contains(g);
  bool follows(PreferenceGroup g) =>
      g != PreferenceGroup.credentials && enabled(g) && !_paused.contains(g);
  bool inherited(PreferenceGroup g) =>
      !_configured.contains(g) &&
      switch (g) {
        PreferenceGroup.ai ||
        PreferenceGroup.translation ||
        PreferenceGroup.narration =>
          general,
        PreferenceGroup.reading || PreferenceGroup.shelf => appearance,
        _ => false,
      };
  bool legacyAllows(String key) {
    if (scope != null) {
      // The former broad switches now grant only these two independent groups.
      return general && key == 'locale' ||
          appearance &&
              const {'themeMode', 'themeColor', 'trueDarkMode', 'eInkMode'}
                  .contains(key);
    }
    // Older backups could contain arbitrary task-specific prompts and effort
    // settings. Only grant the live, explicitly supported fields on upgrade.
    if ((key.startsWith('aiPrompt_') || key.startsWith('aiEffort_')) &&
        !PreferenceGroup.ai.matches(key) &&
        !PreferenceGroup.translation.matches(key)) {
      return false;
    }
    if (PreferenceGroup.credentials.matches(key)) {
      return false;
    }
    if (_configured.any((g) => g.matches(key))) {
      return false;
    }
    if (_configured.contains(PreferenceGroup.ai) &&
        (key.startsWith('aiPrompt_') ||
            key.startsWith('aiEffort_') ||
            key == 'aiQuickPrompts' ||
            key == 'aiPromptOverrides') &&
        !PreferenceGroup.translation.matches(key)) {
      return false;
    }
    return true;
  }

  // Pausing a follower changes how we apply data, not WebDAV access.
  Iterable<Enum> get transferGrants => grants.where((g) => g is! _Following);

  Set<Enum> get grants => {
        ...active,
        for (final g in active)
          if (follows(g)) _Following.values.byName(g.name),
        if (includeServiceKeys) _Access.secrets,
        if (inherited(PreferenceGroup.ai)) _Access.oldAi,
        if (inherited(PreferenceGroup.narration)) _Access.oldNarration,
        if (inherited(PreferenceGroup.translation)) _Access.oldTranslation,
        if (inherited(PreferenceGroup.shelf)) _Access.oldShelf,
        if (inherited(PreferenceGroup.reading)) _Access.oldReading,
      };

  Future<void> _write(String name, bool value) async {
    final account = scope;
    if (account == null ||
        account != Prefs().syncAccountScope ||
        !await Prefs().setReadingDataSyncEnabled(_key(account, name), value))
      throw StateError('Anx Cloud account unavailable');
  }

  Future<void> setEnabled(PreferenceGroup g, bool value) {
    if (g == PreferenceGroup.credentials) {
      throw ArgumentError('Use the existing provider permission');
    }
    return _write(g.name, value);
  }

  Future<void> setFollow(PreferenceGroup g, bool value) =>
      _write('follow.${g.name}', value);
  Future<void> setIncludeServiceKeys(bool value) =>
      _write('includeKeys', value);
}
