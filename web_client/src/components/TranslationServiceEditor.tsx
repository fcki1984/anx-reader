import type { TranslateServiceConfig as Config } from '../api/types';
import { TranslationLanguages } from './TranslationLanguages';

export function TranslationServiceEditor({
  label,
  value,
  change,
  model,
}: {
  label: string;
  value: Config;
  change: (config: Config) => void;
  model?: string;
}) {
  const destination = (patch: Partial<Config>) =>
    change({ ...value, ...patch, apiKey: '', hasApiKey: false, clearApiKey: false });
  const ready = value.provider === 'ai'
    ? !!model
    : !!value.baseUrl.trim() ||
      (value.provider !== 'custom' && !!(value.apiKey?.trim() || (value.hasApiKey && !value.clearApiKey)));
  return (
    <div className="space-y-2 text-sm">
      <label className="block">
        {label}翻译引擎
        <select
          aria-label={label + '翻译引擎'}
          className="anx-field"
          value={value.provider}
          onChange={(e) =>
            destination({ provider: e.target.value as Config['provider'], baseUrl: '', region: '' })
          }
        >
          <option value="ai">AI 翻译 · {model || '待配置'}</option>
          <option value="deepl">DeepL API</option>
          <option value="google">Google Translate</option>
          <option value="microsoft">Microsoft Translator</option>
          <option value="custom">自定义 HTTP 接口</option>
        </select>
      </label>
      <div className="grid grid-cols-2 gap-2">
        {(['sourceLang', 'targetLang'] as const).map((field) => (
          <label key={field} className="min-w-0">
            {label}默认{field === 'sourceLang' ? '源' : '目标'}语言
            <select
              aria-label={label + '默认' + (field === 'sourceLang' ? '源' : '目标') + '语言'}
              className="anx-field"
              value={value[field]}
              onChange={(e) => change({ ...value, [field]: e.target.value })}
            >
              <TranslationLanguages source={field === 'sourceLang'} value={value[field]} />
            </select>
          </label>
        ))}
      </div>
      {value.provider !== 'ai' && (
        <>
          <label className="block">
            {label}接口地址
            <input
              className="anx-field"
              type="url"
              value={value.baseUrl}
              onChange={(e) => destination({ baseUrl: e.target.value })}
              placeholder={value.provider === 'custom' ? '必填，使用完整 HTTP(S) 地址' : '留空使用官方地址'}
            />
          </label>
          {value.provider === 'microsoft' && (
            <label className="block">
              {label}服务区域
              <input
                className="anx-field"
                value={value.region ?? ''}
                onChange={(e) => destination({ region: e.target.value })}
              />
            </label>
          )}
          <label className="block">
            {label}翻译密钥
            <input
              type="password"
              autoComplete="new-password"
              className="anx-field"
              value={value.apiKey ?? ''}
              onChange={(e) => change({ ...value, apiKey: e.target.value, clearApiKey: false })}
              placeholder={value.hasApiKey ? '已保存密钥，留空不变' : '翻译服务 API Key'}
            />
          </label>
          {value.hasApiKey && (
            <label className="block">
              <input
                type="checkbox"
                checked={!!value.clearApiKey}
                onChange={(e) => change({ ...value, clearApiKey: e.target.checked, apiKey: '' })}
              />{' '}
              清除已保存的{label}翻译密钥
            </label>
          )}
          <p className="text-xs opacity-75">更换引擎、地址或区域后请重新填写密钥。</p>
        </>
      )}
      {!ready && <p className="text-sm">服务尚未配齐，保存后{label}翻译将暂停，不会改用其他引擎。</p>}
    </div>
  );
}
