import { useState } from 'react';
import { requestJson } from '../api/client';
import type { CloudServicesConfig } from '../api/types';

export function MineruSettings({
  saved,
  onSave,
  pending,
}: {
  saved: CloudServicesConfig['mineru'];
  onSave: (config: CloudServicesConfig['mineru']) => Promise<unknown>;
  pending: boolean;
}) {
  const [url, setUrl] = useState<string>();
  const [token, setToken] = useState('');
  const [remove, setRemove] = useState(false);
  const [testing, setBusy] = useState(false);
  const busy = testing || pending;
  const [notice, setNotice] = useState('');
  const endpoint = url ?? saved?.baseUrl ?? '';
  const changed = endpoint !== (saved?.baseUrl ?? '');
  const save = async () => {
    setBusy(true);
    try {
      await onSave({
        baseUrl: endpoint.trim(),
        ...(token.trim() ? { apiKey: token.trim() } : {}),
        clearApiKey: remove || (changed && !token.trim()),
      });
      setUrl(undefined);
      setToken('');
      setRemove(false);
      setNotice('已保存到当前云库。');
    } catch {
      setNotice('保存失败，请检查服务地址和密钥。');
    } finally {
      setBusy(false);
    }
  };
  const test = async () => {
    if (!window.confirm('将向 ' + endpoint + ' 发送一张合成测试图，可能产生费用。继续吗？')) return;
    setBusy(true);
    try {
      await requestJson('/api/pdf/mineru/test', {
        method: 'POST',
        body: JSON.stringify({ baseUrl: endpoint }),
      });
      setNotice('服务已识别测试图。');
    } catch {
      setNotice('测试失败，请核对已保存的服务地址、密钥和服务状态。');
    } finally {
      setBusy(false);
    }
  };
  return (
    <section className="anx-panel p-5 space-y-3">
      <h3 className="font-medium">PDF 识别 · MinerU</h3>
      <p className="text-sm opacity-75">
        可选。仅在你确认后发送页面或框选图像。留空可使用云库服务器自带的文字识别。
      </p>
      <label className="block text-sm">
        服务地址
        <input
          type="url"
          disabled={busy}
          className="block w-full mt-1 border rounded-lg p-2"
          placeholder="https://mineru.net"
          value={endpoint}
          onChange={(e) => {
            setUrl(e.target.value);
            setRemove(false);
            setToken('');
            setNotice('');
          }}
        />
      </label>
      <label className="block text-sm">
        密钥
        <input
          type="password"
          autoComplete="new-password"
          disabled={busy || remove}
          className="block w-full mt-1 border rounded-lg p-2"
          placeholder={saved?.hasApiKey && !changed ? '已保存，留空保留现有密钥' : '自托管服务可留空'}
          value={token}
          onChange={(e) => setToken(e.target.value)}
        />
      </label>
      {saved?.hasApiKey &&
        (changed ? (
          <p className="text-sm">更换服务地址会移除旧密钥。</p>
        ) : (
          <label className="block text-sm">
            <input
              type="checkbox"
              checked={remove}
              disabled={busy}
              onChange={(e) => {
                setRemove(e.target.checked);
                setToken('');
              }}
            />{' '}
            移除密钥
          </label>
        ))}
      <div className="flex gap-4">
        <button className="border rounded-lg px-3 py-2" disabled={busy} onClick={() => void save()}>
          保存 MinerU 设置
        </button>
        <button disabled={busy || !endpoint || changed || !!token || remove} onClick={() => void test()}>
          测试连接
        </button>
      </div>
      {notice && <p role="status">{notice}</p>}
    </section>
  );
}
