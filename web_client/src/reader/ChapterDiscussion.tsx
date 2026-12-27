import { useEffect, useRef, useState } from 'react';
import { MessageSquare } from 'lucide-react';
import type { CloudNote } from '../api/types';
import type { TocItem } from './foliateBridge';
import type { ThoughtAnchor } from './AnnotationDrafts';
import { firstHref, tocId, taggedCfi, tocThoughtId } from './tocThought';

export function discussionIndex(notes: CloudNote[]) {
  const map = new Map<string, { count: number; cfi: string }>();
  for (const n of notes) {
    if (n.isDeleted || n.type === 'bookmark' || !n.readerNote?.trim()) continue;
    const id = tocId(n.cfi);
    if (!id) continue;
    const group = map.get(id);
    if (group) group.count++;
    else map.set(id, { count: 1, cfi: n.cfi });
  }
  return map;
}

export function ChapterDiscussion({
  path,
  discussions,
  visible = true,
  resolve,
  open,
}: {
  path: TocItem[];
  discussions: ReturnType<typeof discussionIndex>;
  visible?: boolean;
  resolve: (href: string) => Promise<string | undefined>;
  open: (anchor: ThoughtAnchor) => void;
}) {
  const [id, setId] = useState('');
  const [pending, setPending] = useState(false);
  const [failed, setFailed] = useState(false);
  const item = path[path.length - 1];
  const href = firstHref(item);
  const title = item.label.trim();
  const chapter = path
    .map((p) => p.label.trim())
    .filter(Boolean)
    .join(' · ');
  const pathKey = JSON.stringify(path.map((p) => [p.href, p.label]));
  const active = useRef('');
  // A chapter without a counter only needs an ID if the reader opens it.
  const showCounter = visible && discussions.size > 0;
  useEffect(() => {
    active.current = pathKey;
    setId('');
    setFailed(false);
    setPending(false);
    if (showCounter) void tocThoughtId(path)
      .then((id) => {
        if (active.current === pathKey) setId(id);
      })
      .catch(() => {
        if (active.current === pathKey) setFailed(true);
      });
    return () => {
      active.current = '';
    };
  }, [pathKey, showCounter]);
  const posts = discussions.get(id);
  if (!href || !title) return null;
  async function show() {
    setPending(true);
    setFailed(false);
    try {
      const current = id || await tocThoughtId(path);
      if (active.current !== pathKey) return;
      setId(current);
      const cfi = discussions.get(current)?.cfi ?? taggedCfi((await resolve(href)) ?? '', current);
      if (active.current === pathKey) open({ cfi, quote: title, chapter });
    } catch {
      if (active.current === pathKey) setFailed(true);
    } finally {
      if (active.current === pathKey) setPending(false);
    }
  }
  return (
    <button
      type="button"
      className="flex min-h-11 items-center gap-1 p-2"
      aria-label={chapter + '的想法'}
      title={failed ? (id ? '无法定位目录，请重试' : '请使用 HTTPS 或本机地址打开目录讨论') : '目录想法'}
      disabled={pending || (showCounter && !id && !failed)}
      onClick={() => void show()}
    >
      <MessageSquare size={16} />
      {visible && posts && <small>{posts.count}</small>}
      {failed && <small role="alert">无法定位</small>}
    </button>
  );
}
