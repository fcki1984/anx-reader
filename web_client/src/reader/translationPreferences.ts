import { api, requestJson } from '../api/client';

type Values = Record<string, unknown>;
export type TranslationTarget = {
  scope: string;
  provider: string;
  host: string;
  model: string;
  sourceLang: string;
  targetLang: string;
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

export async function translationTarget(bookKey: string, overrides: ReturnType<typeof languageOverrides>) {
  const query = new URLSearchParams({ bookKey, ...overrides });
  const profile = await requestJson<TranslationTarget>('/api/translate/profile?' + query);
  if (!profile.scope) throw Error('无法核对当前翻译设置。');
  return profile;
}

export async function translateSelection(text: string, bookKey: string, current: () => boolean) {
  const shared = await requestJson<{ values: Values; conflicts: string[] }>(
    '/api/preferences/values/translation',
  );
  if (
    shared.conflicts.some((k) =>
      ['translateFrom', 'translateTo', 'translateService', 'translationRequirements'].includes(k),
    )
  )
    throw Error('划词翻译设置有冲突，请先在手机或电脑上处理。');
  const overrides = languageOverrides(shared.values, true);
  const target = await translationTarget(bookKey, overrides);
  if (!current()) return '';
  const requested = serviceName(shared.values.translateService);
  const actual = serviceName(target.provider);
  if (
    requested &&
    requested !== actual &&
    !confirm(
      '手机或电脑选用的是' +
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
  const result = await api.translateTexts({ texts: [text], bookKey, scope: target.scope, ...overrides });
  return result.translation;
}
