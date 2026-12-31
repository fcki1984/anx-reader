import { useNativeHost } from '../nativeHost';
import { PreferenceConflicts } from '../components/PreferenceConflicts';
import { useEffect, useState } from 'react';
import { onReaderStateChange } from '../reader/readerState';
import { SpeechVoicePicker } from '../reader/SpeechVoicePicker';
import { browserVoice, saveBrowserVoice, SpeechPreview, systemVoiceKey } from '../reader/TtsControlBar';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { Volume2 } from 'lucide-react';
import type { TtsServiceConfig } from '../api/types';

const engines = {
  browser: ['浏览器系统语音', '', ''],
  openai: ['OpenAI 兼容', 'https://api.openai.com/v1', 'alloy'],
  custom: ['自定义接口', '', ''],
  azure: ['Azure', 'https://eastasia.tts.speech.microsoft.com/cognitiveservices/v1', 'zh-CN-XiaoxiaoNeural'],
  aliyun: ['阿里云', 'https://nls-gateway.aliyuncs.com/stream/v1/tts', 'xiaoyun'],
} as const;

export function SpeechSettings({
  initial,
  save,
  busy,
}: {
  initial: TtsServiceConfig;
  save: (draft: TtsServiceConfig) => Promise<void>;
  busy: boolean;
}) {
  const native = useNativeHost();
  const [savedVoice, setSavedVoice] = useState(browserVoice);
  const [voiceDraft, setSystemVoice] = useState<string>();
  const systemVoice = voiceDraft ?? savedVoice;
  useEffect(() => onReaderStateChange((keys) => {
    if (keys.includes(systemVoiceKey())) setSavedVoice(browserVoice());
  }), []);
  const [changes, setDraft] = useState<TtsServiceConfig>();
  const draft = changes ?? initial;
  const narration = useSharedPreferences('narration');
  const [rate, setRate] = useState<number>();
  const speed =
    rate ?? (typeof narration.values.ttsRate === 'number' ? narration.values.ttsRate : draft.speed);
  const [syncError, setSyncError] = useState(false);
  const [secrets, setSecrets] = useState<Record<string, string>>({});
  const online = draft.engine !== 'browser';
  const fields = draft.engine === 'aliyun' ? ['appkey', 'accessKeyId', 'accessKeySecret'] : ['apiKey'];
  const hasSecret = fields.some((field) => secrets[field]?.trim());
  const partial = hasSecret && fields.some((field) => !secrets[field]?.trim());
  const same = draft.engine === initial.engine && draft.baseUrl === initial.baseUrl;
  const patch = (change: Partial<TtsServiceConfig>) => setDraft({ ...draft, ...change });
  return (
    <form
      className="anx-panel space-y-3 p-5 text-sm"
      onSubmit={async (e) => {
        e.preventDefault();
        if (partial || busy) return;
        const apiKey = !hasSecret ? '' : draft.engine === 'aliyun' ? JSON.stringify(secrets) : secrets.apiKey;
        try {
          await save({ ...draft, speed, apiKey });
          if (!online && voiceDraft !== undefined) {
            saveBrowserVoice(voiceDraft);
            setSavedVoice(voiceDraft);
            setSystemVoice(undefined);
          }
          setSecrets({});
          setDraft(undefined);
          if (rate !== undefined) {
            try {
              await narration.save({ ttsRate: rate });
              setRate(undefined);
              setSyncError(false);
            } catch {
              setSyncError(true);
            }
          }
        } catch {
          // The parent displays the service error. Keep edits for retry.
        }
      }}
    >
      <div className="flex items-center justify-between">
        <h2 className="flex items-center gap-2 text-base font-semibold">
          <Volume2 size={18} color="var(--anx-primary)" /> 朗读服务
        </h2>
        <button
          data-testid="settings-save-tts-btn"
          disabled={busy || partial || narration.saving}
          className="anx-save"
        >
          保存
        </button>
      </div>
      <PreferenceConflicts group="narration" fields={narration.conflicts} />
      <label className="block">
        朗读引擎类型
        <select
          className="anx-field"
          value={draft.engine}
          onChange={(e) => {
            const engine = e.target.value as TtsServiceConfig['engine'];
            setSecrets({});
            patch({
              engine,
              baseUrl: engines[engine][1],
              voice: engines[engine][2],
              model: engine === 'openai' ? 'tts-1' : '',
              instructions: '',
              apiKey: '',
              clearApiKey: false,
            });
          }}
        >
          {Object.entries(engines).map(([id, [label]]) => (
            <option key={id} value={id}>
              {id === 'browser' && native ? '系统语音' : label}
            </option>
          ))}
        </select>
      </label>
      {syncError && <p role="alert">服务已保存，语速未同步，请重试。</p>}
      <label className="block">
        默认语速 · {speed} 倍
        <input
          type="range"
          min={0.25}
          max={2}
          step={0.05}
          value={speed}
          className="block w-full"
          onChange={(e) => setRate(Number(e.target.value))}
        />
      </label>
      {online ? (
        <>
          <label className="block">
            接口地址
            <input
              required
              type="url"
              className="anx-field"
              value={draft.baseUrl}
              onChange={(e) => {
                setSecrets({});
                patch({ baseUrl: e.target.value });
              }}
            />
          </label>
          {draft.engine === 'openai' && <p>可填以 /v1、/audio/speech 或 /chat/completions 结尾的地址。</p>}
          {draft.engine === 'custom' && <p>使用完整地址，保留接口路径。</p>}
          {['openai', 'custom'].includes(draft.engine) && (
            <>
              <label className="block">
                朗读模型
                <input
                  className="anx-field"
                  value={draft.model}
                  onChange={(e) => patch({ model: e.target.value })}
                />
              </label>
              <label className="block">
                朗读要求
                <textarea
                  className="anx-field"
                  placeholder="可选，例如放慢对话节奏"
                  value={draft.instructions ?? ''}
                  onChange={(e) => patch({ instructions: e.target.value })}
                />
              </label>
            </>
          )}
          {fields.map((field) => (
            <label key={field} className="block">
              {field === 'apiKey' ? '朗读密钥' : field}
              <input
                type="password"
                autoComplete="new-password"
                className="anx-field"
                placeholder={same && initial.hasApiKey ? '已保存，留空保留' : ''}
                value={secrets[field] ?? ''}
                onChange={(e) => {
                  setSecrets({ ...secrets, [field]: e.target.value });
                  patch({ clearApiKey: false });
                }}
              />
            </label>
          ))}
          {partial && <p role="alert">请填写全部三项凭据，或将它们全部留空。</p>}
          {same && initial.hasApiKey && (
            <label className="block">
              <input
                type="checkbox"
                checked={!!draft.clearApiKey}
                onChange={(e) => {
                  setSecrets({});
                  patch({ clearApiKey: e.target.checked });
                }}
              />{' '}
              清除已保存的朗读密钥
            </label>
          )}
          <p>在线朗读和试听会把所读文字发送至所选服务，可能产生费用。选文翻译中只会发送你点选试听的原文或译文。</p>
        </>
      ) : (
        <p>系统音色随云库保存。设备缺少所选音色时会暂用系统默认音色，不改变云库选择。</p>
      )}
      <div>
        {online ? '在线音色' : '系统音色'}
        <SpeechVoicePicker
          key={draft.engine}
          engine={draft.engine}
          value={online ? draft.voice : systemVoice}
          onChange={(voice) => (online ? patch({ voice }) : setSystemVoice(voice))}
        />
        {online && draft.engine !== 'custom' && (
          <p className="mt-1 text-xs opacity-75">可选内置示例或手填音色 ID，实际支持以服务为准。</p>
        )}
      </div>
      {same &&
      !hasSecret &&
      !draft.clearApiKey &&
      draft.model === initial.model &&
      draft.instructions === initial.instructions ? (
        <SpeechPreview
          key={JSON.stringify([draft.engine, draft.baseUrl, draft.model, draft.instructions])}
          config={{ ...initial, voice: draft.voice, speed }}
          settingsVoice={online ? draft.voice : systemVoice}
        />
      ) : (
        <p>请先保存朗读服务，再试听。</p>
      )}
      {!same && initial.hasApiKey && <p>更换服务或地址后，原密钥将被清除。</p>}
    </form>
  );
}
