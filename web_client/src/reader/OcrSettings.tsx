import { useEffect, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { requestJson } from '../api/client';
import { cacheInventory, clearCache } from './pdfOcrCache';
import { defaultEngine, defaultKey, engineOptions, useOcrEngines } from './pdfOcrEngines';
import { sceneOff, useSceneEnabled } from '../api/scenePermissions';

type Model = { version: string; size: number; installed: boolean; valid: boolean; available: boolean };
const size = (n: number) => (n >= 1048576 ? (n / 1048576).toFixed(1) + ' MiB' : Math.ceil(n / 1024) + ' KiB');

export function OcrSettings({ configure }: { configure: (service: 'vision' | 'mineru') => void }) {
  const { engines, providers } = useOcrEngines(true);
  const aiEnabled = useSceneEnabled('ocr');
  const [name, setName] = useState(defaultEngine);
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
  const clear = async (scope: string, title: string) => {
    if (!window.confirm('清除本浏览器中《' + title + '》的机器识别缓存？保留校正、草稿和批注。')) return;
    try {
      await clearCache(scope);
      await inventory.refetch();
      setCacheNotice('已清除这本书的机器识别缓存。');
    } catch {
      setCacheNotice('清除失败，请检查浏览器存储权限。');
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
            onChange={(e) => {
              try {
                localStorage.setItem(defaultKey(), e.target.value);
                setName(e.target.value);
                setNotice('已更新本浏览器在当前云库的默认识别方式。');
              } catch {
                setNotice('无法保存，请检查浏览器存储权限。');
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
        <p>只对本浏览器的当前云库生效。打开 PDF 的「识别与校正」后，也可以临时换用其他方式。</p>
        <p>
          RapidOCR 在云库服务器处理图像，需要连接云库。首次使用请先
          <a className="underline" href="#rapidocr">安装或检查 RapidOCR</a>。
          模型不可用时不会自动改用远程服务。
        </p>
        <p>
          AI 文字识别和 MinerU 会在确认后接收所选页面或区域图像，可能产生费用。AI
          校对还会发送待校对的那一行文字。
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
        <h3 className="font-semibold">本浏览器的识别缓存</h3>
        <p>按书籍和原件版本分别存储。机器结果不跨端同步，保存的人工校正由云库同步。大小为估算值。</p>
        {inventory.isError && <p role="alert">无法读取识别缓存，请检查浏览器存储权限。</p>}
        {inventory.data?.length === 0 && <p>还没有机器识别缓存。</p>}
        {inventory.data?.map((item) => (
          <div key={item.scope} className="flex flex-wrap items-center justify-between gap-2 border-t pt-3">
            <p className="min-w-0 break-words">
              {item.title} · {item.pages} 页 · {size(item.bytes)}
            </p>
            <button className="underline" onClick={() => void clear(item.scope, item.title)}>
              清除本书缓存
            </button>
          </div>
        ))}
        <button className="underline" onClick={() => void inventory.refetch()}>
          刷新缓存列表
        </button>
        {cacheNotice && <p role="status">{cacheNotice}</p>}
      </section>
    </div>
  );
}
