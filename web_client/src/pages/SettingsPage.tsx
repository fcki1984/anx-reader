import React, { useRef, useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import {
  Check,
  DatabaseBackup,
  Laptop,
  LogOut,
  Monitor,
  Palette,
  ShieldOff,
  Smartphone,
  Trash2,
  Type,
  Upload,
} from 'lucide-react';
import { api } from '../api/client';
import { READER_PALETTES, type PaletteId, type ThemeModePref } from '../theme/readerPalette';
import { useAnxTheme } from '../theme/ThemeContext';

interface SettingsPageProps {
  onLoggedOut: () => void;
}

export function SettingsPage({ onLoggedOut }: SettingsPageProps) {
  const { prefs, updatePrefs } = useAnxTheme();
  const queryClient = useQueryClient();
  const fontInputRef = useRef<HTMLInputElement>(null);
  const [backupNotice, setBackupNotice] = useState<string | null>(null);

  const devicesQuery = useQuery({
    queryKey: ['devices'],
    queryFn: () => api.listDevices(),
  });

  const fontsQuery = useQuery({
    queryKey: ['assets', 'font'],
    queryFn: () => api.listAssets('font'),
  });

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

  return (
    <div className="flex h-full flex-col overflow-hidden">
      <header className="flex items-center justify-between px-5 pb-3 pt-4">
        <h1 className="font-semibold text-[24px]">设置</h1>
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
        {/* Appearance (1:1 ReaderPalette + OLED + E-Ink + Reduce Motion) */}
        <section className="anx-panel p-5">
          <div className="mb-4 flex items-center gap-2 font-semibold text-[16px]">
            <Palette size={18} style={{ color: 'var(--anx-primary)' }} />
            外观与阅读配色（与设备端 1:1 同步规范）
          </div>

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

        {/* Custom Cloud Fonts */}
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

        {/* Connected Cloud Devices & Token Revocation + Hot Backup */}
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
