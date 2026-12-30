import { useEffect, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { requestJson } from '../api/client';
import { cacheInventory, clearCache } from './pdfOcrCache';
import { useDefaultEngine, saveDefaultEngine, engineOptions, useOcrEngines } from './pdfOcrEngines';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';

type Model = { version: string; size: number; installed: boolean; valid: boolean; available: boolean };
const size = (n: number) => (n >= 1048576 ? (n / 1048576).toFixed(1) + ' MiB' : Math.ceil(n / 1024) + ' KiB');

export function OcrSettings({
  configure,
  threads = 1,
  saveThreads,
  savingThreads = false,
}: {
  configure: (service: 'vision' | 'mineru') => void;
  threads?: 1 | 2 | 4;
  saveThreads?: (threads: 1 | 2 | 4) => Promise<void>;
  savingThreads?: boolean;
}) {
  const { engines, providers } = useOcrEngines(true);
  const aiEnabled = useSceneEnabled('ocr');
  const name = useDefaultEngine();
  const [notice, setNotice] = useState('');
  const [cacheNotice, setCacheNotice] = useState('');
  const [busy, setBusy] = useState(false);
  const model = useQuery({
    queryKey: ['pdf-rapid-model'],
    queryFn: () => requestJson<Model>('/api/pdf/rapid'),
    retry: false,
  });
  const inventory = useQuery({
    queryKey: ['pdf-ocr-cache'],
    queryFn: cacheInventory,
    retry: false,
    gcTime: 0,
  });
  const change = async (remove: boolean) => {
    if (
      !window.confirm(
        remove
          ? '删除当前云库的 RapidOCR 模型？使用这个云库的其他浏览器也会停用该方式。保留已有识别结果和校正。'
          : '由云库从 files.pythonhosted.org 下载并校验约 15 MB 的模型包？只请求模型文件，不会发送书籍内容。',
      )
    )
      return;
    setBusy(true);
    setNotice('');
    try {
      await requestJson('/api/pdf/rapid', {
        method: remove ? 'DELETE' : 'POST',
        body: JSON.stringify({ confirm: true }),
      });
      await Promise.all([model.refetch(), providers.refetch()]);
      setNotice(remove ? '已删除模型。' : '模型已校验，可以使用。');
    } catch (error) {
      setNotice(error instanceof Error ? error.message : '模型操作未完成，请重试。');
    } finally {
      setBusy(false);
    }
  };
  const clear = async (scope: string, revision: string, title: string) => {
    if (!window.confirm('清除云库中《' + title + '》的机器识别结果？所有设备都会失去这些结果。保留校正、草稿和批注。')) return;
    try {
      await clearCache(scope, revision);
      await inventory.refetch();
      setCacheNotice('已清除这本书的机器识别结果。');
    } catch {
      setCacheNotice('清除失败，请刷新后核对识别结果。');
    }
  };
  const state = model.data;
  useEffect(() => {
    if (window.location.hash === '#rapidocr') document.getElementById('rapidocr')?.scrollIntoView();
  }, []);
  return (
    <div className="space-y-4 text-sm leading-relaxed">
      <section className="anx-panel space-y-3 p-5">
        <h2 className="text-base font-semibold">PDF 文字识别</h2>
        <label className="block">
          默认识别方式
          <select
            className="anx-field mt-1"
            value={name}
            onChange={async (e) => {
              setNotice('');
              try {
                await saveDefaultEngine(e.target.value);
                setNotice('已更新当前云库的默认识别方式。');
              } catch {
                setNotice('无法保存，请重新连接云库后核对。');
              }
            }}
          >
            {engineOptions(engines, name, providers.isFetching).map((e) => (
              <option key={e.name} value={e.name} disabled={e.disabled}>
                {e.label}
              </option>
            ))}
          </select>
        </label>
        <p>所有登录此云库的浏览器共用此默认值。打开 PDF 的「识别与校正」后，也可以临时换用其他方式。</p>
        <p>
          RapidOCR 在云库服务器处理图像，需要连接云库。首次使用请先
          <a className="underline" href="#rapidocr">安装或检查 RapidOCR</a>。
          模型不可用时不会自动改用远程服务。
        </p>
        <p>
          AI 文字识别和 MinerU 会在确认后接收所选页面或区域图像，可能产生费用。AI 校对会逐页发送 PDF 原页图像和当前文字，保存校正前不改正文。
        </p>
        {providers.isError && (
          <p role="alert">
            无法读取识别服务。
            <button className="underline" onClick={() => void providers.refetch()}>
              重试
            </button>
          </p>
        )}
        {(['vision', 'mineru'] as const).map((service) => {
          const engine = engines.find((e) => e.name === service);
          return (
            <div key={service} className="space-y-1 break-words border-t pt-3">
              <h3 className="font-semibold">{service === 'vision' ? 'AI 文字识别与校对' : 'MinerU'}</h3>
              <p>{service === 'vision' && !aiEnabled ? sceneOff('ocr') : engine?.label ?? (providers.isFetching ? '正在检查…' : '暂不可用')}</p>
              <button type="button" className="underline" onClick={() => configure(service)}>
                {service === 'vision' ? '选择支持图像的文字识别模型' : '配置并测试 MinerU'}
              </button>
            </div>
          );
        })}
      </section>
      {notice && <p role="status">{notice}</p>}
      <section id="rapidocr" className="anx-panel scroll-mt-20 space-y-3 p-5">
        <h3 className="font-semibold">RapidOCR · 云库本机模型</h3>
        <p>PP-OCRv4 中英文检测与识别，Apache-2.0。模型由当前云库的所有浏览器共用。</p>
        <label className="flex flex-wrap items-center gap-3">
          <span>识别线程</span>
          <select
            aria-label="RapidOCR 识别线程"
            className="anx-field w-24"
            value={threads}
            disabled={!saveThreads || savingThreads}
            onChange={(event) => {
              const next = Number(event.target.value);
              if (next === 1 || next === 2 || next === 4) {
                void saveThreads?.(next).catch(() => {
                  setNotice('线程设置保存失败，请检查云库连接后重试。');
                });
              }
            }}
          >
            <option value="1">1</option>
            <option value="2">2</option>
            <option value="4">4</option>
          </select>
          <span>1 核选 1，2–3 核选 2，4 核以上可选 4。</span>
        </label>
        <p>同一时间仍处理一页。从下一页起对当前云库的 RapidOCR 生效，不增加远程请求数。</p>
        {state && (
          <>
            <p>
              RapidOCR {state.version} · {size(state.size)} ·{' '}
              {state.valid ? '已校验' : state.installed ? '模型损坏，请重新下载' : '未安装'}
            </p>
            {!state.available && (
              <p role="alert">云库无法运行 RapidOCR，请检查 Python、NumPy 和 ONNX Runtime。</p>
            )}
            <div className="flex flex-wrap gap-3">
              {!state.valid && (
                <button
                  className="rounded border px-3 py-2"
                  disabled={!state.available || busy}
                  onClick={() => void change(false)}
                >
                  {state.installed ? '重新下载模型' : '下载并校验模型'}
                </button>
              )}
              {state.installed && (
                <button className="underline" disabled={busy} onClick={() => void change(true)}>
                  删除模型
                </button>
              )}
            </div>
          </>
        )}
        {model.isError && <p role="alert">暂时无法检查云库模型。</p>}
        <button
          className="underline"
          disabled={model.isFetching || busy}
          onClick={() => void Promise.all([model.refetch(), providers.refetch()])}
        >
          {busy ? '正在更新模型…' : model.isFetching ? '正在检查…' : '重新检查模型'}
        </button>
      </section>
      <section className="anx-panel space-y-3 p-5">
        <h3 className="font-semibold">云库中的机器识别结果</h3>
        <p>识别结果和校正分别按书籍版本保存。换浏览器后可继续查看，无需重新识别。大小为估算值。</p>
        {inventory.isError && <p role="alert">无法读取识别结果，请检查云库连接。</p>}
        {inventory.data?.length === 0 && <p>还没有机器识别结果。</p>}
        {inventory.data?.map((item) => (
          <div key={item.scope} className="flex flex-wrap items-center justify-between gap-2 border-t pt-3">
            <p className="min-w-0 break-words">
              {item.title} · {item.pages} 页 · {size(item.bytes)}
            </p>
            <button className="underline" onClick={() => void clear(item.scope, item.revision, item.title)}>
              清除本书识别结果
            </button>
          </div>
        ))}
        <button className="underline" onClick={() => void inventory.refetch()}>
          刷新识别列表
        </button>
        {cacheNotice && <p role="status">{cacheNotice}</p>}
      </section>
    </div>
  );
}
