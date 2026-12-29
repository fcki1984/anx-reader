import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api, libraryStorageKey } from '../api/client';
import type { ReadingDataItem } from '../api/types';
import { digest } from '../theme/fonts';
import { notify } from '../components/Notifications';
import { activeDisplayRules, previewEdits } from './displayRules';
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
  const scope = useQuery({
    queryKey: ['ruleScope', bookKey],
    queryFn: () => digest(JSON.stringify(bookKey)),
    enabled: enabled && !!crypto.subtle,
    staleTime: Infinity,
  });
  const items = enabled ? query.data?.items ?? empty : empty;
  const active = useMemo(
    () => activeDisplayRules(items, scope.data, false),
    [items, scope.data, revision],
  );
  // A mounted frame must keep one consistent snapshot through layout. A
  // changed effective rule list remounts only the book it actually affects.
  const signature = useMemo(() => JSON.stringify(active), [active]);
  const current = useRef(items);
  current.current = items;
  const rules = useCallback(async () => current.current, []);
  const edit = useCallback(async (input: unknown) => {
    if (!active.length || !Array.isArray(input) || !input.length || !input.every((s) => typeof s === 'string'))
      return [];
    return previewEdits(input, active).catch(() => []);
  }, [active]);
  const warning = enabled && (query.isError || query.isPaused)
    ? query.data ? '暂时无法刷新替换规则，继续使用上次的规则。' : '未能读取替换规则，暂时显示原文。'
    : '';
  const retry = query.refetch;
  useEffect(() => {
    if (warning) notify(warning, { label: '重试', onClick: () => void retry(), duration: 10000 });
  }, [warning, query.errorUpdatedAt, retry]);

  return {
    ready: !enabled || (!query.isLoading && !scope.isLoading),
    signature,
    replaceText: active.length > 0,
    rules, edit,
    warning, retry,
  };
}
