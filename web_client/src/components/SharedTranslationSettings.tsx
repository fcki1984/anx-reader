import { useSharedPreferences } from '../theme/sharedPreferences';
import { serviceName } from '../reader/translationPreferences';
import { TranslationLanguages } from './TranslationLanguages';

export function SharedTranslationSettings() {
  const { values, ready, saving, failed, conflicts, save } = useSharedPreferences('translation');
  const services = values.translationServices;
  return (
    <section className="space-y-3 rounded-xl bg-[var(--anx-surface)] p-3 text-sm">
      <h3 className="font-semibold">划词和全文翻译语言</h3>
      <p className="text-xs opacity-75">
        与手机和电脑共享。单独指定的语言优先于云库服务默认值。网页始终使用云库配置的翻译引擎。
      </p>
      {[
        ['划词', 'translateFrom', 'translateTo', 'translateService'],
        ['全文', 'fullTextTranslateFrom', 'fullTextTranslateTo', 'fullTextTranslateService'],
      ].map(([label, from, to, provider]) => (
        <div key={from}>
          <div className="flex items-center justify-between gap-2">
            <strong>{label}翻译</strong>
            {values[provider] != null && <small>原生端 · {serviceName(values[provider])}</small>}
          </div>
          <div className="grid grid-cols-2 gap-2">
            {[from, to].map((field) => {
              const value = values[field] === 'Auto' ? 'auto' : String(values[field] ?? '');
              const source = field === from;
              return (
                <label key={field} className="min-w-0">
                  <span className="text-xs opacity-75">{source ? '源语言' : '目标语言'}</span>
                  <select
                    className="anx-field"
                    aria-label={label + (source ? '源语言' : '目标语言')}
                    disabled={!ready || saving || conflicts.includes(field)}
                    value={value}
                    onChange={(e) => {
                      const next = e.target.value;
                      void save({ [field]: next === 'auto' ? 'Auto' : next || null }).catch(() => {});
                    }}
                  >
                    <option value="">跟随默认</option>
                    <TranslationLanguages source={source} value={value} />
                  </select>
                </label>
              );
            })}
          </div>
        </div>
      ))}
      {Array.isArray(services) && services.length > 0 && (
        <p className="text-xs opacity-75">原生端已添加 · {services.map(serviceName).join('、')}</p>
      )}
      {conflicts.length > 0 && <p role="alert">部分设置有冲突，请先在手机或电脑上处理。</p>}
      {failed && <p role="alert">翻译偏好未能同步，请联网后重试。</p>}
    </section>
  );
}
