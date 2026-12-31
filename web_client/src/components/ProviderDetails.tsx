import { modelLabel, modelList } from '../api/optionalModels';
import type { AiProviderConfig, AiTestDraft, ServiceKeySlot } from '../api/types';

// Submit one model and one enabled credential. The server independently checks
// the saved revision, address, provider protocol, model protocol and key slot.
export function testDraft(
  p: AiProviderConfig,
  saved: AiProviderConfig | undefined,
  model: string,
): AiTestDraft | undefined {
  const baseUrl = p.baseUrl.trim();
  if (!model || !modelList(p).includes(model) || p.enabled === false || !baseUrl) return;
  try {
    const url = new URL(baseUrl);
    if (
      !['http:', 'https:'].includes(url.protocol) ||
      /[\s\\?#]/.test(baseUrl) ||
      url.username ||
      url.password
    )
      return;
  } catch {
    return;
  }
  const draft = {
    model,
    baseUrl,
    protocol: p.protocol,
    modelProtocol: p.modelProtocols?.[model] ?? p.protocol,
  };
  const keys = (p.apiKeys ?? []).filter((k) => k.enabled !== false);
  const entered =
    (p.primaryEnabled !== false && !p.clearApiKey && p.apiKey?.trim()) ||
    keys.find((k) => k.key?.trim())?.key?.trim();
  if (entered) return { ...draft, key: entered };
  if (
    !saved ||
    saved.id !== p.id ||
    saved.available === false ||
    saved.enabled === false ||
    saved.baseUrl !== baseUrl ||
    saved.protocol !== p.protocol ||
    (saved.modelProtocols?.[model] ?? saved.protocol) !== draft.modelProtocol
  )
    return;
  if (
    p.primaryEnabled !== false &&
    !p.clearApiKey &&
    saved.primaryEnabled !== false &&
    ((p.hasApiKey && saved.hasApiKey) || (!saved.hasApiKey && !saved.apiKeys?.length))
  )
    return { ...draft, savedSlot: 'primary' };
  const slot = keys.find(
    (k) => k.hasApiKey && saved.apiKeys?.some((s) => s.id === k.id && s.enabled && s.hasApiKey),
  );
  if (slot) return { ...draft, savedSlot: slot.id };
}

export function clearKeys(provider: AiProviderConfig): Partial<AiProviderConfig> {
  return {
    apiKey: '',
    hasApiKey: false,
    apiKeyPreview: '',
    apiKeys: provider.apiKeys?.map((k) => ({ ...k, key: '', hasApiKey: false })),
  };
}

export function ProviderDetails({
  provider: p,
  onPatch: patch,
  onTest,
  canTest,
}: {
  provider: AiProviderConfig;
  onPatch: (changes: Partial<AiProviderConfig>) => void;
  onTest?: (model: string) => void;
  canTest?: (model: string) => boolean;
}) {
  const keys = p.apiKeys ?? [];
  const updateKey = (id: string, data: Partial<ServiceKeySlot>) =>
    patch({ apiKeys: keys.map((k) => (k.id === id ? { ...k, ...data } : k)) });
  return (
    <div className="space-y-2">
      <label className="flex items-center gap-2">
        <input
          type="checkbox"
          checked={p.enabled !== false}
          onChange={(e) => patch({ enabled: e.target.checked })}
        />
        启用这个供应商
      </label>
      <details className="rounded-xl border p-3" style={{ borderColor: 'var(--anx-outline-variant)' }}>
        <summary className="cursor-pointer font-medium">按模型调整协议与上下文</summary>
        <p className="mt-2 text-xs opacity-70">留空时使用上方的默认值。</p>
        {modelList(p).map((model) => (
          <div
            key={model}
            className="mt-3 grid min-w-0 items-center gap-2 sm:grid-cols-[minmax(0,1fr)_10rem_8rem]"
          >
            <div className="flex flex-wrap items-center justify-between gap-1">
              <span className="break-all">{modelLabel(p, model)}</span>
              {onTest && (
                <button
                  type="button"
                  className="rounded border px-2 py-1 disabled:opacity-50"
                  aria-label={'测试模型 ' + model}
                  disabled={!canTest?.(model)}
                  onClick={() => onTest(model)}
                >
                  测试
                </button>
              )}
            </div>
            <select
              className="anx-field"
              aria-label={model + ' 的协议'}
              value={p.modelProtocols?.[model] ?? ''}
              onChange={(e) => {
                const next = { ...p.modelProtocols };
                if (e.target.value) next[model] = e.target.value as AiProviderConfig['protocol'];
                else delete next[model];
                // Re-enter draft secrets after changing the selected destination protocol.
                // Keep saved-key indicators so unchanged models remain testable.
                const changed = (next[model] ?? p.protocol) !== (p.modelProtocols?.[model] ?? p.protocol);
                const reset = changed && (p.apiKey || keys.some((k) => k.key));
                if (reset && !window.confirm('更改模型协议将清空该供应商尚未保存的密钥。继续吗？')) return;
                patch({
                  modelProtocols: next,
                  ...(reset ? { apiKey: '', apiKeys: keys.map((k) => ({ ...k, key: '' })) } : {}),
                });
              }}
            >
              <option value="">跟随供应商</option>
              <option value="openai">Chat Completions</option>
              <option value="responses">Responses</option>
              <option value="anthropic">Anthropic</option>
              <option value="gemini">Gemini</option>
            </select>
            <input
              type="number"
              min={1024}
              max={10000000}
              className="anx-field"
              aria-label={model + ' 的上下文上限'}
              value={p.modelContextLimits?.[model] ?? ''}
              placeholder={String(p.contextLimit ?? 256000)}
              onChange={(e) => {
                const next = { ...p.modelContextLimits };
                if (e.target.value) next[model] = Number(e.target.value);
                else delete next[model];
                patch({ modelContextLimits: next });
              }}
            />
          </div>
        ))}
      </details>
      <details className="rounded-xl border p-3" style={{ borderColor: 'var(--anx-outline-variant)' }}>
        <summary className="cursor-pointer font-medium">
          多密钥管理{keys.length > 0 ? ' · 另有 ' + keys.length + ' 个' : ''}
        </summary>
        <p className="mt-2 text-xs leading-relaxed opacity-70">
          新对话轮流使用已启用的密钥。同一对话会优先沿用原密钥。停用所有密钥后暂停调用。
        </p>
        <label className="mt-2 flex items-center gap-2">
          <input
            type="checkbox"
            checked={p.primaryEnabled !== false}
            onChange={(e) => patch({ primaryEnabled: e.target.checked })}
          />
          启用下方主密钥
        </label>
        {keys.map((k, i) => (
          <div className="mt-3 grid items-center gap-2 sm:grid-cols-[1fr_1.5fr_auto_auto]" key={k.id}>
            <input
              className="anx-field"
              aria-label={'密钥 ' + (i + 2) + ' 的备注'}
              placeholder="备注（可选）"
              value={k.label ?? ''}
              onChange={(e) => updateKey(k.id, { label: e.target.value })}
            />
            <input
              type="password"
              autoComplete="new-password"
              className="anx-field"
              aria-label={'备用密钥 ' + (i + 1)}
              placeholder={k.hasApiKey ? '已保存，留空保持' : '输入密钥'}
              value={k.key ?? ''}
              onChange={(e) => updateKey(k.id, { key: e.target.value })}
            />
            <label className="flex items-center gap-1">
              <input
                type="checkbox"
                checked={k.enabled}
                onChange={(e) => updateKey(k.id, { enabled: e.target.checked })}
              />
              启用
            </label>
            <button
              type="button"
              className="p-1 text-[var(--anx-error)]"
              onClick={() => patch({ apiKeys: keys.filter((v) => v.id !== k.id) })}
            >
              移除
            </button>
          </div>
        ))}
        <button
          type="button"
          className="mt-3 rounded-xl border px-3 py-1.5"
          onClick={() => patch({ apiKeys: [...keys, { id: crypto.randomUUID(), enabled: true }] })}
        >
          添加密钥
        </button>
      </details>
      {p.available === false && <p role="status">已保存的供应商或密钥处于停用状态。启用后请保存配置。</p>}
    </div>
  );
}
