import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { serviceName } from '../reader/translationPreferences';
import { TranslationLanguages } from './TranslationLanguages';
import { SelectionSettings } from './SelectionSettings';
import { SelectionSearchSettings } from './SelectionSearchSettings';

export function SharedTranslationSettings({ revision }: { revision?: number }) {
  const { values, ready, saving, failed, conflicts, save } = useSharedPreferences('translation');
  const services = values.translationServices;
  return (
    <section className="space-y-3 rounded-xl bg-[var(--anx-surface)] p-3 text-sm">
      <h3 className="font-semibold">划词和全文翻译语言</h3>
      <p className="text-xs opacity-75">
        与手机和电脑共享。这里指定的语言优先于对应云库服务的默认语言。
      </p>
      {[
        ['划词', 'translateFrom', 'translateTo', 'translateService'],
        ['全文', 'fullTextTranslateFrom', 'fullTextTranslateTo', 'fullTextTranslateService'],
      ].map(([label, from, to, provider]) => (
        <div key={from}>
          <div className="flex items-center justify-between gap-2">
            <strong>{label}翻译</strong>
            {values[provider] != null && <small>此前的本机设置 · {serviceName(values[provider])}</small>}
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
        <p className="text-xs opacity-75">
          此前在本机添加过 {services.map(serviceName).join('、')}。跟随云库的设备使用上方保存的云库服务。
        </p>
      )}
      <PreferenceConflicts group="translation" fields={conflicts} />
      {failed && <p role="alert">翻译偏好未能同步，请联网后重试。</p>}
      <SelectionSettings revision={revision} />
      <SelectionSearchSettings />
    </section>
  );
}
