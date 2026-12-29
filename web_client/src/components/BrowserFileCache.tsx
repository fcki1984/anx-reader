import { useState } from 'react';
import { clearReaderResources } from '../reader/readerResources';
import { requestJson } from '../api/client';

export function BrowserFileCache() {
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState('');

  async function clear() {
    setBusy(true);
    setMessage('');
    try {
      await requestJson('/api/browser/cache/clear', { method: 'POST' });
      clearReaderResources('cache');
      setMessage('已向浏览器发送清理请求。若浏览器不支持，请在浏览器设置中只清除缓存的图片和文件。');
    } catch {
      setMessage('清理请求未完成，请检查连接后重试。');
    } finally {
      setBusy(false);
    }
  }

  return (
    <section className="anx-panel space-y-3 p-5 text-sm">
      <h2 className="text-base font-semibold">浏览器缓存</h2>
      <p>清理此站点的文件缓存。正在阅读的书籍和使用中的字体不受影响，下次读取时可能需要重新下载。云库和本机待提交的记录都会保留。</p>
      {window.isSecureContext ? (
        <button type="button" className="rounded-xl border px-4 py-2" disabled={busy} onClick={clear}>
          {busy ? '正在请求清理…' : '清理浏览器缓存'}
        </button>
      ) : (
        <p>当前连接不支持网页清理。请在浏览器设置中只清除缓存的图片和文件，保留网站数据。</p>
      )}
      {message && <p role="status">{message}</p>}
    </section>
  );
}
