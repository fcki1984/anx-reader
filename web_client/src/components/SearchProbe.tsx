import { useState } from 'react';
import { ApiError, requestJson } from '../api/client';

interface Props {
  draft: { baseUrl: string; apiKey: string; clearApiKey: boolean };
  revision?: number;
  disabled: boolean;
}

export function SearchProbe({ draft, revision, disabled }: Props) {
  const [busy, setBusy] = useState(false);
  const [last, setLast] = useState<{ draft: Props['draft']; revision?: number; text: string }>();
  async function probe() {
    if (busy || disabled || !draft.baseUrl.trim() || revision === undefined) return;
    setBusy(true);
    setLast(undefined);
    try {
      const result = await requestJson<{ credentialSent: boolean; returned: number }>(
        '/api/services/test-search',
        { method: 'POST', body: JSON.stringify({ revision, draft }) },
      );
      const credential = result.credentialSent ? '服务接受了带凭据的请求' : '未发送凭据';
      const hits = result.returned ? '已读出测试结果' : '响应格式正常，没有找到结果';
      setLast({ draft, revision, text: `搜索服务已连通，${credential}，${hits}。` });
    } catch (error) {
      const text =
        error instanceof ApiError && /^(?:search_[a-z0-9]+|bad_probe|services_changed)$/.test(error.code)
          ? `${error.message}（${error.code}）`
          : '测试未完成，请检查云库连接和服务设置。';
      setLast({ draft, revision, text });
    } finally {
      setBusy(false);
    }
  }
  return (
    <div className="space-y-2 text-sm">
      <p>按当前填写的配置搜索一次「EPUB」，可能消耗额度。不会保存配置，也不会发送书籍或对话内容。</p>
      <button
        type="button"
        className="rounded-full border px-3 py-1 disabled:opacity-50"
        disabled={busy || disabled || !draft.baseUrl.trim() || revision === undefined}
        onClick={probe}
      >
        {busy ? '测试中…' : '测试搜索服务'}
      </button>
      {last?.draft === draft && last.revision === revision && <p role="status">{last.text}</p>}
    </div>
  );
}
