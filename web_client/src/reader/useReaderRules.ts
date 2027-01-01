import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api, libraryStorageKey } from '../api/client';
import type { ReadingDataItem } from '../api/types';
import { notify } from '../components/Notifications';
import { activeDisplayRules, previewEdits, ruleScope } from './displayRules';
import type { DisplayRule } from './replaceNodes';
import { ruleSelectionChanged, ruleSelectionEvent } from './ruleSelection';
import { cloudState } from '../api/cloudState';
import { onReaderStateChange } from './readerState';

// Skip the definitions request when no rule is active in this library.
function hasSelection() {
  return cloudState.keys().some((key) => {
    if (!key.startsWith('["display-rule:') || cloudState.getItem(key) !== '1') return false;
    try {
      return key === libraryStorageKey(JSON.parse(key)[0]);
    } catch {
      return false;
    }
  });
}

const empty: ReadingDataItem<DisplayRule>[] = [];

export function useReaderRules(bookKey: string) {
  const [revision, bump] = useState(0);
  useEffect(() => {
    const changed = () => bump((n) => n + 1);
    const unsubscribe = onReaderStateChange((keys) => {
      if (ruleSelectionChanged(keys)) changed();
    });
    window.addEventListener(ruleSelectionEvent, changed);
    return () => {
      window.removeEventListener(ruleSelectionEvent, changed);
      unsubscribe();
    };
  }, []);
  const enabled = useMemo(hasSelection, [revision, bookKey]);
  const query = useQuery({
    queryKey: ['readingData', 'replacements'],
    queryFn: () => api.listReadingData<DisplayRule>('replacements'),
    enabled,
    staleTime: Infinity,
    retry: false,
  });
  const items = enabled ? query.data?.items ?? empty : empty;
  const needsScope = items.some(({ data }) => !!data.book);
  const scope = useQuery({
    queryKey: ['ruleScope', bookKey],
    queryFn: () => ruleScope(bookKey),
    enabled: needsScope,
    staleTime: Infinity,
    retry: false,
  });
  const active = useMemo(
    () => activeDisplayRules(items, scope.data, false),
    [items, scope.data, revision],
  );
  // A mounted frame must keep one consistent snapshot through layout. A
  // changed effective rule list remounts only the book it actually affects.
  const [attempt, rerun] = useState(0);
  const signature = useMemo(() => JSON.stringify([active, attempt]), [active, attempt]);
  const current = useRef({ items, signature, hash: scope.data, bookKey });
  current.current = { items, signature, hash: scope.data, bookKey };
  const rules = useCallback(async () => current.current.items, []);
  const retry = useCallback(async () => {
    await Promise.all([query.refetch(), needsScope && scope.refetch()]);
  }, [query.refetch, needsScope, scope.refetch]);
  const edit = useCallback(async (input: unknown, translation = false, onFailure?: () => void) => {
    const snapshot = current.current;
    const selected = translation ? activeDisplayRules(snapshot.items, snapshot.hash, true) : active;
    if (!selected.length || !Array.isArray(input) || !input.length || !input.every((s) => typeof s === 'string'))
      return [];
    const isCurrent = () => current.current.bookKey === bookKey && current.current.signature === signature;
    return previewEdits(input, selected, (message) => {
      if (!isCurrent()) return;
      onFailure?.();
      notify((translation ? '译文' : '正文') + message, {
        duration: 10000, label: '重试',
        onClick: () => {
          if (!isCurrent()) return;
          void retry().then(() => {
            if (isCurrent()) rerun((n) => n + 1);
          });
        },
      });
    }, attempt > 0);
  }, [active, attempt, bookKey, signature, retry]);
  const warning = enabled && (query.isError || query.isPaused)
    ? query.data ? '暂时无法刷新替换规则，继续使用上次的规则。' : '未能读取替换规则，暂时显示原文。'
    : needsScope && !scope.data && (scope.isError || scope.isPaused)
      ? '未能读取本书的替换规则，暂时只应用全库规则。' : '';
  useEffect(() => {
    if (warning) notify(warning, { label: '重试', onClick: () => void retry(), duration: 10000 });
  }, [warning, query.errorUpdatedAt, scope.errorUpdatedAt, retry]);

  return {
    ready: !enabled || (!query.isLoading && !scope.isLoading),
    signature,
    replaceText: active.length > 0,
    rules, edit,
    warning, retry,
  };
}
