import { useMemo, useRef, useState } from 'react';
import type { AiChatMessage, AiCitation } from '../api/types';
import { ReadingMarkdown } from './ReadingMarkdown';
import { cardExport, citationNumbers, replyBlocks, type Item, type ListBlock } from './replyBlocks';

type Controls = { onPick?: (text: string) => void; onCite: (citation: AiCitation) => void };
type Sources = { citations?: AiCitation[]; onCite: Controls['onCite'] };
const action =
  'min-h-10 rounded-full border border-[var(--anx-outline-variant)] px-3 py-2 text-sm enabled:cursor-pointer disabled:opacity-45 enabled:hover:bg-black/5';
const actions = 'mt-2 flex flex-wrap items-center gap-2';

export function InteractiveReply({
  message, onPick, onCite, book,
}: Controls & { message: AiChatMessage; book?: boolean }) {
  const interactive = message.role === 'assistant' && !message.interruption;
  const blocks = useMemo(
    () => (interactive ? replyBlocks(message.content) : []),
    [interactive, message.content],
  );
  if (!interactive) return <ReadingMarkdown text={message.content} book={book} />;
  return blocks.map((block, i) => {
    if (block.kind === 'markdown') return <ReadingMarkdown key={i} text={block.text} book={book} />;
    if (block.kind === 'text')
      return (
        <div key={i} className="whitespace-pre-wrap">
          {block.text}
        </div>
      );
    return (
      <section
        key={i + JSON.stringify(block)}
        aria-label={block.title}
        data-reply={block.kind}
        className="my-3 min-w-0 space-y-2 whitespace-normal rounded-xl border border-[var(--anx-outline-variant)] p-3 [overflow-wrap:anywhere]"
      >
        <h4 className="font-semibold">{block.title}</h4>
        <List block={block} onPick={onPick} onCite={onCite} citations={message.citations} />
      </section>
    );
  });
}

function Links({ text, citations, onCite, compare }: Sources & { text: string; compare?: boolean }) {
  const ids = citationNumbers(text);
  if (!ids.length) return compare ? <small className="opacity-75">未标注出处</small> : null;
  return (
    <div className="flex flex-wrap gap-2">
      {ids.map((id) => {
        const source = citations?.find((c) => c.index === id);
        return source ? (
          <button
            type="button"
            className="min-h-9 cursor-pointer py-1 font-medium text-[var(--anx-primary)]"
            key={id}
            onClick={() => onCite(source)}
          >
            【{id}】
          </button>
        ) : (
          <small key={id}>[{id}] 出处不可用</small>
        );
      })}
    </div>
  );
}

function Copy({ label, text }: { label: string; text: string }) {
  const [status, set] = useState('');
  return (
    <>
      <button
        className={action}
        type="button"
        onClick={async () => {
          try {
            await navigator.clipboard.writeText(text);
            set('已复制');
          } catch {
            set('无法自动复制，请手动复制');
          }
        }}
      >
        {label}
      </button>
      {status && <small role="status">{status}</small>}
      {status && status !== '已复制' && (
        <textarea
          readOnly
          aria-label={label}
          className="w-full"
          onFocus={(e) => e.currentTarget.select()}
          value={text}
        />
      )}
    </>
  );
}

function List({ block, onPick, ...sources }: Controls & Sources & { block: ListBlock }) {
  const { kind, title, items } = block;
  const [selected, set] = useState<number[]>([]);
  const toggle = (i: number) =>
    set((prev) => (prev.includes(i) ? prev.filter((x) => x !== i) : [...prev, i]));
  if (kind === 'cards') return <Cards block={block} {...sources} />;
  if (kind === 'mindmap') return <MapView title={title} items={items} {...sources} />;
  return (
    <>
      {items.map(({ text }, i) => {
        const ids = citationNumbers(text);
        const single = ids.length === 1 && sources.citations?.find((c) => c.index === ids[0]);
        return (
          <div key={i} className="border-t border-[var(--anx-outline-variant)] pt-2">
            {kind === 'pick' ? (
              <label className="flex min-h-10 items-start gap-2 py-1">
                <input
                  type="checkbox"
                  className="mt-1 shrink-0"
                  disabled={!onPick}
                  checked={selected.includes(i)}
                  onChange={() => toggle(i)}
                />
                {text}
              </label>
            ) : single ? (
              <button type="button" className="text-left" onClick={() => sources.onCite(single)}>
                {text}
              </button>
            ) : (
              <div>{text}</div>
            )}
            <Links {...sources} text={text} compare={kind === 'compare'} />
          </div>
        );
      })}
      {kind === 'pick' && (
        <button
          className={action}
          type="button"
          disabled={!onPick || !selected.length}
          onClick={() =>
            onPick?.(
              items
                .filter((_, i) => selected.includes(i))
                .map((item) => item.text)
                .join('\n'),
            )
          }
        >
          加入输入框
        </button>
      )}
    </>
  );
}

function Cards({ block, ...sources }: Sources & { block: ListBlock }) {
  const [index, go] = useState(0);
  const [shown, reveal] = useState<number[]>([]);
  const [mastered, mark] = useState<number[]>([]);
  const item = block.items[index];
  const count = block.items.length;
  const toggle = (ids: number[]) => (ids.includes(index) ? ids.filter((n) => n !== index) : [...ids, index]);
  return (
    <>
      <div className="flex flex-wrap justify-between text-xs" aria-live="polite">
        <span>
          {index + 1} / {count}
        </span>
        <span>
          已掌握 {mastered.length}/{count}
        </span>
      </div>
      <div className="font-medium">{item.text}</div>
      <Links {...sources} text={item.text} />
      {shown.includes(index) && (
        <>
          <div className="border-t border-[var(--anx-outline-variant)] pt-2">{item.answer}</div>
          <Links {...sources} text={item.answer!} />
        </>
      )}
      <div className={actions}>
        <button type="button" className={action} onClick={() => reveal(toggle(shown))}>
          {shown.includes(index) ? '隐藏答案' : '显示答案'}
        </button>
        <button
          type="button"
          className={action}
          onClick={() => {
            mark(toggle(mastered));
            if (!mastered.includes(index) && index < count - 1) go(index + 1);
          }}
        >
          {mastered.includes(index) ? '稍后复习' : '已掌握'}
        </button>
        <button type="button" className={action} disabled={!index} onClick={() => go(index - 1)}>
          上一张
        </button>
        <button type="button" className={action} disabled={index + 1 === count} onClick={() => go(index + 1)}>
          下一张
        </button>
      </div>
      <div className={actions}>
        <Copy label="复制 Markdown" text={cardExport(block, false)} />
        <Copy label="复制 Anki CSV" text={cardExport(block, true)} />
      </div>
    </>
  );
}

function MapView({ items, title, ...sources }: Sources & { items: Item[]; title: string }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [collapsed, set] = useState<number[]>([]);
  const [open, show] = useState(false);
  const outline =
    '# ' + title + '\n\n' + items.map((item) => '  '.repeat(item.depth) + '- ' + item.text).join('\n');
  let hidden = Infinity;
  return (
    <>
      {items.map(({ text, depth }, i) => {
        if (depth > hidden) return null;
        const branch = items[i + 1]?.depth > depth;
        const closed = collapsed.includes(i);
        hidden = closed ? depth : Infinity;
        return (
          <div key={i} style={{ paddingInlineStart: depth * 12 }}>
            {branch ? (
              <button
                type="button"
                className="min-h-10 py-1 text-left"
                aria-expanded={!closed}
                onClick={() => set(closed ? collapsed.filter((n) => n !== i) : [...collapsed, i])}
              >
                <span aria-hidden="true">{closed ? '▸ ' : '▾ '}</span>
                {text}
              </button>
            ) : (
              <span>· {text}</span>
            )}
            <Links {...sources} text={text} />
          </div>
        );
      })}
      <div className={actions}>
        <Copy label="复制大纲" text={outline} />
        <button
          type="button"
          className={action}
          onClick={() => {
            show(true);
            dialog.current?.showModal();
          }}
        >
          全屏查看
        </button>
      </div>
      <dialog
        ref={dialog}
        onClose={() => show(false)}
        aria-label="完整思维导图"
        className="m-auto h-dvh max-h-dvh w-screen max-w-full bg-[var(--anx-surface)] p-4 text-[var(--anx-on-surface)]"
      >
        {open && (
          <div className="flex h-full flex-col gap-3">
            <div className="flex flex-wrap items-center gap-2">
              <button type="button" className={action} onClick={() => dialog.current?.close()}>
                关闭导图
              </button>
              <Copy label="复制大纲" text={outline} />
            </div>
            <div className="flex-1 overflow-auto">
              <Tree title={title} items={items} />
            </div>
          </div>
        )}
      </dialog>
    </>
  );
}

// A maximum of 64 nodes and six child levels are accepted by the parser.
function Tree({ title, items }: { title: string; items: Item[] }) {
  const depth = items[0]?.depth;
  return (
    <div className="flex w-max items-center">
      <span className="max-w-60 rounded-lg border bg-[var(--anx-surface-container)] p-3">{title}</span>
      {items.length > 0 && (
        <div className="flex flex-col border-l">
          {items.map((item, i) => {
            if (item.depth !== depth) return null;
            const next = items.findIndex((other, j) => j > i && other.depth === depth);
            return (
              <div key={i} className="flex items-center py-1">
                <span className="w-5 border-t" />
                <Tree title={item.text} items={items.slice(i + 1, next < 0 ? undefined : next)} />
              </div>
            );
          })}
        </div>
      )}
    </div>
  );
}
