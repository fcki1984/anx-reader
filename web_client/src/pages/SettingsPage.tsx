import { BrowserFileCache } from '../components/BrowserFileCache';
import { notify } from '../components/Notifications';
import {
  SettingsDirectory,
  AiDirectory,
  useSettingsRoute,
  taskForItem,
  type AiItem,
} from '../components/SettingsDirectory';
import { BookScriptSetting } from '../reader/BookScriptSetting';
import { ScanImportPanel } from '../components/ScanImportPanel';
import { ToolDefaults } from '../components/ToolPermissions';
import { CompanionCatalog } from '../components/CompanionCatalog';
import { ChatSessionSettings } from '../components/ChatSessionList';
import { ChatDisplaySettings } from '../components/ChatDisplay';
import { ArrowLeft } from 'lucide-react';
import { SemanticIndex } from '../components/SemanticIndex';
import { CustomPalette } from '../components/CustomPalette';
import { ReaderHelp } from '../components/ReaderHelp';
import { CloudStoragePanel } from '../components/CloudStoragePanel';
import { SharedTranslationSettings } from '../components/SharedTranslationSettings';
import { ProviderDetails, clearKeys, testDraft } from '../components/ProviderDetails';
import { aiTabChoice } from '../api/sessionChoice';
import { PersonalMemory, AutomaticMemory } from '../components/PersonalMemory';
import { ShelfAppearance } from '../components/ShelfAppearance';
import { MessageInputSetting } from '../components/MessageInput';
import { TranslationServiceEditor } from '../components/TranslationServiceEditor';
import { useSharedPreferences } from '../theme/sharedPreferences';
import { memorySettings } from '../api/personalMemory';
import { compressionOptions } from '../api/compaction';
import { assistanceOptions } from '../components/TurnAssistance';
import {
  ModelRoutes,
  dependentUses,
  modelList,
  remainingModels,
  type Routes,
  type Efforts,
} from '../components/ModelRoutes';
import { MineruSettings } from '../reader/MineruSettings';
import { OcrSettings } from '../reader/OcrSettings';
import { SpeechSettings } from '../components/SpeechSettings';
import { CompanionSettings } from '../components/CompanionSettings';
import { ScenePermissions } from '../components/ScenePermissions';
import { CompressionSettings } from '../components/CompressionSettings';
import { ReadingRulesPanel } from '../reader/ReadingRulesPanel';
import { EpubStylePanel } from '../reader/EpubStylePanel';
import { ComicDefaults } from '../reader/ComicSettings';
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
  Search,
  ShieldOff,
  Smartphone,
  Sparkles,
  Trash2,
  Type,
  Upload,
} from 'lucide-react';
import { api, ApiError, requestJson } from '../api/client';
import { triggerDownload } from '../reader/locators';
import type {
  AiProviderConfig,
  CloudServicesConfig,
  OptionalModels,
  TranslateServiceConfig,
} from '../api/types';
import { READER_PALETTES, type PaletteId, type ThemeModePref } from '../theme/readerPalette';
import { fontFormats, useFontAssets } from '../theme/fonts';
import { useAnxTheme } from '../theme/ThemeContext';

function validGeneration(p: AiProviderConfig) {
  const temperature = p.temperature ?? 0.4;
  return (
    Number.isFinite(temperature) &&
    temperature >= 0 &&
    temperature <= 2 &&
    (p.maxTokens == null || (Number.isInteger(p.maxTokens) && p.maxTokens >= 1 && p.maxTokens <= 2500000))
  );
}

interface SettingsPageProps {
  onLoggedOut: () => void;
}

export function SettingsPage({ onLoggedOut }: SettingsPageProps) {
  const { prefs, interfaceFont, updatePrefs: applyPrefs, syncFromCloud, saving, failed } = useAnxTheme();
  const queryClient = useQueryClient();
  const fontInputRef = useRef<HTMLInputElement>(null);
  const archiveSummary = useQuery({
    queryKey: ['legacyReading', 'summary'],
    queryFn: () => requestJson<{ hasItems: boolean }>('/api/legacy-reading?summary=1'),
  });
  const [serviceNotice, setServiceNotice] = useState<string | null>(null);
  const [syncNotice, setSyncNotice] = useState<string | null>(null);

  const updatePrefs = (patch: Parameters<typeof applyPrefs>[0]) => {
    setSyncNotice(null);
    applyPrefs(patch);
  };

  // Local editable drafts for M4 Cloud Services (API keys are masked on load and write-only!)
  const [providers, setProviders] = useState<AiProviderConfig[]>([]);
  const [rpm, setRpm] = useState(0);
  const [routes, setRoutes] = useState<Routes>({});
  const [efforts, setEfforts] = useState<Efforts>({});
  const [optional, setOptional] = useState<OptionalModels>({});
  const [activeProviderId, setActiveProviderId] = useState('');
  const translation = useSharedPreferences('translation');
  const [requirements, setRequirements] = useState<string>();
  const [translateDraft, setTranslateDraft] = useState<TranslateServiceConfig | null>(null);
  const [selectionDraft, setSelectionDraft] = useState<TranslateServiceConfig | null>(null);
  const [searchDraft, setSearchDraft] = useState({ baseUrl: '', apiKey: '', clearApiKey: false });
  const route = useSettingsRoute();
  const { section, item, scroller } = route;
  const task = item && taskForItem[item];
  const editingAi = item === 'providers' || item === 'models' || item === 'rpm' || !!task;
  const needsServices =
    (section === 'ai' && (editingAi || item === 'search' || item === 'titles')) ||
    section === 'translation' ||
    section === 'narration' ||
    section === 'ocr';
  useEffect(() => {
    setServiceNotice(null);
  }, [route.entry]);
  const archive = useQuery({
    queryKey: ['legacyReading'],
    queryFn: api.legacyReading,
    enabled: section === 'archive',
  });
  const devicesQuery = useQuery({
    queryKey: ['devices'],
    queryFn: () => api.listDevices(),
    enabled: section === 'sync',
    staleTime: 0,
    refetchInterval: 60_000,
  });
  const fontsQuery = useFontAssets(section === 'reading' || section === 'appearance');
  const interfaceOptions = fontsQuery.data?.options.filter((font) => font.id) ?? [];
  const servicesQuery = useQuery({
    queryKey: ['servicesConfig'],
    queryFn: () => api.getServicesConfig(),
  });
  const searchStatusQuery = useQuery({
    queryKey: ['searchStatus'],
    queryFn: () => api.getSearchStatus(),
    refetchInterval: (q) => (q.state.data?.indexing ? 1000 : false),
    enabled: section === 'index',
  });
  // Secret fields are write-only. Pin the version the reader was editing.
  // SSE/refocus must never replace a half-entered key or rebase it onto a
  // different destination. A save for one section leaves the others intact.
  type Section = 'ai' | 'translate' | 'search' | 'tts' | 'mineru' | 'rapidOcr';
  const [aiEditor, setAiEditor] = useState<AiItem>();
  const dirty = useRef(new Set<Section>());
  const [basis, setBasis] = useState<CloudServicesConfig>();
  const [reloadId, setReloadId] = useState(0);
  const mark = (key: Section) => {
    setServiceNotice(null);
    dirty.current.add(key);
    if (key === 'ai') setAiEditor(item);
  };
  const adopt = (data: CloudServicesConfig, reset = false) => {
    if (reset) {
      dirty.current.clear();
      setReloadId((n) => n + 1);
      setRequirements(undefined);
    }
    setBasis(data);
    if (!dirty.current.has('ai')) setAiEditor(undefined);
    if (!dirty.current.has('ai')) {
      setProviders(
        data.ai.providers.map((p) => ({
          ...p,
          apiKey: '',
          models: p.models?.filter((m) => m !== p.model),
        })),
      );
      setActiveProviderId(data.ai.activeProviderId);
      setRpm(data.ai.rpm ?? 0);
      setRoutes({});
      setEfforts({});
      setOptional(data.ai.taskDefaults ?? {});
    }
    if (!dirty.current.has('translate')) {
      setTranslateDraft({ ...data.translate, apiKey: '' });
      setSelectionDraft(data.selectionTranslate ? { ...data.selectionTranslate, apiKey: '' } : null);
    }
    if (!dirty.current.has('search')) {
      setSearchDraft({ baseUrl: data.search?.baseUrl ?? '', apiKey: '', clearApiKey: false });
    }
  };

  const revokeMut = useMutation({
    mutationFn: (id: string) => api.revokeDevice(id),
    onSuccess: (_, id) => {
      notify('已撤销设备访问权限。');
      queryClient.setQueryData<Awaited<ReturnType<typeof api.listDevices>>>(['devices'], (old) =>
        old ? { ...old, devices: old.devices.filter((d) => d.deviceId !== id) } : old,
      );
      void queryClient.invalidateQueries({ queryKey: ['devices'] });
    },
  });

  const rename = useMutation({
    mutationFn: ({ id, name }: { id: string; name: string }) => api.renameDevice(id, name),
    onSuccess: () => {
      notify('已重命名设备。');
      void queryClient.invalidateQueries({ queryKey: ['devices'] });
    },
  });
  const backupMut = useMutation({
    mutationFn: () => api.createBackup(),
    onSuccess: (res) => {
      notify(`热备份已完成：${res.fileName}（${Math.round(res.sizeBytes / 1024)} KB，seq=${res.latestSeq}）`);
    },
  });

  const resetLocked = useMutation({
    mutationFn: api.resetLockedServices,
    onSuccess: () => {
      void servicesQuery.refetch();
    },
  });
  const locked =
    servicesQuery.error instanceof ApiError && servicesQuery.error.code === 'service_key_unavailable';
  const saveServicesMut = useMutation({
    mutationFn: (payload: Partial<CloudServicesConfig>) => {
      if (!basis) throw new Error('请先读取服务设置。');
      return api.updateServicesConfig({ ...payload, revision: basis.revision });
    },
    onSuccess: ({ config }, patch) => {
      for (const key of dirty.current) {
        if (key in patch) dirty.current.delete(key);
      }
      adopt(config);
      queryClient.setQueryData<CloudServicesConfig>(['servicesConfig'], (current) =>
        (current?.revision ?? 0) > (config.revision ?? 0) ? current : { ...current, ...config },
      );
      setServiceNotice(null);
      notify(patch.rapidOcr
        ? `RapidOCR 已设为 ${patch.rapidOcr.threads} 线程，从下一页任务生效。`
        : '已保存。跟随此云库的手机和电脑下次同步后生效。');
    },
    onError: (e) => {
      if (e instanceof ApiError && e.code === 'services_changed') {
        void servicesQuery.refetch();
        setServiceNotice('另一端已更新服务设置。当前草稿已保留。');
      } else setServiceNotice('保存失败：' + String(e));
    },
  });
  const latest = servicesQuery.data;
  const newer = !!basis && !!latest && (latest.revision ?? 0) > (basis.revision ?? 0);
  useEffect(() => {
    if (latest && (!basis || (newer && !dirty.current.size && !saveServicesMut.isPending))) {
      adopt(latest);
    }
  }, [latest, basis, newer, saveServicesMut.isPending]);
  const conflict = newer && !saveServicesMut.isPending && !!dirty.current.size;
  const cannotSave = saveServicesMut.isPending || conflict || !basis || servicesQuery.isError;
  const editing = (key: Section) => ({
    onChangeCapture: () => {
      mark(key);
    },
    disabled: saveServicesMut.isPending || !basis,
  });

  const [testing, setTesting] = useState(false);
  const currentProvider = providers.find((p) => p.id === activeProviderId);
  const probe = (p?: AiProviderConfig, model = p?.model.trim()) => {
    if (testing || cannotSave || !p || !model || basis?.revision === undefined) return;
    return testDraft(
      p,
      basis.ai.providers.find((saved) => saved.id === p.id),
      model,
    );
  };
  const testProvider = async (p?: AiProviderConfig, model?: string) => {
    const draft = probe(p, model);
    if (
      !p ||
      !draft ||
      !window.confirm(
        [
          '发送一条测试消息，可能产生费用。本次不会保存草稿或修改默认模型。',
          p.name + ' · ' + draft.model + ' · ' + draft.modelProtocol,
          draft.baseUrl,
          draft.key ? '使用本次填写的密钥。' : '使用当前云库中与目标一致的配置。',
        ].join('\n'),
      )
    )
      return;
    setTesting(true);
    setServiceNotice(null);
    try {
      const res = await api.testAiProvider(p.id, basis?.revision, draft);
      setServiceNotice(`AI 连通测试成功：${res.model}（${res.latencyMs} ms）· ${res.preview}`);
    } catch (e) {
      setServiceNotice('AI 连通测试失败：' + (e instanceof ApiError ? e.message : '请检查网络或配置。'));
    } finally {
      setTesting(false);
    }
  };

  const clearTranslateCacheMut = useMutation({
    mutationFn: () => api.clearTranslateCache(),
    onSuccess: () => {
      notify('云库译文缓存已清空。');
      void queryClient.invalidateQueries({ queryKey: ['cloudStorage'] });
    },
    onError: () => setServiceNotice('暂时无法清除译文缓存，请重试。'),
  });

  const reindexMut = useMutation({
    mutationFn: () => api.reindexSearch(true),
    onMutate: () => {
      queryClient.setQueryData(['searchStatus'], { ...searchStatusQuery.data, indexing: true });
    },
    onSettled: () => {
      void queryClient.invalidateQueries({ queryKey: ['searchStatus'] });
      void queryClient.invalidateQueries({ queryKey: ['globalSearch'] });
    },
    onSuccess: (res) => {
      notify(`已索引 ${res.indexedBooks}/${res.totalBooks} 本书，共 ${res.totalPassages} 个正文段落。`);
    },
  });

  const deleteFontMut = useMutation({
    mutationFn: (name: string) => api.deleteAsset('font', name),
    onSuccess: () => void queryClient.invalidateQueries({ queryKey: ['assets', 'font'] }),
  });

  const handleUploadFont = async (file: File) => {
    try {
      await api.uploadAsset('font', file);
      notify('字体已上传。');
    } catch {
      setServiceNotice('字体上传失败，请检查文件类型和网络。');
      return;
    }
    void queryClient.invalidateQueries({ queryKey: ['assets', 'font'] });
  };

  const logout = useMutation({
    mutationFn: api.logout,
    networkMode: 'always',
    retry: false,
    onSuccess: onLoggedOut,
    onError: () => {
      // The server might already have revoked this device before the response
      // was interrupted. Only recheck the session, never replay the logout.
      void queryClient.invalidateQueries({ queryKey: ['auth', 'me'], exact: true });
    },
  });

  const providerImpact = (id: string) => {
    const memory = memorySettings();
    const uses = dependentUses(
      id,
      activeProviderId,
      { ...basis?.ai.routes, ...routes },
      {
        智能追问: assistanceOptions().followUp,
        自动记忆: memory.enabled ? memory.route : '',
        会话压缩: compressionOptions().route,
      },
      optional,
    );
    return uses.length
      ? '当前用于' + uses.join('、') + '。保存后这些用途需重新配置，也请检查单独指定过模型的会话。'
      : '';
  };
  const handleAddProvider = () => {
    mark('ai');
    const id = 'provider_' + crypto.randomUUID();
    setProviders((prev) => [
      ...prev,
      {
        id,
        name: '自定义模型供应商',
        protocol: 'openai',
        baseUrl: 'https://api.openai.com/v1',
        model: 'gpt-4o-mini',
        temperature: 0.4,
        apiKey: '',
      },
    ]);
    if (!activeProviderId) setActiveProviderId(id);
  };

  const otherAiDraft = aiEditor && aiEditor !== item && editingAi;
  const modelsReady = !!basis && !otherAiDraft && !locked;
  useEffect(() => {
    if (!route.scene || !modelsReady) return;
    const field = [
      ...(scroller.current?.querySelectorAll<HTMLSelectElement>('[data-model-scene]') ?? []),
    ].find((el) => el.dataset.modelScene === route.scene);
    field?.scrollIntoView({ block: 'center' });
    field?.focus({ preventScroll: true });
  }, [route.scene, route.entry, scroller, modelsReady]);
  const aiLink = (target: AiItem, label: string, scene?: 'translate' | 'title') => (
    <button
      className="text-sm font-medium text-[var(--anx-primary)] underline"
      type="button"
      onClick={() => route.open('ai', target, scene)}
    >
      {label}
    </button>
  );
  return (
    <div className="anx-settings mx-auto flex h-full w-full max-w-6xl flex-col overflow-hidden">
      <header className="flex items-center justify-between px-5 pb-3 pt-4">
        <div className="flex items-center">
          <h1 className="font-semibold text-[24px]">设置</h1>
          <ReaderHelp />
        </div>
        <button
          type="button"
          disabled={logout.isPending}
          onClick={() => logout.mutate()}
          className="flex shrink-0 items-center gap-1.5 whitespace-nowrap rounded-full border px-4 py-2 text-[13.5px] font-medium"
          style={{
            borderColor: 'var(--anx-outline-variant)',
            backgroundColor: 'var(--anx-surface-container)',
          }}
        >
          <LogOut size={15} />
          {logout.isPending ? '正在退出…' : '退出登录'}
        </button>
      </header>
      {logout.isError && (
        <div
          role="alert"
          className="mx-3 mb-2 flex shrink-0 items-center justify-between gap-2 rounded-2xl border px-4 text-sm sm:mx-5"
          style={{
            color: 'var(--anx-on-surface)',
            background: 'var(--anx-surface-container)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          <span>未能确认退出，请检查网络后重试。</span>
          <button type="button" className="shrink-0 py-3" onClick={() => logout.reset()}>关闭</button>
        </div>
      )}

      <div className="flex min-h-0 flex-1">
        <SettingsDirectory
          route={route}
          archive={!!archiveSummary.data?.hasItems || archiveSummary.isError || section === 'archive'}
        />
        <div className={(route.showContent ? 'flex ' : 'hidden md:flex ') + 'min-w-0 flex-1 flex-col'}>
          <div className="flex min-h-12 shrink-0 items-center gap-2 px-3 pb-2 sm:px-5">
            <button
              type="button"
              className={
                (route.child ? '' : 'md:hidden ') +
                'flex items-center justify-center rounded-full hover:bg-[var(--anx-surface-container)]'
              }
              aria-label={route.backLabel}
              onClick={route.back}
            >
              <ArrowLeft size={20} />
            </button>
            <h2 className="text-xl font-semibold">{route.heading}</h2>
          </div>
          {conflict && needsServices && (
            <div
              role="alert"
              className="mx-3 mb-2 flex flex-wrap items-center gap-2 rounded-xl border p-3 text-sm"
            >
              <span>另一端更新了服务设置。已保留当前输入，保存前请重新核对。</span>
              <button
                type="button"
                className="font-semibold underline"
                onClick={() => {
                  if (latest && window.confirm('重新读取会丢弃本页尚未保存的服务设置及密钥。继续吗？')) {
                    adopt(latest, true);
                    setServiceNotice(null);
                  }
                }}
              >
                重新读取服务设置
              </button>
            </div>
          )}
          {serviceNotice && !conflict && (
            <div
              role="status"
              data-testid="settings-service-notice"
              className="mx-3 mb-2 flex items-center justify-between gap-2 rounded-2xl border px-4 text-sm sm:mx-5"
              style={{
                backgroundColor: 'var(--anx-primary-container)',
                color: 'var(--anx-on-primary-container)',
                borderColor: 'var(--anx-primary)',
              }}
            >
              <span>{serviceNotice}</span>
              <button type="button" onClick={() => setServiceNotice(null)}>
                关闭
              </button>
            </div>
          )}

          <div
            data-settings-content
            ref={scroller}
            className="min-h-0 flex-1 space-y-4 overflow-y-auto px-3 pb-10 sm:px-5"
          >
            {needsServices && servicesQuery.isError && !locked && (
              <p role="alert">
                服务设置读取失败。<button onClick={() => void servicesQuery.refetch()}>重试</button>
              </p>
            )}
            {needsServices && locked && (
              <section role="alert" className="anx-panel space-y-3 p-4">
                <h2 className="text-base font-semibold">服务配置无法解锁</h2>
                <p className="text-sm leading-relaxed">
                  书籍和笔记仍可使用。请先在服务器恢复{' '}
                  <code className="inline-block">secrets/services.key</code>
                  ，再重新检查。
                </p>
                <div className="flex flex-wrap gap-2">
                  <button
                    type="button"
                    className="rounded-xl px-4 py-2.5 text-sm font-medium"
                    style={{ background: 'var(--anx-primary)', color: 'var(--anx-on-primary)' }}
                    disabled={servicesQuery.isFetching || resetLocked.isPending}
                    onClick={() => void servicesQuery.refetch()}
                  >
                    重新检查
                  </button>
                  <button
                    type="button"
                    className="px-2 py-2.5 text-sm underline"
                    disabled={servicesQuery.isFetching || resetLocked.isPending}
                    onClick={() => {
                      if (
                        window.confirm(
                          '重新配置将停用原有的 AI、翻译与朗读设置。旧密文仍保留在服务器上，确定继续？',
                        )
                      )
                        resetLocked.mutate();
                    }}
                  >
                    重新配置服务
                  </button>
                </div>
                {resetLocked.isError && <p>未重置，请检查服务器密钥文件或刷新页面。</p>}
              </section>
            )}
            {needsServices && servicesQuery.isPending && <p role="status">正在读取云库服务…</p>}
            {section === 'appearance' && (
              <section className="anx-panel p-5">
                <div className="mb-4 flex flex-wrap items-center justify-between gap-2">
                  <div className="flex items-center gap-2 font-semibold text-[16px]">
                    <Palette size={18} style={{ color: 'var(--anx-primary)' }} />
                    主题
                  </div>
                  <button
                    type="button"
                    data-testid="settings-sync-prefs-btn"
                    onClick={async () => {
                      const state = await syncFromCloud();
                      if (state !== 'failed') {
                        setSyncNotice(null);
                        notify(
                          state === 'applied'
                            ? '已应用当前书库的网页外观。'
                            : '此云库还没有网页外观设置，当前使用默认外观。',
                        );
                        return;
                      }
                      setSyncNotice('暂时无法读取云端设置，请稍后重试。');
                    }}
                    className="flex items-center gap-1.5 rounded-full border px-3 py-1 text-[12.5px]"
                    style={{ borderColor: 'var(--anx-outline-variant)' }}
                  >
                    <Cloud size={14} style={{ color: 'var(--anx-primary)' }} />
                    从云端读取
                  </button>
                </div>

                <p role="status" className="mb-3 text-sm">
                  {failed
                    ? '设置未能同步。请检查网络或核对冲突。'
                    : saving
                      ? '正在保存…'
                      : '外观与导航随云库同步。系统的减弱动效设置和墨水屏模式也会减少动画。'}
                </p>
                {syncNotice && (
                  <div
                    className="mb-3 rounded-xl px-3 py-1.5 text-[12.5px] opacity-80"
                    style={{ backgroundColor: 'var(--anx-surface)' }}
                  >
                    {syncNotice}
                  </div>
                )}

                <div className="mb-4">
                  <div className="mb-2 text-[13px] opacity-75">主题色板</div>
                  <div className="grid grid-cols-3 gap-2 lg:grid-cols-6">
                    {(Object.keys(READER_PALETTES) as PaletteId[]).map((id) => {
                      const p = READER_PALETTES[id];
                      const active = prefs.paletteId === id;
                      return (
                        <button
                          key={id}
                          aria-pressed={active}
                          type="button"
                          onClick={() => updatePrefs({ paletteId: id })}
                          className="flex items-center justify-center gap-1 rounded-xl border px-1 py-2 text-[13px] font-medium"
                          style={{
                            backgroundColor: active ? 'var(--anx-primary-container)' : 'var(--anx-surface)',
                            borderColor: active ? 'var(--anx-primary)' : 'var(--anx-outline-variant)',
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
                  <CustomPalette
                    key={prefs.paletteId}
                    id={prefs.paletteId}
                    disabled={prefs.eInk || saving}
                    apply={(paletteId) => updatePrefs({ paletteId })}
                  />
                </div>

                <div className="mb-4">
                  <div className="mb-2 text-[13px] opacity-75">明暗模式</div>
                  <div
                    className="inline-flex rounded-full p-0.5 text-[13px]"
                    style={{ backgroundColor: 'var(--anx-surface)' }}
                  >
                    {(
                      [
                        ['system', '跟随系统'],
                        ['light', '浅色'],
                        ['dark', '深色'],
                      ] as Array<[ThemeModePref, string]>
                    ).map(([mode, label]) => (
                      <button
                        key={mode}
                        aria-pressed={prefs.themeMode === mode}
                        type="button"
                        onClick={() => updatePrefs({ themeMode: mode })}
                        className="rounded-full px-3 py-1.5 font-medium"
                        style={{
                          backgroundColor:
                            prefs.themeMode === mode ? 'var(--anx-primary-container)' : 'transparent',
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

                <div className="mb-5 text-sm">
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <label htmlFor="interface-font" className="font-medium">
                      界面字体
                    </label>
                    <button
                      type="button"
                      className="flex items-center gap-1 py-1 text-[var(--anx-primary)]"
                      onClick={() => fontInputRef.current?.click()}
                    >
                      <Upload size={15} />
                      上传字体
                    </button>
                  </div>
                  <select
                    id="interface-font"
                    className="anx-field min-w-0 max-w-full truncate"
                    value={prefs.interfaceFont}
                    onChange={(e) => updatePrefs({ interfaceFont: e.target.value })}
                  >
                    <option value="system">系统字体</option>
                    {prefs.interfaceFont !== 'system' &&
                      !interfaceOptions.some((f) => f.id === prefs.interfaceFont) && (
                        <option value={prefs.interfaceFont} disabled>
                          {fontsQuery.isPending ? '正在读取字体…' : '所选字体不可用'}
                        </option>
                      )}
                    {interfaceOptions.map((font) => (
                      <option key={font.id} value={font.id}>
                        {font.label}
                      </option>
                    ))}
                  </select>
                  <div className="mt-2 text-[13px] text-[var(--anx-on-surface-variant)]" role="status">
                    {interfaceFont.status === 'failed' ? (
                      <>
                        {interfaceFont.usingPrevious ? '所选字体不可用，继续使用上次可用的字体。' : '所选字体不可用，已暂用系统字体。'}
                        <button className="underline" type="button" onClick={interfaceFont.retry}>
                          重试
                        </button>
                      </>
                    ) : interfaceFont.status === 'loading' ? (
                      '正在加载界面字体…'
                    ) : fontsQuery.isError ? (
                      <>
                        暂时无法刷新字体列表。
                        <button className="underline" type="button" onClick={() => void fontsQuery.refetch()}>
                          重试
                        </button>
                      </>
                    ) : !crypto.subtle ? (
                      '请使用 HTTPS 或本机地址选择自定义字体。'
                    ) : (
                      '与阅读器共用字体列表，切换界面字体不会改变书籍正文。'
                    )}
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
                    label="开书动画"
                    desc="从书架打开时显示。墨水屏或减少动画时暂停。"
                    checked={prefs.openBookAnimation}
                    onChange={(v) => updatePrefs({ openBookAnimation: v })}
                  />
                  <ToggleRow
                    label="减少动画"
                    desc="关闭界面与翻页附加过渡"
                    checked={prefs.reduceMotion}
                    onChange={(v) => updatePrefs({ reduceMotion: v })}
                  />
                  <ToggleRow
                    label="选文操作标签"
                    desc="在选文菜单的图标旁显示操作名称"
                    checked={prefs.showActionLabels}
                    onChange={(v) => updatePrefs({ showActionLabels: v })}
                  />
                  <ToggleRow
                    label="滚动时隐藏底栏"
                    desc="在窄屏上向上滚动即可恢复"
                    checked={prefs.autoHideBottomBar}
                    onChange={(v) => updatePrefs({ autoHideBottomBar: v })}
                  />
                </div>
                <div className="mt-4 grid grid-cols-1 gap-2 lg:grid-cols-3">
                  <ToggleRow
                    label="显示统计"
                    checked={prefs.showStatisticsTab}
                    onChange={(v) => updatePrefs({ showStatisticsTab: v })}
                  />
                  <ToggleRow
                    label="显示 AI 对话"
                    checked={prefs.showAiTab}
                    onChange={(v) => updatePrefs({ showAiTab: v })}
                  />
                  <ToggleRow
                    label="显示笔记"
                    checked={prefs.showNotesTab}
                    onChange={(v) => updatePrefs({ showNotesTab: v })}
                  />
                </div>
                <ShelfAppearance />
              </section>
            )}
            {section === 'reading' && (
              <>
                <section className="anx-panel p-4">
                  <h2 className="font-semibold">排版与主题</h2>
                  <EpubStylePanel />
                </section>
                <section className="anx-panel p-4 text-sm">
                  <BookScriptSetting />
                </section>
              </>
            )}
            {section === 'comic' && <ComicDefaults />}
            {section === 'advanced' && (
              <section className="anx-panel p-4">
                <ReadingRulesPanel start="chapters" />
              </section>
            )}
            {section === 'scan' && <ScanImportPanel />}
            {section === 'ocr' && !route.mineru && (
              <OcrSettings
                threads={basis?.rapidOcr?.threads ?? 1}
                savingThreads={saveServicesMut.isPending || cannotSave}
                saveThreads={async (threads) => {
                  mark('rapidOcr');
                  await saveServicesMut.mutateAsync({ rapidOcr: { threads } });
                }}
                configure={(service) =>
                  service === 'vision' ? route.open('ai', 'models', 'ocr') : route.open('ocr', 'mineru')
                }
              />
            )}
            {section === 'ai' && !item && <AiDirectory route={route} config={basis?.ai} />}
            {item === 'enter' && <MessageInputSetting />}
            {item === 'models' && <ScenePermissions />}
            {item === 'display' && <ChatDisplaySettings />}
            {(item === 'skills' || item === 'tools') && (
              <section className="anx-panel p-4">
                <ToolDefaults skills={item === 'skills'} />
              </section>
            )}
            {item === 'sessions' && <ChatSessionSettings />}
            {item === 'manageSkills' && <CompanionCatalog knowledgeTab="skills" />}
            {(item === 'titles' || item === 'followup' || item === 'roles' || item === 'instruction') && (
              <CompanionSettings key={item} item={item} />
            )}
            {item === 'titles' && aiLink('models', '按场景指定模型', 'title')}
            {item === 'roles' && <CompanionCatalog knowledgeTab="roles" />}
            {item === 'memory' && (
              <>
                <section className="anx-panel space-y-3 p-4 text-sm" aria-label="管理个人记忆">
                  <h3 className="font-semibold">管理个人记忆</h3>
                  <PersonalMemory sessionId={aiTabChoice().id} />
                </section>
                <AutomaticMemory expanded />
              </>
            )}
            {item === 'compression' && <CompressionSettings expanded />}
            {otherAiDraft && (
              <section className="anx-panel space-y-3 p-4 text-sm">
                <p>还有未保存的 AI 配置。请先返回保存，或放弃上次编辑。</p>
                <div className="flex flex-wrap gap-3">
                  {aiLink(aiEditor, '返回继续编辑')}
                  <button
                    type="button"
                    disabled={!basis || saveServicesMut.isPending}
                    onClick={() => {
                      if (!basis || !window.confirm('放弃上次编辑的 AI 配置和未保存的密钥？')) return;
                      dirty.current.delete('ai');
                      adopt(basis);
                    }}
                  >
                    放弃上次编辑
                  </button>
                </div>
              </section>
            )}
            <fieldset
              id="ocr-ai"
              {...editing('ai')}
              hidden={!editingAi || !!otherAiDraft || locked}
              className="anx-panel min-w-0 p-5"
            >
              <div className="sticky top-0 z-10 mb-3 flex flex-wrap items-center justify-between gap-2 bg-[var(--anx-surface-container)] py-1">
                <div className="flex items-center gap-2 font-semibold text-[16px]">
                  <Sparkles size={18} style={{ color: 'var(--anx-primary)' }} />
                  {item === 'providers' ? '供应商与模型' : item === 'rpm' ? '云库请求额度' : '云库模型'}
                </div>
                <div className="flex flex-wrap items-center gap-2">
                  <button
                    type="button"
                    hidden={item !== 'providers'}
                    onClick={handleAddProvider}
                    className="flex items-center gap-1 rounded-full border px-3 py-1 text-[12.5px]"
                    style={{ borderColor: 'var(--anx-outline-variant)' }}
                  >
                    <Plus size={14} />
                    新增供应商
                  </button>
                  <button
                    type="button"
                    hidden={item !== 'providers'}
                    data-testid="settings-test-ai-btn"
                    disabled={!probe(currentProvider)}
                    onClick={() => void testProvider(currentProvider)}
                    className="rounded-full border px-3 py-1 text-[12.5px]"
                    style={{ borderColor: 'var(--anx-outline-variant)' }}
                  >
                    {testing ? '测试中…' : '测试连通性'}
                  </button>
                  <button
                    type="button"
                    data-testid="settings-save-ai-btn"
                    disabled={
                      locked ||
                      cannotSave ||
                      !Number.isInteger(rpm) ||
                      rpm < 0 ||
                      rpm > 100000 ||
                      providers.some(
                        (p) => !p.model.trim() || !p.name.trim() || !p.baseUrl.trim() || !validGeneration(p),
                      )
                    }
                    onClick={() =>
                      saveServicesMut.mutate({
                        ai: {
                          activeProviderId,
                          rpm,
                          providers: providers.map((p) => ({
                            ...p,
                            models: modelList(p),
                            maxTokens: p.maxTokens ?? null,
                          })),
                          routes,
                          efforts,
                          taskDefaults: remainingModels(optional, providers),
                        },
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
                {item !== 'providers' && !providers.length && (
                  <p className="text-sm">请先在{aiLink('providers', '供应商配置中心')}添加模型。</p>
                )}
                <p hidden={item !== 'providers'} className="text-sm">
                  {providers.length
                    ? '可直接测试草稿，或展开「按模型调整协议与上下文」逐个测试。更改地址或协议后请重新填写密钥。测试不会保存设置。'
                    : '添加服务后即可按场景指定模型。'}
                </p>
                {item === 'rpm' && (
                  <label className="flex flex-wrap gap-2 items-center text-sm">
                    云端每分钟生成次数上限
                    <input
                      aria-label="云端每分钟生成次数上限"
                      className="w-24 rounded-xl border p-2"
                      type="number"
                      min={0}
                      max={100000}
                      value={rpm}
                      onChange={(e) => setRpm(Number(e.target.value))}
                    />
                    <span className="text-xs opacity-70">
                      0 表示不限。所有使用此云库服务的设备共享额度，超出时按顺序等待。
                    </span>
                  </label>
                )}
                {item === 'providers' &&
                  providers.map((prov, idx) => {
                    const isActive = prov.id === activeProviderId;
                    const impact = providerImpact(prov.id);
                    const patchProv = (patch: Partial<AiProviderConfig>) => {
                      mark('ai');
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
                              aria-label="设为默认供应商"
                              name="activeAiProvider"
                              checked={isActive}
                              disabled={prov.enabled === false}
                              onChange={() => setActiveProviderId(prov.id)}
                              className="accent-[var(--anx-primary)]"
                            />
                            <input
                              aria-label="供应商名称"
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
                            {
                              <button
                                type="button"
                                onClick={() => {
                                  if (
                                    !window.confirm(
                                      '移除“' + prov.name + '”？保存后该服务及其密钥会被移除。' + impact,
                                    )
                                  )
                                    return;
                                  mark('ai');
                                  if (isActive) setActiveProviderId('');
                                  setProviders((prev) => prev.filter((_, i) => i !== idx));
                                  // Drop unpublished selections only. Keep the saved
                                  // dependencies as unavailable until the user resets them.
                                  setRoutes((prev) =>
                                    Object.fromEntries(
                                      Object.entries(prev).filter(([, choice]) => choice?.id !== prov.id),
                                    ),
                                  );
                                }}
                                className="text-red-500 hover:opacity-80"
                                title="删除供应商"
                              >
                                <Trash2 size={14} />
                              </button>
                            }
                          </div>
                        </div>

                        {prov.enabled === false && impact && (
                          <p role="status" className="text-sm" style={{ color: 'var(--anx-primary)' }}>
                            {impact}
                          </p>
                        )}
                        <div className="grid grid-cols-1 gap-2 sm:grid-cols-4">
                          <select
                            value={prov.protocol}
                            onChange={(e) =>
                              patchProv({
                                protocol: e.target.value as AiProviderConfig['protocol'],
                                ...clearKeys(prov),
                              })
                            }
                            className="h-9 rounded-xl border px-2.5 outline-none"
                            style={{
                              backgroundColor: 'var(--anx-surface-container)',
                              borderColor: 'var(--anx-outline-variant)',
                            }}
                          >
                            <option value="openai">OpenAI Chat Completions</option>
                            <option value="responses">OpenAI Responses</option>
                            <option value="anthropic">Anthropic Claude</option>
                            <option value="gemini">Google Gemini</option>
                          </select>
                          <input
                            aria-label="模型接口地址"
                            value={prov.baseUrl}
                            onChange={(e) => patchProv({ baseUrl: e.target.value, ...clearKeys(prov) })}
                            placeholder="Base URL（如 https://api.openai.com/v1）"
                            className="h-9 rounded-xl border px-2.5 outline-none sm:col-span-2"
                            style={{
                              backgroundColor: 'var(--anx-surface-container)',
                              borderColor: 'var(--anx-outline-variant)',
                            }}
                          />
                          <label className="flex items-center gap-2 text-sm">
                            上下文上限
                            <input
                              type="number"
                              min={1024}
                              max={10000000}
                              className="w-28 rounded-xl border p-2"
                              value={prov.contextLimit ?? 256000}
                              onChange={(e) => patchProv({ contextLimit: Number(e.target.value) })}
                            />
                          </label>
                          <input
                            aria-label="默认模型"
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

                        <label className="block">
                          其他模型（每行一个）
                          <textarea
                            className="anx-field"
                            rows={2}
                            value={(prov.models ?? []).join('\n')}
                            onChange={(e) => patchProv({ models: e.target.value.split('\n') })}
                          />
                        </label>
                        <ProviderDetails
                          provider={prov}
                          onPatch={patchProv}
                          canTest={(model) => !!probe(prov, model)}
                          onTest={(model) => void testProvider(prov, model)}
                        />
                        {prov.hasApiKey && (
                          <label className="block">
                            <input
                              type="checkbox"
                              checked={!!prov.clearApiKey}
                              onChange={(e) => patchProv({ clearApiKey: e.target.checked, apiKey: '' })}
                            />{' '}
                            清除已保存的密钥
                          </label>
                        )}
                        <div className="grid grid-cols-1 gap-2 sm:grid-cols-3">
                          <input
                            type="password"
                            aria-label="模型密钥"
                            autoComplete="new-password"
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
                          <label className="flex items-center gap-2 text-[12px]">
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
                          </label>
                          <label className="flex items-center gap-2 text-[12px] sm:col-span-2">
                            输出上限（tokens）
                            <input
                              type="number"
                              min={1}
                              max={2500000}
                              step={1}
                              placeholder="自动"
                              value={prov.maxTokens ?? ''}
                              onChange={(e) =>
                                patchProv({
                                  maxTokens: e.target.value === '' ? null : Number(e.target.value),
                                })
                              }
                              className="h-9 w-28 rounded-xl border px-2 outline-none"
                            />
                          </label>
                        </div>
                        {!validGeneration(prov) && (
                          <p role="alert">温度应在 0 到 2 之间，输出上限请留空或填写 1 到 2500000 的整数。</p>
                        )}
                        <p className="text-xs opacity-80">
                          输出留空为自动，最多占模型上下文的四分之一。压缩、追问等任务保留各自的上限。
                          Anthropic 温度最高为 1，Responses 和推理模型不发送温度。
                        </p>
                      </div>
                    );
                  })}
              </div>
              {basis && (item === 'models' || task) && (
                <ModelRoutes
                  providers={providers}
                  active={activeProviderId}
                  initial={basis.ai}
                  onlyTask={task}
                  routes={routes}
                  efforts={efforts}
                  onRoutes={setRoutes}
                  onEfforts={setEfforts}
                  optional={optional}
                  onOptional={setOptional}
                />
              )}
            </fieldset>

            <div hidden={section !== 'translation' || locked} className="space-y-4">
              {/* Translation */}
              {translateDraft && (
                <fieldset {...editing('translate')} className="anx-panel min-w-0 space-y-3 p-5">
                  <div className="flex items-center justify-between">
                    <div className="flex items-center gap-2 font-semibold text-[16px]">
                      <Languages size={18} style={{ color: 'var(--anx-primary)' }} />
                      翻译服务
                    </div>
                    <div className="flex items-center gap-1.5">
                      <button
                        type="button"
                        data-testid="settings-save-translate-btn"
                        disabled={cannotSave || translation.saving}
                        onClick={() =>
                          saveServicesMut.mutate(
                            { translate: translateDraft, selectionTranslate: selectionDraft },
                            {
                              onSuccess: async () => {
                                if (
                                  requirements === undefined ||
                                  (translateDraft.provider !== 'ai' && selectionDraft?.provider !== 'ai')
                                )
                                  return;
                                try {
                                  await translation.save({ translationRequirements: requirements });
                                  setRequirements(undefined);
                                } catch {
                                  setServiceNotice('翻译服务已保存，翻译要求尚未同步，请重试。');
                                }
                              },
                            },
                          )
                        }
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

                  {(translateDraft.provider === 'ai' || selectionDraft?.provider === 'ai') &&
                    aiLink('models', '按场景指定模型', 'translate')}
                  <TranslationServiceEditor
                    label="全文"
                    value={translateDraft}
                    change={setTranslateDraft}
                    model={servicesQuery.data?.ai.scenes?.translate?.model}
                  />
                  <label className="block border-t border-[var(--anx-outline-variant)] pt-3 text-sm">
                    <input
                      type="checkbox"
                      checked={!selectionDraft}
                      onChange={(e) =>
                        setSelectionDraft(
                          e.target.checked
                            ? null
                            : {
                                provider: 'ai',
                                baseUrl: '',
                                sourceLang: translateDraft.sourceLang,
                                targetLang: translateDraft.targetLang,
                                defaultMode: translateDraft.defaultMode,
                                stackedMobile: translateDraft.stackedMobile,
                              },
                        )
                      }
                    />{' '}
                    选文翻译跟随全文服务
                  </label>
                  {selectionDraft ? (
                    <TranslationServiceEditor
                      label="选文"
                      value={selectionDraft}
                      change={setSelectionDraft}
                      model={servicesQuery.data?.ai.scenes?.translate?.model}
                    />
                  ) : (
                    basis?.selectionTranslate && <p className="text-sm">保存后将清除单独的选文服务和密钥。</p>
                  )}
                  {(translateDraft.provider === 'ai' || selectionDraft?.provider === 'ai') && (
                    <label className="block text-sm">
                      翻译要求
                      <textarea
                        className="anx-field"
                        maxLength={32768}
                        placeholder="可选，例如保留人物称谓"
                        value={requirements ?? String(translation.values.translationRequirements ?? '')}
                        disabled={
                          !translation.ready || translation.saving || translation.conflicts.length > 0
                        }
                        onChange={(e) => setRequirements(e.target.value)}
                      />
                      {translation.failed && <span role="alert">无法同步翻译要求，请重试。</span>}
                      {translation.conflicts.length > 0 && <span role="alert">请在下方核对翻译设置。</span>}
                    </label>
                  )}
                </fieldset>
              )}
              {section === 'translation' && (
                <SharedTranslationSettings revision={servicesQuery.data?.revision} />
              )}
              <section className="anx-panel space-y-2 p-4">
                <h3 className="font-semibold">缓存</h3>
                <p className="text-sm">清除当前云库中所有书籍的译文。再次翻译可能产生费用。</p>
                <button
                  type="button"
                  disabled={clearTranslateCacheMut.isPending}
                  onClick={() => {
                    if (window.confirm('清除整个云库的译文缓存？再次翻译可能产生费用。'))
                      clearTranslateCacheMut.mutate();
                  }}
                  className="rounded-full border px-2.5 py-1 text-[12px]"
                  style={{ borderColor: 'var(--anx-outline-variant)' }}
                >
                  清除云库译文缓存
                </button>
              </section>
            </div>
            <fieldset
              hidden={item !== 'search' || locked}
              {...editing('search')}
              className="anx-panel min-w-0 space-y-3 p-5"
            >
              <div className="flex items-center justify-between">
                <strong>联网搜索 · Tavily</strong>
                <button
                  type="button"
                  className="rounded-full px-3 py-1 text-sm"
                  style={{ background: 'var(--anx-primary)', color: 'var(--anx-on-primary)' }}
                  disabled={locked || cannotSave}
                  onClick={() => saveServicesMut.mutate({ search: searchDraft })}
                >
                  保存搜索设置
                </button>
              </div>
              <p className="text-sm">在对话中单独允许联网。更换地址会清除旧密钥。</p>
              <input
                className="w-full rounded-lg border p-2"
                aria-label="搜索接口地址"
                placeholder="https://api.tavily.com/search"
                value={searchDraft.baseUrl}
                onChange={(e) => setSearchDraft({ ...searchDraft, baseUrl: e.target.value, apiKey: '' })}
              />
              <input
                className="w-full rounded-lg border p-2"
                aria-label="搜索密钥"
                type="password"
                autoComplete="new-password"
                placeholder={basis?.search?.hasApiKey ? '已保存，留空保留' : '可选密钥'}
                value={searchDraft.apiKey}
                onChange={(e) =>
                  setSearchDraft({ ...searchDraft, apiKey: e.target.value, clearApiKey: false })
                }
              />
              {basis?.search?.hasApiKey && (
                <label>
                  <input
                    type="checkbox"
                    checked={searchDraft.clearApiKey}
                    onChange={(e) =>
                      setSearchDraft({ ...searchDraft, apiKey: '', clearApiKey: e.target.checked })
                    }
                  />{' '}
                  清除已保存的搜索密钥
                </label>
              )}
            </fieldset>
            {basis && (
              <>
                <fieldset
                  hidden={!route.mineru || locked}
                  id="ocr-mineru"
                  key={'ocr' + reloadId}
                  {...editing('mineru')}
                  className="min-w-0"
                >
                  <MineruSettings
                    saved={basis.mineru}
                    pending={cannotSave}
                    onSave={(mineru) => saveServicesMut.mutateAsync({ mineru })}
                  />
                </fieldset>
                <fieldset
                  hidden={section !== 'narration' || locked}
                  key={'tts' + reloadId}
                  {...editing('tts')}
                  className="min-w-0"
                >
                  <SpeechSettings
                    initial={basis.tts}
                    busy={cannotSave}
                    save={async (tts) => {
                      await saveServicesMut.mutateAsync({ tts });
                    }}
                  />
                </fieldset>
              </>
            )}
            <div hidden={section !== 'index'} className="space-y-4">
              {section === 'index' && (
                <section className="anx-panel p-5">
                  <SemanticIndex />
                </section>
              )}
              <section className="anx-panel space-y-3 p-5">
                <div className="flex items-center justify-between">
                  <div className="flex items-center gap-2 font-semibold text-[16px]">
                    <Search size={18} style={{ color: 'var(--anx-primary)' }} />
                    全库关键词索引
                  </div>
                  <button
                    type="button"
                    data-testid="settings-reindex-btn"
                    disabled={reindexMut.isPending || searchStatusQuery.data?.indexing}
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
                <div
                  className="rounded-xl p-3.5 text-[13px]"
                  style={{ backgroundColor: 'var(--anx-surface)' }}
                >
                  <div>
                    {(searchStatusQuery.isError ||
                      reindexMut.isError ||
                      searchStatusQuery.data?.indexError) && (
                      <p role="alert">未能更新索引状态，请检查云库连接后重试。</p>
                    )}
                    {!!searchStatusQuery.data?.limitedBooks && (
                      <p>{searchStatusQuery.data.limitedBooks} 本达到提取上限，可能只包含部分正文。</p>
                    )}
                    {!!searchStatusQuery.data?.failedBooks && (
                      <p>{searchStatusQuery.data.failedBooks} 本未提取到正文，请检查原件和文字层。</p>
                    )}
                    {searchStatusQuery.data?.indexing ? '正在整理正文' : '已索引书籍'}：
                    <strong>{searchStatusQuery.data?.indexedBooks ?? 0}</strong> /{' '}
                    {searchStatusQuery.data?.totalBooks ?? 0} 本
                  </div>
                  <div className="mt-1">
                    全文检索段落总数：<strong>{searchStatusQuery.data?.totalPassages ?? 0}</strong> 段
                  </div>
                  <div className="mt-1.5 text-[12px] opacity-65">
                    按 <kbd className="rounded border px-1">Ctrl+K</kbd> 随时唤起全库检索。
                  </div>
                </div>
              </section>
            </div>

            <section hidden={section !== 'reading'} className="anx-panel p-5">
              {deleteFontMut.isError && <p role="alert">未能移除字体，请检查是否仍在使用。</p>}
              <div className="mb-3 flex items-center justify-between">
                <div className="flex items-center gap-2 font-semibold text-[16px]">
                  <Type size={18} style={{ color: 'var(--anx-primary)' }} />
                  阅读字体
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
                  accept={fontFormats}
                  className="hidden"
                  onChange={(e) => {
                    const f = e.target.files?.[0];
                    if (f) void handleUploadFont(f);
                    e.target.value = '';
                  }}
                />
              </div>
              <p className="mb-3 text-sm">
                上传后，同一云库的网页可在「排版与主题」或「外观」中选用。正文和界面字体分别设置。
              </p>
              {fontsQuery.isPending ? (
                <p>正在读取字体列表…</p>
              ) : fontsQuery.isError ? (
                <p role="alert">
                  无法读取字体列表。<button onClick={() => void fontsQuery.refetch()}>重试</button>
                </p>
              ) : (fontsQuery.data?.items ?? []).length === 0 ? (
                <div className="text-[13px] opacity-65">
                  暂无自定义字体。上传 .ttf / .otf / .woff / .woff2 后，可在外观和阅读排版中分别选用。
                </div>
              ) : (
                <div className="space-y-2">
                  {(fontsQuery.data?.items ?? []).map((f) => (
                    <div
                      key={f.name}
                      className="flex flex-wrap items-center justify-between gap-2 rounded-xl px-3.5 py-2.5 text-[13.5px]"
                      style={{ backgroundColor: 'var(--anx-surface)' }}
                    >
                      <span>
                        {f.name} · {Math.round(f.sizeBytes / 1024)} KB
                      </span>
                      <button
                        type="button"
                        onClick={() => {
                          if (window.confirm('从云库移除字体“' + f.name + '”？'))
                            deleteFontMut.mutate(f.name);
                        }}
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

            {section === 'archive' && archive.isPending && <p>正在读取历史资料…</p>}
            {section === 'archive' && archive.data?.items.length === 0 && <p>当前云库没有历史资料。</p>}
            {section === 'archive' && archive.data && archive.data.items.length > 0 && (
              <section className="anx-panel p-5">
                <p className="my-2 text-sm opacity-75">仅供回看和导出，不会自动加入 AI 对话。</p>
                {archive.data.items.map((row) => (
                  <details
                    key={row.kind + '/' + row.id}
                    className="border-t py-3"
                    style={{ borderColor: 'var(--anx-outline-variant)' }}
                  >
                    <summary className="cursor-pointer break-words">
                      {
                        { topics: '旧主题记录', book_methods: '旧读法记录', book_memories: '旧书籍记忆' }[
                          row.kind
                        ]
                      }{' '}
                      · {row.id}
                    </summary>
                    {row.versions.map((version, index) => {
                      let text = version;
                      try {
                        const data = JSON.parse(version);
                        if (data && typeof data === 'object') {
                          text =
                            [
                              data.bookTitle ?? data.bookKey,
                              data.name ?? data.title,
                              data.body ?? data.text ?? data.content,
                            ]
                              .filter((v) => typeof v === 'string')
                              .join('\n') || JSON.stringify(data, null, 2);
                        }
                      } catch {
                        /* Older entries also contain plain text. */
                      }
                      return (
                        <p key={index} className="mt-2 whitespace-pre-wrap break-words">
                          {text}
                        </p>
                      );
                    })}
                  </details>
                ))}
                <button
                  type="button"
                  className="rounded-full px-4 py-2 text-sm"
                  style={{
                    background: 'var(--anx-primary-container)',
                    color: 'var(--anx-on-primary-container)',
                  }}
                  onClick={() =>
                    triggerDownload(
                      'Anx-history.json',
                      JSON.stringify(archive.data, null, 2),
                      'application/json',
                    )
                  }
                >
                  导出原始记录
                </button>
              </section>
            )}
            {section === 'archive' && archive.isError && (
              <p role="alert">
                历史资料暂时无法读取。<button onClick={() => void archive.refetch()}>重试</button>
              </p>
            )}

            {section === 'storage' && <CloudStoragePanel />}
            <section hidden={section !== 'storage'} className="anx-panel p-5">
              {backupMut.isError && <p role="alert">未能创建备份，请检查服务器空间与连接。</p>}
              <div className="mb-3 flex flex-wrap items-center justify-between gap-2">
                <div className="flex items-center gap-2 font-semibold text-[16px]">
                  <Monitor size={18} style={{ color: 'var(--anx-primary)' }} />
                  数据库备份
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
                  {backupMut.isPending ? '正在热备份…' : '立即备份数据库'}
                </button>
              </div>

              <p className="mb-3 text-[14px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
                热备份只保存数据库。换机恢复还需要书籍原件、附件和服务密钥，请在服务器上创建整库备份。
              </p>
            </section>
            {section === 'storage' && <BrowserFileCache />}
            {section === 'sync' && (
              <section className="anx-panel space-y-3 p-5">
                <h3 className="font-semibold">管理同步设备</h3>
                <p className="text-sm text-[var(--anx-on-surface-variant)]">
                  显示仍有访问权限的设备。撤销后，该设备需要重新登录。
                </p>
                {devicesQuery.isPending && <p>正在读取设备…</p>}
                {devicesQuery.isError && (
                  <p role="alert">
                    设备列表读取失败。<button onClick={() => void devicesQuery.refetch()}>重试</button>
                  </p>
                )}
                {(revokeMut.isError || rename.isError) && (
                  <p role="alert">设备操作失败，请重新检查连接和设备状态。</p>
                )}

                <div className="space-y-2">
                  {(devicesQuery.data?.devices ?? [])
                    .filter((dev) => !dev.revoked)
                    .map((dev) => {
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
                          className="flex flex-wrap items-center justify-between gap-2 rounded-xl px-3.5 py-2.5 text-[13.5px]"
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
                              </div>
                              <div className="text-[12px]" style={{ color: 'var(--anx-on-surface-variant)' }}>
                                {dev.platform} · 最近活跃 {new Date(dev.lastSeenMs).toLocaleString()}
                              </div>
                            </div>
                          </div>
                          <button
                            className="ml-auto px-2"
                            disabled={rename.isPending}
                            onClick={() => {
                              const name = window
                                .prompt('设备名称（最多 80 个字符）', dev.deviceName)
                                ?.trim();
                              if (name && name !== dev.deviceName) rename.mutate({ id: dev.deviceId, name });
                            }}
                          >
                            重命名
                          </button>
                          {!isCurrent && (
                            <button
                              type="button"
                              disabled={revokeMut.isPending}
                              onClick={() => {
                                if (
                                  window.confirm(
                                    '撤销“' + dev.deviceName + '”的访问权限？该设备需重新登录才能继续同步。',
                                  )
                                )
                                  revokeMut.mutate(dev.deviceId);
                              }}
                              className="flex items-center gap-1 rounded-lg px-2.5 py-1 text-[12.5px] text-red-500 hover:bg-red-500/10"
                            >
                              <ShieldOff size={14} />
                              撤销访问
                            </button>
                          )}
                        </div>
                      );
                    })}
                </div>
              </section>
            )}
          </div>
        </div>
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
  desc?: string;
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
        aria-label={label}
        checked={checked}
        onChange={(e) => onChange(e.target.checked)}
        className="h-5 w-5 accent-[var(--anx-primary)]"
      />
    </label>
  );
}
