import { useEffect } from 'react';
import { Link, useLocation } from 'react-router-dom';
import { ApiError } from '../api/client';
import type { SearchIndexStatus } from '../api/types';
import type { useSemanticIndex } from './SemanticIndex';

// A task can still be running, or have failed in the past, while every
// current edition is searchable. Only describe gaps in the selected scope.
export function keywordGap(status?: SearchIndexStatus) {
  if (!status) return '';
  const parts: string[] = [];
  if (status.unindexedBooks) parts.push(`${status.unindexedBooks} 本未建关键词索引`);
  if (status.staleBooks) parts.push(`${status.staleBooks} 本关键词索引已过期`);
  if (status.unavailableBooks) parts.push(`${status.unavailableBooks} 本缺原件`);
  if (status.extractionFailedBooks) parts.push(`${status.extractionFailedBooks} 本正文提取失败`);
  if (status.emptyBooks) parts.push(`${status.emptyBooks} 本未提取到正文`);
  if (!parts.length && !status.limitedBooks && status.indexedBooks < status.totalBooks)
    parts.push(`${status.totalBooks - status.indexedBooks} 本正文尚不可查`);
  if (status.boundaryGapBooks) parts.push(`${status.boundaryGapBooks} 本旧版索引可能漏掉长文或跨段内容，请更新关键词索引`);
  if (status.limitedBooks) parts.push(`${status.limitedBooks} 本正文提取不完整`);
  if (status.pdfGapPages) parts.push(`${status.pdfGapPages} 页 PDF 文字缺失或较少，可能漏搜`);
  if (status.unsupportedBooks) parts.push(`另有 ${status.unsupportedBooks} 本格式不支持正文索引`);
  if (parts.length) parts.unshift(`关键词可查 ${status.indexedBooks} / ${status.totalBooks} 本${status.limitedBooks ? '（含部分收录）' : ''}`);
  return parts.join('，');
}

export function useSemanticGap(semantic: ReturnType<typeof useSemanticIndex>, encoder: string, error: Error | null) {
  const { query, model, status } = semantic;
  const changed = error instanceof ApiError && error.code === 'semantic_changed';
  const refresh = query.refetch;
  useEffect(() => {
    // A different device can switch models or replace a book between
    // receiving the coverage report and submitting the query.
    if (changed) void refresh();
  }, [changed, refresh]);
  if (query.isError) return '未能核对语义索引';
  if (!status) return '';
  if (!status.books) return '没有支持语义检索的书籍';
  if (encoder !== (model?.key ?? '')) return '模型或索引已变化，请重新选择语义';
  if (changed) return '语义索引已变化，请重试';
  if (error instanceof ApiError && error.code === 'semantic_unavailable') return '语义检索暂不可用';
  if (!model || !model.available) return '语义检索未启用';
  const parts: string[] = [];
  if (model.staleBooks) parts.push(`${model.staleBooks} 本语义索引已过期`);
  if (model.partialBooks) parts.push(`${model.partialBooks} 本语义索引未完成`);
  if (model.unavailableBooks) parts.push(`${model.unavailableBooks} 本语义索引缺原件`);
  if (model.emptyBooks) parts.push(`${model.emptyBooks} 本没有可编码的正文`);
  if (model.limitedBooks) parts.push(`${model.limitedBooks} 本正文提取不完整，未参加语义检索`);
  if (model.failedBooks) parts.push(`${model.failedBooks} 本语义索引失败`);
  const classified = [model.staleBooks, model.partialBooks, model.unavailableBooks,
    model.emptyBooks, model.limitedBooks, model.failedBooks];
  const missing = model.unindexedBooks ??
    classified.reduce<number>((left, count) => left - (count ?? 0), status.books - model.readyBooks);
  if (missing > 0) parts.push(`${missing} 本未建语义索引`);
  if (parts.length) parts.unshift(`语义可查 ${model.readyBooks} / ${status.books} 本`);
  return parts.join('，');
}

export function SearchCoverage({ reason, leave }: { reason: string; leave?: () => void }) {
  const source = useLocation();
  if (!reason) return null;
  const reading = source.pathname.startsWith('/read/');
  return (
    <p role="status" className="py-1 text-xs leading-relaxed text-[var(--anx-on-surface-variant)]">
      {reason}。{' '}
      <Link
        className="whitespace-nowrap text-[var(--anx-primary)] underline"
        to="/settings?section=index"
        state={reading
          ? { chatReturn: source.key, settingsChild: true, parentTitle: '阅读' }
          : source.pathname === '/' ? { settingsChild: true, parentTitle: '书架' } : undefined}
        onClick={(event) => {
          if (!event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey && event.button === 0)
            leave?.();
        }}
      >
        去设置
      </Link>
    </p>
  );
}
