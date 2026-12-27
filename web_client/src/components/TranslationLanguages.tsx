// Keep the device language codes, including compatibility with web libraries that saved en-US.
const languages: Record<string, string> = {
  en: 'English',
  'zh-CN': '简体中文',
  'zh-TW': '繁體中文',
  ar: 'العربية',
  bg: 'Български',
  ca: 'Català',
  'crh-Latn': 'Qırımtatarca',
  crh: 'Къырымтатарджа',
  hr: 'Hrvatski',
  cs: 'Čeština',
  da: 'Dansk',
  nl: 'Nederlands',
  fi: 'Suomi',
  fr: 'Français',
  de: 'Deutsch',
  el: 'Ελληνικά',
  hi: 'हिन्दी',
  hu: 'Magyar',
  id: 'Indonesia',
  it: 'Italiano',
  ja: '日本語',
  ko: '한국어',
  ms: 'Melayu',
  mt: 'Malti',
  nb: 'Norsk Bokmål',
  pl: 'Polski',
  pt: 'Português',
  ro: 'Română',
  ru: 'Русский',
  sk: 'Slovenčina',
  sl: 'Slovenščina',
  es: 'Español',
  sv: 'Svenska',
  ta: 'தமிழ்',
  te: 'తెలుగు',
  th: 'ไทย',
  tr: 'Türkçe',
  uk: 'Українська',
  vi: 'Tiếng Việt',
};
export function TranslationLanguages({ value, source }: { value: string; source?: boolean }) {
  return (
    <>
      {source && <option value="auto">自动识别</option>}
      {value && !Object.hasOwn(languages, value) && value !== 'auto' && (
        <option value={value}>{value === 'en-US' ? 'English (US)' : value}</option>
      )}
      {Object.entries(languages).map(([code, name]) => (
        <option key={code} value={code}>
          {name} ({code})
        </option>
      ))}
    </>
  );
}
