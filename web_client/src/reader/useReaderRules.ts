import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { api, libraryStorageKey } from '../api/client';
import type { ReadingDataItem } from '../api/types';
import { digest } from '../theme/fonts';
import { notify } from '../components/Notifications';
import { activeDisplayRules, previewEdits } from './displayRules';
import type { DisplayRule } from './replaceNodes';
import { ruleSelectionEvent } from './ruleSelection';

// Activation lives on this device. A fresh profile with no enabled rules
// needs neither a round trip for definitions nor chapter text serialization.
function hasSelection() {
  try {
    for (let i = 0; i < localStorage.length; i++) {
      const key = localStorage.key(i);
      if (!key?.startsWith('["display-rule:') || localStorage.getItem(key) !== '1') continue;
      try {
        const name = JSON.parse(key)[0];
        if (typeof name === 'string' && key === libraryStorageKey(name)) return true;
      } catch {
        // Ignore an unrelated or malformed key and keep looking.
      }
    }
  } catch {
    // When storage is unavailable ruleEnabled also returns false.
  }
  return false;
}

const empty: ReadingDataItem<DisplayRule>[] = [];

export function useReaderRules(bookKey: string) {
  const [revision, bump] = useState(0);
  useEffect(() => {
    const changed = () => bump((n) => n + 1);
    const storage = (e: StorageEvent) => {
      if (!e.key || e.key.startsWith('["display-rule')) changed();
    };
    window.addEventListener(ruleSelectionEvent, changed);
    window.addEventListener('storage', storage);
    return () => {
      window.removeEventListener(ruleSelectionEvent, changed);
      window.removeEventListener('storage', storage);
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
