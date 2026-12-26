import React, { useEffect, useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  Check,
  Cloud,
  DatabaseBackup,
  KeyRound,
  Languages,
  Laptop,
  LogOut,
  Monitor,
  Palette,
  Plus,
  RefreshCw,
  Replace,
  Search,
  ShieldOff,
  Smartphone,
  Sparkles,
  Trash2,
  Type,
  Upload,
  Volume2,
} from 'lucide-react';
import { api } from '../api/client';
import type { AiProviderConfig, TranslateServiceConfig, TtsServiceConfig } from '../api/types';
import { READER_PALETTES, type PaletteId, type ThemeModePref } from '../theme/readerPalette';
import { useAnxTheme } from '../theme/ThemeContext';

interface SettingsPageProps {
  onLoggedOut: () => void;
}

interface ReplacementRule {
  pattern: string;
  replacement: string;
  isRegex: boolean;
  enabled: boolean;
}

export function SettingsPage({ onLoggedOut }: SettingsPageProps) {
  const { prefs, updatePrefs, syncFromCloud } = useAnxTheme();
  const queryClient = useQueryClient();
  const fontInputRef = useRef<HTMLInputElement>(null);
  const [backupNotice, setBackupNotice] = useState<string | null>(null);
  const [serviceNotice, setServiceNotice] = useState<string | null>(null);
  const [syncNotice, setSyncNotice] = useState<string | null>(null);

  // Local editable drafts for M4 Cloud Services (API keys are masked on load and write-only!)
  const [providers, setProviders] = useState<AiProviderConfig[]>([]);
  const [activeProviderId, setActiveProviderId] = useState('');
  const [translateDraft, setTranslateDraft] = useState<TranslateServiceConfig | null>(null);
  const [ttsDraft, setTtsDraft] = useState<TtsServiceConfig | null>(null);
  const [newRulePattern, setNewRulePattern] = useState('');
  const [newRuleReplacement, setNewRuleReplacement] = useState('');
  const [newRuleRegex, setNewRuleRegex] = useState(false);

  const devicesQuery = useQuery({
    queryKey: ['devices'],
    queryFn: () => api.listDevices(),
  });
  const fontsQuery = useQuery({
    queryKey: ['assets', 'font'],
    queryFn: () => api.listAssets('font'),
  });
  const servicesQuery = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const searchStatusQuery = useQuery({
    queryKey: ['searchStatus'],
    queryFn: () => api.getSearchStatus(),
  });
  const replacementsQuery = useQuery({
    queryKey: ['readingData', 'replacements'],
    queryFn: () => api.listReadingData<ReplacementRule>('replacements'),
  });
  const prefsQuery = useQuery({
    queryKey: ['cloudPreferences'],
    queryFn: () => api.getAllPreferences(),
  });

  useEffect(() => {
    if (!servicesQuery.data) return;
    setProviders(servicesQuery.data.ai.providers.map((p) => ({ ...p, apiKey: '' })));
    setActiveProviderId(servicesQuery.data.ai.activeProviderId);
    setTranslateDraft({ ...servicesQuery.data.translate, apiKey: '' });
    setTtsDraft({ ...servicesQuery.data.tts, apiKey: '' });
  }, [servicesQuery.data]);

  const revokeMut = useMutation({
    mutationFn: (id: string) => api.revokeDevice(id),
    onSuccess: () => void queryClient.invalidateQueries({ queryKey: ['devices'] }),
  });

  const backupMut = useMutation({
    mutationFn: () => api.createBackup(),
    onSuccess: (res) => {
      setBackupNotice(
        `热备份已完成：${res.fileName}（${Math.round(res.sizeBytes / 1024)} KB，seq=${res.latestSeq}）`,
      );
    },
  });

  const saveServicesMut = useMutation({
    mutationFn: (payload: Parameters<typeof api.updateServicesConfig>[0]) =>
      api.updateServicesConfig(payload),
    onSuccess: () => {
      setServiceNotice('服务配置已加密托管至云端服务端（密钥不会返回前端）。');
      void queryClient.invalidateQueries({ queryKey: ['servicesConfig'] });
    },
    onError: (e) => setServiceNotice(`保存失败：${String(e)}`),
  });

  const testAiMut = useMutation({
    mutationFn: (providerId?: string) => api.testAiProvider(providerId),
    onSuccess: (res) =>
      setServiceNotice(`AI 连通测试成功：${res.model}（${res.latencyMs} ms）· ${res.preview}`),
    onError: (e) => setServiceNotice(`AI 连通测试失败：${String((e as Error).message || e)}`),
  });

  const clearTranslateCacheMut = useMutation({
    mutationFn: () => api.clearTranslateCache(),
    onSuccess: () => setServiceNotice('云端译文 SQLite 缓存已清空。'),
  });

  const reindexMut = useMutation({
    mutationFn: () => api.reindexSearch(true),
    onSuccess: (res) => {
      setServiceNotice(
        `FTS5 全库索引已重建：已索引 ${res.indexedBooks}/${res.totalBooks} 本书，共 ${res.totalPassages} 个正文段落。`,
      );
      void queryClient.invalidateQueries({ queryKey: ['searchStatus'] });
    },
  });

  const saveRuleMut = useMutation({
    mutationFn: ({ id, data }: { id: string; data: ReplacementRule }) =>
      api.upsertReadingData('replacements', id, data),
    onSuccess: () => {
      setNewRulePattern('');
      setNewRuleReplacement('');
      setNewRuleRegex(false);
      void queryClient.invalidateQueries({ queryKey: ['readingData', 'replacements'] });
    },
  });

  const deleteRuleMut = useMutation({
    mutationFn: (id: string) => api.deleteReadingData('replacements', id),
    onSuccess: () => void queryClient.invalidateQueries({ queryKey: ['readingData', 'replacements'] }),
  });

  const deleteFontMut = useMutation({
    mutationFn: (name: string) => api.deleteAsset('font', name),
    onSuccess: () => void queryClient.invalidateQueries({ queryKey: ['assets', 'font'] }),
  });

  const handleUploadFont = async (file: File) => {
    await api.uploadAsset('font', file);
    void queryClient.invalidateQueries({ queryKey: ['assets', 'font'] });
  };

  const handleLogout = async () => {
    try {
      await api.logout();
    } finally {
      onLoggedOut();
    }
  };

  const handleAddProvider = () => {
    const id = `provider_${Date.now()}`;
    setProviders((prev) => [
      ...prev,
      {
        id,
        name: '自定义模型供应商',
        protocol: 'openai',
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
        temperature: 0.4,
        maxTokens: 2048,
        apiKey: '',
      },
    ]);
    setActiveProviderId(id);
  };

  const syncedGroupNames = Object.keys(prefsQuery.data?.preferences ?? {});

  return (
    <div className="flex h-full flex-col overflow-hidden">
      <header className="flex items-center justify-between px-5 pb-3 pt-4">
        <div>
          <h1 className="font-semibold text-[24px]">设置</h1>
          <div className="text-[12.5px] opacity-65">
            外观、AI / 翻译 / 朗读服务端托管代理、正文替换与全量跨端偏好同步
          </div>
        </div>
        <button
          type="button"
          onClick={() => void handleLogout()}
          className="flex items-center gap-1.5 rounded-full border px-4 py-2 text-[13.5px] font-medium"
          style={{
            borderColor: 'var(--anx-outline-variant)',
            backgroundColor: 'var(--anx-surface-container)',
          }}
        >
          <LogOut size={15} />
          退出登录
        </button>
      </header>

      <div className="flex-1 space-y-5 overflow-y-auto px-5 pb-10">
        {serviceNotice && (
          <div
            data-testid="settings-service-notice"
            className="rounded-2xl border px-4 py-2.5 text-[13px]"
            style={{
              backgroundColor: 'var(--anx-primary-container)',
              color: 'var(--anx-on-primary-container)',
              borderColor: 'var(--anx-primary)',
            }}
          >
            {serviceNotice}
          </div>
        )}

        {/* 1. Appearance (1:1 ReaderPalette + OLED + E-Ink + Reduce Motion + Cloud Sync) */}
        <section className="anx-panel p-5">
          <div className="mb-4 flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2 font-semibold text-[16px]">
              <Palette size={18} style={{ color: 'var(--anx-primary)' }} />
              外观与阅读配色（与设备端 1:1 同步规范）
            </div>
            <button
              type="button"
              data-testid="settings-sync-prefs-btn"
              onClick={async () => {
                const ok = await syncFromCloud();
                void queryClient.invalidateQueries({ queryKey: ['cloudPreferences'] });
                setSyncNotice(ok ? '已从云端拉取最新偏好设置。' : '当前云端暂无覆盖配置，已保持本机偏好。');
              }}
              className="flex items-center gap-1.5 rounded-full border px-3 py-1 text-[12.5px]"
              style={{ borderColor: 'var(--anx-outline-variant)' }}
            >
              <Cloud size={14} style={{ color: 'var(--anx-primary)' }} />
              从云端同步偏好
            </button>
          </div>

          {syncNotice && (
            <div className="mb-3 rounded-xl px-3 py-1.5 text-[12.5px] opacity-80" style={{ backgroundColor: 'var(--anx-surface)' }}>
              {syncNotice} · 云端已同步分组：{syncedGroupNames.length > 0 ? syncedGroupNames.join('、') : 'web_appearance'}
            </div>
          )}

          <div className="mb-4">
            <div className="mb-2 text-[13px] opacity-75">主题色板</div>
            <div className="grid grid-cols-3 gap-2.5 sm:grid-cols-6">
              {(Object.keys(READER_PALETTES) as PaletteId[]).map((id) => {
                const p = READER_PALETTES[id];
                const active = prefs.paletteId === id;
                return (
                  <button
                    key={id}
                    type="button"
                    onClick={() => updatePrefs({ paletteId: id })}
                    className="flex items-center gap-2 rounded-xl border px-3 py-2 text-[13px] font-medium"
                    style={{
                      backgroundColor: active
                        ? 'var(--anx-primary-container)'
                        : 'var(--anx-surface)',
                      borderColor: active
                        ? 'var(--anx-primary)'
                        : 'var(--anx-outline-variant)',
                    }}
                  >
                    <span
                      className="flex h-5 w-5 shrink-0 items-center justify-center rounded-full text-white"
                      style={{ backgroundColor: p.seed }}
                    >
                      {active && <Check size={12} />}
                    </span>
                    <span>{p.label}</span>
                  </button>
                );
              })}
            </div>
          </div>

          <div className="mb-4">
            <div className="mb-2 text-[13px] opacity-75">明暗模式</div>
            <div className="inline-flex rounded-full p-0.5 text-[13px]" style={{ backgroundColor: 'var(--anx-surface)' }}>
              {(
                [
                  ['system', '跟随系统'],
                  ['light', '浅色'],
                  ['dark', '深色'],
                ] as Array<[ThemeModePref, string]>
              ).map(([mode, label]) => (
                <button
                  key={mode}
                  type="button"
                  onClick={() => updatePrefs({ themeMode: mode })}
                  className="rounded-full px-4 py-1.5 font-medium"
                  style={{
                    backgroundColor:
                      prefs.themeMode === mode
                        ? 'var(--anx-primary-container)'
                        : 'transparent',
                    color:
                      prefs.themeMode === mode
                        ? 'var(--anx-on-primary-container)'
                        : 'var(--anx-on-surface-variant)',
                  }}
                >
                  {label}
                </button>
              ))}
            </div>
          </div>

          <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
            <ToggleRow
              label="纯黑 OLED 深色模式"
              desc="深色主题下背景使用纯黑 #000000"
              checked={prefs.trueDark}
              onChange={(v) => updatePrefs({ trueDark: v })}
            />
            <ToggleRow
              label="墨水屏 E-Ink 模式"
              desc="纯白底黑字、高对比边框、关闭全部过渡动画"
              checked={prefs.eInk}
              onChange={(v) => updatePrefs({ eInk: v })}
            />
            <ToggleRow
              label="减少动画"
              desc="关闭界面与翻页附加过渡"
              checked={prefs.reduceMotion}
              onChange={(v) => updatePrefs({ reduceMotion: v })}
            />
            <ToggleRow
              label="显示统计 / AI / 笔记导航栏"
              desc="与设备端导航栏定制一致"
              checked={prefs.showStatisticsTab && prefs.showNotesTab}
              onChange={(v) =>
                updatePrefs({
                  showStatisticsTab: v,
                  showAiTab: v,
                  showNotesTab: v,
                })
              }
            />
          </div>
        </section>

        {/* 2. M4 AI Providers (Server-side Secret Proxy) */}
        <section className="anx-panel p-5">
          <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2 font-semibold text-[16px]">
              <Sparkles size={18} style={{ color: 'var(--anx-primary)' }} />
              AI 供应商与模型代理（API Key 仅存于服务端）
            </div>
            <div className="flex items-center gap-2">
              <button
                type="button"
                onClick={handleAddProvider}
                className="flex items-center gap-1 rounded-full border px-3 py-1 text-[12.5px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                <Plus size={14} />
                新增供应商
              </button>
              <button
                type="button"
                data-testid="settings-test-ai-btn"
                disabled={testAiMut.isPending}
                onClick={() => testAiMut.mutate(activeProviderId)}
                className="rounded-full border px-3 py-1 text-[12.5px]"
                style={{ borderColor: 'var(--anx-outline-variant)' }}
              >
                {testAiMut.isPending ? '测试中…' : '测试连通性'}
              </button>
              <button
                type="button"
                data-testid="settings-save-ai-btn"
                disabled={saveServicesMut.isPending}
                onClick={() =>
                  saveServicesMut.mutate({
                    ai: { activeProviderId, providers },
                  })
                }
                className="rounded-full px-4 py-1 text-[12.5px] font-medium"
                style={{
                  backgroundColor: 'var(--anx-primary)',
                  color: 'var(--anx-on-primary)',
                }}
              >
                保存 AI 配置
              </button>
            </div>
          </div>

          <div className="space-y-3">
            {providers.map((prov, idx) => {
              const isActive = prov.id === activeProviderId;
              const patchProv = (patch: Partial<AiProviderConfig>) => {
                setProviders((prev) => prev.map((p, i) => (i === idx ? { ...p, ...patch } : p)));
              };
              return (
                <div
                  key={prov.id}
                  className="space-y-2.5 rounded-2xl border p-3.5 text-[13px]"
                  style={{
                    backgroundColor: 'var(--anx-surface)',
                    borderColor: isActive ? 'var(--anx-primary)' : 'var(--anx-outline-variant)',
                  }}
                >
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <label className="flex items-center gap-2 font-medium">
                      <input
                        type="radio"
                        name="activeAiProvider"
                        checked={isActive}
                        onChange={() => setActiveProviderId(prov.id)}
                        className="accent-[var(--anx-primary)]"
                      />
                      <input
                        value={prov.name}
                        onChange={(e) => patchProv({ name: e.target.value })}
                        className="rounded-lg border px-2 py-1 font-medium outline-none"
                        style={{
                          backgroundColor: 'var(--anx-surface-container)',
                          borderColor: 'var(--anx-outline-variant)',
                        }}
                      />
                    </label>
                    <div className="flex items-center gap-2">
                      {prov.hasApiKey && (
                        <span className="inline-flex items-center gap-1 rounded-full bg-emerald-500/15 px-2.5 py-0.5 text-[11px] text-emerald-700 dark:text-emerald-300">
                          <KeyRound size={11} />
                          已存密钥 {prov.apiKeyPreview}
                        </span>
                      )}
                      {providers.length > 1 && (
                        <button
                          type="button"
                          onClick={() =>
                            setProviders((prev) => prev.filter((_, i) => i !== idx))
                          }
                          className="text-red-500 hover:opacity-80"
                          title="删除供应商"
                        >
                          <Trash2 size={14} />
                        </button>
                      )}
                    </div>
                  </div>

                  <div className="grid grid-cols-1 gap-2 sm:grid-cols-4">
                    <select
                      value={prov.protocol}
                      onChange={(e) =>
                        patchProv({ protocol: e.target.value as AiProviderConfig['protocol'] })
                      }
                      className="h-9 rounded-xl border px-2.5 outline-none"
                      style={{
                        backgroundColor: 'var(--anx-surface-container)',
                        borderColor: 'var(--anx-outline-variant)',
                      }}
                    >
                      <option value="openai">OpenAI 兼容</option>
                      <option value="anthropic">Anthropic Claude</option>
                      <option value="gemini">Google Gemini</option>
                    </select>
                    <input
                      value={prov.baseUrl}
                      onChange={(e) => patchProv({ baseUrl: e.target.value })}
                      placeholder="Base URL（如 https://api.openai.com/v1）"
                      className="h-9 rounded-xl border px-2.5 outline-none sm:col-span-2"
                      style={{
                        backgroundColor: 'var(--anx-surface-container)',
                        borderColor: 'var(--anx-outline-variant)',
                      }}
                    />
                    <input
                      value={prov.model}
                      onChange={(e) => patchProv({ model: e.target.value })}
                      placeholder="模型名（如 gpt-4o-mini）"
                      className="h-9 rounded-xl border px-2.5 outline-none"
                      style={{
                        backgroundColor: 'var(--anx-surface-container)',
                        borderColor: 'var(--anx-outline-variant)',
                      }}
                    />
                  </div>

                  <div className="grid grid-cols-1 gap-2 sm:grid-cols-3">
                    <input
                      type="password"
                      value={prov.apiKey ?? ''}
                      onChange={(e) => patchProv({ apiKey: e.target.value, clearApiKey: false })}
                      placeholder={
                        prov.hasApiKey
                          ? `留空保持现有密钥 (${prov.apiKeyPreview})`
                          : '输入 API Key（仅提交到服务端）'
                      }
                      className="h-9 rounded-xl border px-2.5 outline-none sm:col-span-2"
                      style={{
                        backgroundColor: 'var(--anx-surface-container)',
                        borderColor: 'var(--anx-outline-variant)',
                      }}
                    />
                    <div className="flex items-center gap-2 text-[12px]">
                      <span className="opacity-70">温度</span>
                      <input
                        type="number"
                        step={0.1}
                        min={0}
                        max={2}
                        value={prov.temperature ?? 0.4}
                        onChange={(e) => patchProv({ temperature: Number(e.target.value) })}
                        className="h-9 w-20 rounded-xl border px-2 outline-none"
                        style={{
                          backgroundColor: 'var(--anx-surface-container)',
                          borderColor: 'var(--anx-outline-variant)',
                        }}
                      />
                    </div>
                  </div>
                </div>
              );
            })}
          </div>
        </section>

        {/* 3. M4 Translation & Online TTS Proxy Settings */}
        <div className="grid grid-cols-1 gap-5 lg:grid-cols-2">
          {/* Translation */}
          {translateDraft && (
            <section className="anx-panel space-y-3 p-5">
              <div className="flex items-center justify-between">
                <div className="flex items-center gap-2 font-semibold text-[16px]">
                  <Languages size={18} style={{ color: 'var(--anx-primary)' }} />
                  翻译与平行双语
                </div>
                <div className="flex items-center gap-1.5">
                  <button
                    type="button"
                    onClick={() => clearTranslateCacheMut.mutate()}
                    className="rounded-full border px-2.5 py-1 text-[12px]"
                    style={{ borderColor: 'var(--anx-outline-variant)' }}
                  >
                    清缓存
                  </button>
                  <button
                    type="button"
                    data-testid="settings-save-translate-btn"
                    onClick={() => saveServicesMut.mutate({ translate: translateDraft })}
                    className="rounded-full px-3.5 py-1 text-[12.5px] font-medium"
                    style={{
                      backgroundColor: 'var(--anx-primary)',
                      color: 'var(--anx-on-primary)',
                    }}
                  >
                    保存
                  </button>
                </div>
              </div>

              <div className="grid grid-cols-2 gap-2.5 text-[13px]">
                <label className="space-y-1">
                  <span className="text-[12px] opacity-70">翻译引擎</span>
                  <select
                    value={translateDraft.provider}
                    onChange={(e) =>
                      setTranslateDraft({
                        ...translateDraft,
                        provider: e.target.value as TranslateServiceConfig['provider'],
                      })
                    }
                    className="h-9 w-full rounded-xl border px-2.5 outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  >
                    <option value="ai">复用当前 AI 模型（支持译名表）</option>
                    <option value="deepl">DeepL API</option>
                    <option value="google">Google Translate</option>
                    <option value="microsoft">Microsoft Translator</option>
                    <option value="custom">自定义 HTTP 接口</option>
                  </select>
                </label>

                <label className="space-y-1">
                  <span className="text-[12px] opacity-70">目标语言</span>
                  <select
                    value={translateDraft.targetLang}
                    onChange={(e) =>
                      setTranslateDraft({ ...translateDraft, targetLang: e.target.value })
                    }
                    className="h-9 w-full rounded-xl border px-2.5 outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  >
                    <option value="zh-CN">简体中文 (zh-CN)</option>
                    <option value="zh-TW">繁體中文 (zh-TW)</option>
                    <option value="en-US">English (en-US)</option>
                    <option value="ja">日本語 (ja)</option>
                  </select>
                </label>
              </div>

              {translateDraft.provider !== 'ai' && (
                <div className="space-y-2 text-[13px]">
                  <input
                    value={translateDraft.baseUrl}
                    onChange={(e) =>
                      setTranslateDraft({ ...translateDraft, baseUrl: e.target.value })
                    }
                    placeholder="接口地址（留空使用官方默认地址）"
                    className="h-9 w-full rounded-xl border px-3 outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  />
                  <input
                    type="password"
                    value={translateDraft.apiKey ?? ''}
                    onChange={(e) =>
                      setTranslateDraft({
                        ...translateDraft,
                        apiKey: e.target.value,
                        clearApiKey: false,
                      })
                    }
                    placeholder={
                      translateDraft.hasApiKey
                        ? `已保存密钥 (${translateDraft.apiKeyPreview})，留空不变`
                        : '翻译服务 API Key'
                    }
                    className="h-9 w-full rounded-xl border px-3 outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  />
                </div>
              )}
            </section>
          )}

          {/* TTS */}
          {ttsDraft && (
            <section className="anx-panel space-y-3 p-5">
              <div className="flex items-center justify-between">
                <div className="flex items-center gap-2 font-semibold text-[16px]">
                  <Volume2 size={18} style={{ color: 'var(--anx-primary)' }} />
                  TTS 语音朗读引擎
                </div>
                <button
                  type="button"
                  data-testid="settings-save-tts-btn"
                  onClick={() => saveServicesMut.mutate({ tts: ttsDraft })}
                  className="rounded-full px-3.5 py-1 text-[12.5px] font-medium"
                  style={{
                    backgroundColor: 'var(--anx-primary)',
                    color: 'var(--anx-on-primary)',
                  }}
                >
                  保存
                </button>
              </div>

              <div className="grid grid-cols-2 gap-2.5 text-[13px]">
                <label className="space-y-1">
                  <span className="text-[12px] opacity-70">朗读模式</span>
                  <select
                    value={ttsDraft.engine}
                    onChange={(e) =>
                      setTtsDraft({
                        ...ttsDraft,
                        engine: e.target.value as TtsServiceConfig['engine'],
                      })
                    }
                    className="h-9 w-full rounded-xl border px-2.5 outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  >
                    <option value="browser">浏览器系统语音（零配置）</option>
                    <option value="openai">在线 TTS（OpenAI 兼容）</option>
                    <option value="custom">自定义在线 TTS 接口</option>
                  </select>
                </label>

                <label className="space-y-1">
                  <span className="text-[12px] opacity-70">音色 Voice</span>
                  <input
                    value={ttsDraft.voice}
                    onChange={(e) => setTtsDraft({ ...ttsDraft, voice: e.target.value })}
                    placeholder="alloy / nova / shimmer"
                    className="h-9 w-full rounded-xl border px-2.5 outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  />
                </label>
              </div>

              {ttsDraft.engine !== 'browser' && (
                <div className="space-y-2 text-[13px]">
                  <input
                    value={ttsDraft.baseUrl}
                    onChange={(e) => setTtsDraft({ ...ttsDraft, baseUrl: e.target.value })}
                    placeholder="TTS Base URL（如 https://api.openai.com/v1）"
                    className="h-9 w-full rounded-xl border px-3 outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  />
                  <input
                    type="password"
                    value={ttsDraft.apiKey ?? ''}
                    onChange={(e) =>
                      setTtsDraft({ ...ttsDraft, apiKey: e.target.value, clearApiKey: false })
                    }
                    placeholder={
                      ttsDraft.hasApiKey
                        ? `已保存密钥 (${ttsDraft.apiKeyPreview})，留空不变`
                        : '在线 TTS API Key'
                    }
                    className="h-9 w-full rounded-xl border px-3 outline-none"
                    style={{
                      backgroundColor: 'var(--anx-surface)',
                      borderColor: 'var(--anx-outline-variant)',
                    }}
                  />
                </div>
              )}
            </section>
          )}
        </div>

        {/* 4. M4 Text Replacement Rules & FTS5 Search Index Maintenance */}
        <div className="grid grid-cols-1 gap-5 lg:grid-cols-2">
          <section className="anx-panel space-y-3 p-5">
            <div className="flex items-center gap-2 font-semibold text-[16px]">
              <Replace size={18} style={{ color: 'var(--anx-primary)' }} />
              正文替换规则（跨端 CRDT 同步）
            </div>
            <form
              onSubmit={(e) => {
                e.preventDefault();
                if (!newRulePattern.trim()) return;
                saveRuleMut.mutate({
                  id: `rep_${Date.now()}`,
                  data: {
                    pattern: newRulePattern,
                    replacement: newRuleReplacement,
                    isRegex: newRuleRegex,
                    enabled: true,
                  },
                });
              }}
              className="flex flex-wrap items-center gap-2 text-[13px]"
            >
              <input
                value={newRulePattern}
                onChange={(e) => setNewRulePattern(e.target.value)}
                placeholder="查找原文 / 正则"
                className="h-9 min-w-[120px] flex-1 rounded-xl border px-2.5 outline-none"
                style={{
                  backgroundColor: 'var(--anx-surface)',
                  borderColor: 'var(--anx-outline-variant)',
                }}
              />
              <input
                value={newRuleReplacement}
                onChange={(e) => setNewRuleReplacement(e.target.value)}
                placeholder="替换为"
                className="h-9 min-w-[120px] flex-1 rounded-xl border px-2.5 outline-none"
                style={{
                  backgroundColor: 'var(--anx-surface)',
                  borderColor: 'var(--anx-outline-variant)',
                }}
              />
              <label className="flex items-center gap-1 text-[12px]">
                <input
                  type="checkbox"
                  checked={newRuleRegex}
                  onChange={(e) => setNewRuleRegex(e.target.checked)}
                />
                正则
              </label>
              <button
                type="submit"
                disabled={!newRulePattern.trim()}
                className="rounded-xl px-3 py-1.5 text-[12.5px] font-medium disabled:opacity-45"
                style={{
                  backgroundColor: 'var(--anx-primary)',
                  color: 'var(--anx-on-primary)',
                }}
              >
                添加
              </button>
            </form>
            <div className="space-y-1.5 text-[12.5px]">
              {(replacementsQuery.data?.items ?? []).length === 0 ? (
                <div className="opacity-60">暂无正文替换规则。</div>
              ) : (
                (replacementsQuery.data?.items ?? []).map((item) => (
                  <div
                    key={item.id}
                    className="flex items-center justify-between rounded-xl px-3 py-2"
                    style={{ backgroundColor: 'var(--anx-surface)' }}
                  >
                    <span>
                      <code>{item.data.pattern}</code> → <code>{item.data.replacement || '(删除)'}</code>
                      {item.data.isRegex && (
                        <span className="ml-1.5 rounded bg-black/10 px-1 text-[10px]">RegExp</span>
                      )}
                    </span>
                    <button
                      type="button"
                      onClick={() => deleteRuleMut.mutate(item.id)}
                      className="text-red-500 hover:opacity-80"
                    >
                      <Trash2 size={14} />
                    </button>
                  </div>
                ))
              )}
            </div>
          </section>

          <section className="anx-panel space-y-3 p-5">
            <div className="flex items-center justify-between">
              <div className="flex items-center gap-2 font-semibold text-[16px]">
                <Search size={18} style={{ color: 'var(--anx-primary)' }} />
                SQLite FTS5 全库全文索引
              </div>
              <button
                type="button"
                data-testid="settings-reindex-btn"
                disabled={reindexMut.isPending}
                onClick={() => reindexMut.mutate()}
                className="flex items-center gap-1.5 rounded-full border px-3.5 py-1.5 text-[12.5px] font-medium"
                style={{
                  borderColor: 'var(--anx-outline-variant)',
                  backgroundColor: 'var(--anx-surface)',
                }}
              >
                <RefreshCw size={13} className={reindexMut.isPending ? 'animate-spin' : ''} />
                {reindexMut.isPending ? '正在建索引…' : '重建全库索引'}
              </button>
            </div>
            <div className="rounded-xl p-3.5 text-[13px]" style={{ backgroundColor: 'var(--anx-surface)' }}>
              <div>
                已索引书籍：<strong>{searchStatusQuery.data?.indexedBooks ?? 0}</strong> /{' '}
                {searchStatusQuery.data?.totalBooks ?? 0} 本
              </div>
              <div className="mt-1">
                全文检索段落总数：<strong>{searchStatusQuery.data?.totalPassages ?? 0}</strong> 段
              </div>
              <div className="mt-1.5 text-[12px] opacity-65">
                按 <kbd className="rounded border px-1">Ctrl+K</kbd> 随时唤起全库检索，同时支持 AI 伴读防剧透 RAG 召回。
              </div>
            </div>
          </section>
        </div>

        {/* 5. Custom Cloud Fonts */}
        <section className="anx-panel p-5">
          <div className="mb-3 flex items-center justify-between">
            <div className="flex items-center gap-2 font-semibold text-[16px]">
              <Type size={18} style={{ color: 'var(--anx-primary)' }} />
              云端自定义阅读字体
            </div>
            <button
              type="button"
              onClick={() => fontInputRef.current?.click()}
              className="flex items-center gap-1.5 rounded-full px-3.5 py-1.5 text-[13px] font-medium"
              style={{
                backgroundColor: 'var(--anx-primary)',
                color: 'var(--anx-on-primary)',
              }}
            >
              <Upload size={14} />
              上传字体
            </button>
            <input
              ref={fontInputRef}
              type="file"
              accept=".ttf,.otf,.woff2"
              className="hidden"
              onChange={(e) => {
                const f = e.target.files?.[0];
                if (f) void handleUploadFont(f);
                e.target.value = '';
              }}
            />
          </div>
          {(fontsQuery.data?.items ?? []).length === 0 ? (
            <div className="text-[13px] opacity-65">
              暂无自定义字体。上传 .ttf / .otf / .woff2 后即可在阅读器排版面板中选用。
            </div>
          ) : (
            <div className="space-y-2">
              {(fontsQuery.data?.items ?? []).map((f) => (
                <div
                  key={f.name}
                  className="flex items-center justify-between rounded-xl px-3.5 py-2.5 text-[13.5px]"
                  style={{ backgroundColor: 'var(--anx-surface)' }}
                >
                  <span>
                    {f.name} · {Math.round(f.sizeBytes / 1024)} KB
                  </span>
                  <button
                    type="button"
                    onClick={() => deleteFontMut.mutate(f.name)}
                    className="p-1 text-red-500 hover:opacity-80"
                    title="移除字体"
                  >
                    <Trash2 size={15} />
                  </button>
                </div>
              ))}
            </div>
          )}
        </section>

        {/* 6. Connected Cloud Devices & Token Revocation + Hot Backup */}
        <section className="anx-panel p-5">
          <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
            <div className="flex items-center gap-2 font-semibold text-[16px]">
              <Monitor size={18} style={{ color: 'var(--anx-primary)' }} />
              已连接设备与云端维护
            </div>
            <button
              type="button"
              onClick={() => backupMut.mutate()}
              disabled={backupMut.isPending}
              className="flex items-center gap-1.5 rounded-full border px-3.5 py-1.5 text-[13px] font-medium"
              style={{
                borderColor: 'var(--anx-outline-variant)',
                backgroundColor: 'var(--anx-surface)',
              }}
            >
              <DatabaseBackup size={15} style={{ color: 'var(--anx-primary)' }} />
              {backupMut.isPending ? '正在热备份…' : '立即 SQLite 热备份'}
            </button>
          </div>

          {backupNotice && (
            <div
              className="mb-3 rounded-xl px-3.5 py-2 text-[13px]"
              style={{
                backgroundColor: 'var(--anx-primary-container)',
                color: 'var(--anx-on-primary-container)',
              }}
            >
              {backupNotice}
            </div>
          )}

          <div className="space-y-2">
            {(devicesQuery.data?.devices ?? []).map((dev) => {
              const isCurrent = dev.deviceId === devicesQuery.data?.currentDeviceId;
              const DevIcon =
                dev.platform === 'android' || dev.platform === 'ios'
                  ? Smartphone
                  : dev.platform === 'windows' || dev.platform === 'macos'
                    ? Laptop
                    : Monitor;
              return (
                <div
                  key={dev.deviceId}
                  className="flex items-center justify-between rounded-xl px-3.5 py-2.5 text-[13.5px]"
                  style={{ backgroundColor: 'var(--anx-surface)' }}
                >
                  <div className="flex items-center gap-3">
                    <DevIcon size={18} style={{ color: 'var(--anx-primary)' }} />
                    <div>
                      <div className="font-medium">
                        {dev.deviceName}{' '}
                        {isCurrent && (
                          <span
                            className="ml-1 rounded-full px-2 py-0.5 text-[11px]"
                            style={{
                              backgroundColor: 'var(--anx-primary-container)',
                              color: 'var(--anx-on-primary-container)',
                            }}
                          >
                            当前设备
                          </span>
                        )}
                        {dev.revoked && (
                          <span className="ml-1 rounded-full bg-red-500/15 px-2 py-0.5 text-[11px] text-red-500">
                            已吊销
                          </span>
                        )}
                      </div>
                      <div
                        className="text-[12px]"
                        style={{ color: 'var(--anx-on-surface-variant)' }}
                      >
                        {dev.platform} · 最近活跃 {new Date(dev.lastSeenMs).toLocaleString()}
                      </div>
                    </div>
                  </div>
                  {!dev.revoked && !isCurrent && (
                    <button
                      type="button"
                      onClick={() => revokeMut.mutate(dev.deviceId)}
                      className="flex items-center gap-1 rounded-lg px-2.5 py-1 text-[12.5px] text-red-500 hover:bg-red-500/10"
                    >
                      <ShieldOff size={14} />
                      吊销凭据
                    </button>
                  )}
                </div>
              );
            })}
          </div>
        </section>
      </div>
    </div>
  );
}

function ToggleRow({
  label,
  desc,
  checked,
  onChange,
}: {
  label: string;
  desc: string;
  checked: boolean;
  onChange: (v: boolean) => void;
}) {
  return (
    <label
      className="flex cursor-pointer items-center justify-between rounded-xl border px-3.5 py-3"
      style={{
        borderColor: 'var(--anx-outline-variant)',
        backgroundColor: 'var(--anx-surface)',
      }}
    >
      <div>
        <div className="font-medium text-[14px]">{label}</div>
        <div className="text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
          {desc}
        </div>
      </div>
      <input
        type="checkbox"
        checked={checked}
        onChange={(e) => onChange(e.target.checked)}
        className="h-5 w-5 accent-[var(--anx-primary)]"
      />
    </label>
  );
}
