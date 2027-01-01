import { useEffect, useMemo, useState } from 'react';
import { nextChapterHref, outlinePreviewRows, type OutlineRow } from './epubOutline';
import type { FoliateBridge } from './foliateBridge';

export function OutlinePreview({ rows, bridge }: { rows: OutlineRow[]; bridge: FoliateBridge }) {
  const entries = useMemo(() => outlinePreviewRows(rows), [rows]);
  const [index, setIndex] = useState<number>();
  const [whole, setWhole] = useState(false);
  const current = index === undefined ? undefined : entries[index];
  const [content, setContent] = useState<{ entry: typeof current; text: string; more?: boolean }>();

  useEffect(() => {
    if (!current || index === undefined) return;
    let active = true;
    // Foliate resolves the two locations against a detached spine document.
    // Never navigate the live view just to inspect a proposed chapter.
    void bridge
      .call<string>('getChapterContentByHref', current.href, {
        // Two extra UTF-16 units distinguish a full preview from a split emoji.
        maxChars: whole ? undefined : 802,
        nextHref: nextChapterHref(entries, index),
      })
      .then(
        (text) => {
          if (!active) return;
          const more = !whole && text?.length > 800;
          const preview = more ? text.slice(0, 800).replace(/[\uD800-\uDBFF]$/, '') : text;
          setContent({ entry: current, text: preview?.trim() || '本章没有可预览的文字。', more });
        },
        () => {
          if (active) setContent({ entry: current, text: '无法读取章头，请重新打开预览。' });
        },
      );
    return () => {
      active = false;
    };
  }, [bridge, current, entries, index, whole]);

  return (
    <>
      <ol className="max-h-60 overflow-auto">
        {entries.map(({ label, parent, level }, i) => (
          <li key={i} style={{ paddingInlineStart: Math.min(level - 1, 6) * 12 }}>
            <button
              type="button"
              className="w-full rounded-lg px-2 py-2 text-left break-words aria-expanded:bg-[var(--anx-primary-container)]"
              aria-label={'预览章头 · ' + (parent ? parent + ' › ' : '') + label}
              aria-expanded={index === i}
              onClick={() => {
                setWhole(false);
                setContent(undefined);
                setIndex(index === i ? undefined : i);
              }}
            >
              {parent && <small className="block opacity-70">{parent}</small>}
              <span>{label}</span>
            </button>
          </li>
        ))}
      </ol>
      {current && (
        <section aria-label="章头预览" className="rounded-xl border border-[var(--anx-outline-variant)] p-3">
          <div className="flex items-start gap-2">
            <strong className="min-w-0 flex-1 break-words">
              {current.parent && current.parent + ' › '}
              {current.label}
            </strong>
            <button type="button" aria-label="关闭章头预览" onClick={() => setIndex(undefined)}>
              收起
            </button>
          </div>
          <p
            role="status"
            className="mt-2 max-h-52 overflow-auto whitespace-pre-wrap break-words leading-relaxed"
          >
            {content?.entry === current ? content.text : '正在读取章头…'}
          </p>
          {!whole && content?.entry === current && content.more && (
            <button type="button" className="py-2" onClick={() => {
              setContent(undefined);
              setWhole(true);
            }}>查看整章</button>
          )}
        </section>
      )}
    </>
  );
}
