import { api, requestJson } from '../api/client';
import { requireScene } from '../api/scenePermissions';
import { revokeSelectionTranslation, selectionPreferenceKey, selectionPreferences, type SelectionConsent } from './selectionPreferences';

type Values = Record<string, unknown>;
export type TranslationTarget = {
  scope: string;
  provider: string;
  host: string;
  model: string;
  sourceLang: string;
  targetLang: string;
  destination?: string;
  available?: boolean;
  independent?: boolean;
};

const names: Record<string, string> = {
  googleWeb: 'Google 网页',
  bingWeb: '必应网页',
  ai: 'AI',
  microsoftApi: 'Microsoft Translator',
  microsoft: 'Microsoft Translator',
  googleApi: 'Google Translate',
  deepl: 'DeepL',
  google: 'Google Translate',
  custom: '自定义 HTTP',
};
export function serviceName(id: unknown) {
  return typeof id === 'string' ? (names[id] ?? id) : '';
}

export function languageOverrides(values: Values, single = false) {
  const from = values[single ? 'translateFrom' : 'fullTextTranslateFrom'];
  const to = values[single ? 'translateTo' : 'fullTextTranslateTo'];
  return {
    ...(typeof from === 'string' && from ? { sourceLang: from === 'Auto' ? 'auto' : from } : {}),
    ...(typeof to === 'string' && to ? { targetLang: to } : {}),
  };
}

export async function translationTarget(
  bookKey: string,
  overrides: ReturnType<typeof languageOverrides>,
  selection = false,
) {
  const query = new URLSearchParams({ bookKey, ...overrides, ...(selection ? { usage: 'selection' } : {}) });
  const profile = await requestJson<TranslationTarget>('/api/translate/profile?' + query);
  if (!profile.scope) throw Error('无法核对当前翻译设置。');
  return profile;
}

export function translationLabel(target: TranslationTarget) {
  return [serviceName(target.provider), target.host, target.model].filter(Boolean).join(' · ');
}

export type PartialTranslation = {
  scope: string;
  parts: { source: string; translation: string }[];
};

type SelectionOptions = {
  resume?: PartialTranslation;
  onPartial?: (value: PartialTranslation) => void;
  languages?: ReturnType<typeof languageOverrides>;
  automatic?: SelectionConsent;
  stillSelected?: () => Promise<boolean>;
  destination?: string;
  onTarget?: (target: TranslationTarget) => void;
};

export async function selectionProfile(bookKey: string, languages?: SelectionOptions['languages']) {
  const shared = await requestJson<{ values: Values; conflicts: string[] }>(
    '/api/preferences/values/translation',
  );
  if (
    shared.conflicts.some((k) =>
      ['translateFrom', 'translateTo', 'translateService', 'translationRequirements'].includes(k),
    )
  )
    throw Error('选文翻译设置有冲突，请先在「设置 → 翻译」核对。');
  const overrides = { ...languageOverrides(shared.values, true), ...languages };
  const target = await translationTarget(bookKey, overrides, true);
  return { target, overrides, requested: serviceName(shared.values.translateService) };
}

export async function translateSelection(
  text: string,
  bookKey: string,
  current: () => boolean,
  options: SelectionOptions = {},
) {
  const consent = options.automatic;
  const library = consent && selectionPreferenceKey();
  const { target, overrides, requested } = await selectionProfile(bookKey, options.languages);
  if (!current()) return '';
  if (consent && library !== selectionPreferenceKey()) throw Error('书库已切换，未发送。');
  if (consent && (!target.destination || consent.destination !== target.destination || target.available !== true)) {
    revokeSelectionTranslation(consent);
    throw Error('选文翻译服务已变更或不可用，自动翻译已关闭。请在设置中重新确认。');
  }
  if (options.destination && options.destination !== target.destination)
    throw Error('选文翻译服务已变更，请关闭结果后重新选择翻译。');
  if (target.available === false) throw Error('选文翻译服务不可用，请检查云库服务的地址、密钥或 AI 模型。');
  if (target.provider === 'ai') requireScene('translate');
  const actual = serviceName(target.provider);
  if (
    !consent &&
    !target.independent &&
    requested &&
    requested !== actual &&
    !confirm(
      '云库保留的旧版服务选择是' +
        requested +
        '。网页将通过云库的' +
        actual +
        '（' +
        (target.host || target.model || '云库服务') +
        '）翻译为 ' +
        target.targetLang +
        '。发送这段文字？',
    )
  )
    throw Error('已取消，未发送原文。');
  if (consent && (
    !(await options.stillSelected?.()) ||
    !current() ||
    library !== selectionPreferenceKey() ||
    selectionPreferences().translation?.destination !== consent.destination
  )) throw Error('选文已变化或自动翻译已关闭，未发送。');
  if (!current()) return '';
  const previous = options.resume;
  if (previous && (previous.scope !== target.scope || previous.parts.map(p => p.source).join('') !== text.trim()))
    throw Error('选文、译名表或翻译设置已变更，请重新翻译。');
  options.onTarget?.(target);
  const texts = previous ? previous.parts.filter(p => !p.translation).map(p => p.source) : [text];
  const result = await api.translateTexts({
    texts, bookKey, usage: 'selection', scope: target.scope, provider: target.provider, ...overrides,
  });
  if (!current()) return '';
  if (!previous && !result.parts) return result.translation;
  let index = 0;
  const parts = previous
    ? previous.parts.flatMap(part => {
        if (part.translation) return [part];
        if (result.parts && texts.length === 1) return result.parts;
        const translated = result.translations[index++] ?? '';
        // The hub trims the ends of a standalone request. A retried piece
        // can still own the newline or space between two translated pieces.
        return [{ source: part.source, translation: translated
          ? part.source.replace(/\S[\s\S]*\S|\S/u, () => translated.trim()) : '' }];
      })
    : result.parts!;
  if (parts.every(p => p.translation)) return parts.map(p => p.translation).join('');
  options.onPartial?.({ scope: target.scope, parts });
  return '';
}
