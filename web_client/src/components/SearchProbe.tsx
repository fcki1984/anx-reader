import { useState } from 'react';
import { ApiError, requestJson } from '../api/client';
import { searchEndpoint } from '../api/searchEndpoint';

interface Props {
  draft: { baseUrl: string; apiKey: string; clearApiKey: boolean };
  revision?: number;
  disabled: boolean;
}

function probeFailure(error: unknown) {
  if (error instanceof ApiError) {
    if (/^(?:search_[a-z0-9]+|bad_probe|services_changed)$/.test(error.code)) {
      return `${error.message}（${error.code}）`;
    }
    if (error.status === 401) return '云库登录已过期，请重新登录后测试。';
    if (error.status === 409) return '云库或服务设置已变更，请重新读取设置后测试。';
    return `云库未返回搜索测试结果（HTTP ${error.status}），暂时无法判断搜索服务是否可用。`;
  }
  if (error instanceof SyntaxError) return '云库返回的测试结果格式异常，无法确认搜索是否成功。';
  return '未收到云库的测试结果，请在连接恢复后重试。';
}

export function SearchProbe({ draft, revision, disabled }: Props) {
  const [busy, setBusy] = useState(false);
  const [last, setLast] = useState<{ draft: Props['draft']; revision?: number; text: string }>();
  const address = draft.baseUrl.trim();
  const endpoint = searchEndpoint(address);
  const canTest = !busy && !disabled && !!address && revision !== undefined;
  async function probe() {
    if (!canTest) return;
    setBusy(true);
    setLast(undefined);
    try {
      const result = await requestJson<{ ok: boolean; credentialSent: boolean; returned: number }>(
        '/api/services/test-search',
        { method: 'POST', body: JSON.stringify({ revision, draft }) },
      );
      if (result?.ok !== true || typeof result.credentialSent !== 'boolean' || ![0, 1].includes(result.returned))
        throw new SyntaxError();
      const credential = result.credentialSent ? '已使用密钥' : '未发送密钥';
      const hits = result.returned ? '已读取 1 条结果' : '没有找到结果';
      setLast({ draft, revision, text: `搜索成功，${hits}（${credential}）。` });
    } catch (error) {
      setLast({ draft, revision, text: probeFailure(error) });
    } finally {
      setBusy(false);
    }
  }
  return (
    <div className="space-y-2 text-sm">
      {endpoint !== address && <p className="break-all">将使用 {endpoint}</p>}
      <p>仅搜索一次「EPUB」，可能消耗额度。不会保存配置或发送书籍、对话内容。</p>
      <button
        type="button"
        className="rounded-full border px-3 py-1 disabled:opacity-50"
        disabled={!canTest}
        onClick={probe}
      >
        {busy ? '测试中…' : '测试搜索服务'}
      </button>
      {last?.draft === draft && last.revision === revision && <p role="status">{last.text}</p>}
    </div>
  );
}
