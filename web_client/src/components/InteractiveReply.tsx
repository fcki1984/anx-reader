import { Expand, FileText, Minimize2 } from 'lucide-react';
import { ChatFormatContext, defaultFormat } from './chatFormat';
import { useContext, useMemo, useRef, useState } from 'react';
import type { AiChatMessage, AiCitation } from '../api/types';
import { ReadingMarkdown } from './ReadingMarkdown';
import { cardExport, citationIndex, citationNumbers, replyBlocks, type Item, type ListBlock } from './replyBlocks';
import { useTurnBlock, useTurnDisclosure } from './turnBlocks';

type Controls = { onPick?: (text: string) => void; onCite: (citation: AiCitation) => void };
type Sources = { citations: ReturnType<typeof citationIndex>; onCite: Controls['onCite'] };
const action =
  'min-h-10 rounded-full border border-[var(--anx-outline-variant)] px-3 py-2 text-sm enabled:cursor-pointer disabled:opacity-45 enabled:hover:bg-black/5';
const actions = 'mt-2 flex flex-wrap items-center gap-2';

export function InteractiveReply({
  message,
  onPick,
  onCite,
  book,
}: Controls & { message: AiChatMessage; book?: boolean }) {
  const format = useContext(ChatFormatContext) ?? defaultFormat;
  const render = message.role === 'user' ? format.markdownUser : format.markdownAnswer;
  const interactive = render && message.role === 'assistant' && message.id !== 'streaming' && !message.interruption;
  const blocks = useMemo(
    () => replyBlocks(message.content, interactive),
    [interactive, message.content],
  );
  const citations = useMemo(() => citationIndex(message.citations), [message.citations]);
  return blocks.map((block, i) => {
    if (block.kind === 'file') return <FilePreview key={i} name={block.name} text={block.text} book={book} />;
    if (block.kind === 'markdown') return render ? <ReadingMarkdown key={i} text={block.text} book={book} />
      : <div key={i} className="anx-chat-raw">{block.text}</div>;
    if (block.kind === 'text')
      return (
        <div key={i} className="whitespace-pre-wrap">
          {block.text}
        </div>
      );
    return (
      <ReplyList
        key={i + JSON.stringify(block)}
        block={block}
        onPick={onPick}
        onCite={onCite}
        citations={citations}
      />
    );
  });
}

function FilePreview({ name, text, book }: { name: string; text: string; book?: boolean }) {
  const { ref, open, preview, show } = useTurnDisclosure(true);
  const [expanded, expand] = useState(false);
  const full = expanded || preview;
  return <div ref={ref} className="anx-reply-file" data-turn-folded={!open || !full || undefined}>
    <div className="anx-file-heading">
      <button type="button" title={name} onClick={() => show(!open)} aria-expanded={open}>
        <FileText size={16} /><span>{name}</span>
      </button>
      <button type="button" aria-label={full && open ? '缩小预览' : '展开文件预览'} aria-expanded={full && open}
        onClick={() => { expand(!open || !full); show(true); }}>
        {full && open ? <Minimize2 size={16} /> : <Expand size={16} />}
      </button>
    </div>
    <div className="anx-file-preview" hidden={!open} data-turn-findable="" data-expanded={full} tabIndex={0}>
      <ReadingMarkdown text={text} book={book} preview />
    </div>
  </div>;
}

type Preview = Pick<ReturnType<typeof useTurnBlock>, 'preview' | 'clear'>;

function ReplyList({ block, ...props }: Controls & Sources & { block: ListBlock }) {
  const { ref, preview, clear } = useTurnBlock(block);
  return (
    <section
      ref={ref}
      aria-label={block.title}
      data-reply={block.kind}
      className="my-3 min-w-0 space-y-2 whitespace-normal rounded-xl border border-[var(--anx-outline-variant)] p-3 [overflow-wrap:anywhere]"
    >
      <h4 data-turn-part="title" className="font-semibold">
        {block.title}
      </h4>
      <List block={block} preview={preview} clear={clear} {...props} />
    </section>
  );
}

function Links({ text, citations, onCite, compare }: Sources & { text: string; compare?: boolean }) {
  const ids = citationNumbers(text);
  if (!ids.length) return compare ? <small className="opacity-75">未标注出处</small> : null;
  return (
    <div className="flex flex-wrap gap-2">
      {ids.map((id) => {
        const source = citations.get(id);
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

function List({
  block,
  onPick,
  preview,
  clear,
  ...sources
}: Controls & Sources & Preview & { block: ListBlock }) {
  const { kind, title, items } = block;
  const [selected, set] = useState<number[]>([]);
  const toggle = (i: number) =>
    set((prev) => (prev.includes(i) ? prev.filter((x) => x !== i) : [...prev, i]));
  if (kind === 'cards') return <Cards block={block} preview={preview} clear={clear} {...sources} />;
  if (kind === 'mindmap')
    return <MapView title={title} items={items} preview={preview} clear={clear} {...sources} />;
  return (
    <>
      {items.map(({ text }, i) => {
        const ids = citationNumbers(text);
        const single = ids.length === 1 && sources.citations.get(ids[0]);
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
                <span data-turn-part={i}>{text}</span>
              </label>
            ) : single ? (
              <button
                type="button"
                data-turn-part={i}
                className="text-left"
                onClick={() => sources.onCite(single)}
              >
                {text}
              </button>
            ) : (
              <div data-turn-part={i}>{text}</div>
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

function Cards({ block, preview, clear, ...sources }: Sources & Preview & { block: ListBlock }) {
  const [chosen, choose] = useState(0);
  const index = preview?.index ?? chosen;
  const go = (next: number) => {
    clear();
    choose(next);
  };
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
      <div data-turn-part={index} className="font-medium">
        {item.text}
      </div>
      <Links {...sources} text={item.text} />
      {preview?.answer && !shown.includes(index) && (
        <p role="status" className="text-sm text-[var(--anx-primary)]">
          关键词在这张卡片的答案中。
        </p>
      )}
      {shown.includes(index) && (
        <>
          <div
            data-turn-part={'answer-' + index}
            className="border-t border-[var(--anx-outline-variant)] pt-2"
          >
            {item.answer}
          </div>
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

function MapView({
  items,
  title,
  preview,
  clear,
  ...sources
}: Sources & Preview & { items: Item[]; title: string }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [collapsed, set] = useState<number[]>([]);
  const [open, show] = useState(false);
  const outline =
    '# ' + title + '\n\n' + items.map((item) => '  '.repeat(item.depth) + '- ' + item.text).join('\n');
  // Temporarily open only the ancestors of the result. A deliberate click
  // then operates on what the reader is actually seeing.
  const closedNodes = new Set(collapsed);
  if (preview != null) {
    let depth = items[preview.index].depth;
    for (let i = preview.index - 1; depth && i >= 0; i--) {
      if (items[i].depth >= depth) continue;
      closedNodes.delete(i);
      depth = items[i].depth;
    }
  }
  let hidden = Infinity;
  return (
    <>
      {items.map(({ text, depth }, i) => {
        if (depth > hidden) return null;
        const branch = items[i + 1]?.depth > depth;
        const closed = closedNodes.has(i);
        hidden = closed ? depth : Infinity;
        return (
          <div key={i} style={{ paddingInlineStart: 'min(' + depth * 12 + 'px, 40%)' }}>
            {branch ? (
              <button
                type="button"
                className="min-h-10 py-1 text-left"
                aria-expanded={!closed}
                onClick={() => {
                  clear();
                  if (closed) closedNodes.delete(i);
                  else closedNodes.add(i);
                  set([...closedNodes]);
                }}
              >
                <span aria-hidden="true">{closed ? '▸ ' : '▾ '}</span>
                <span data-turn-part={i}>{text}</span>
              </button>
            ) : (
              <span>
                · <span data-turn-part={i}>{text}</span>
              </span>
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

// Fold the preorder outline once. A large flat map must not scan and copy
// the remaining list for every sibling.
type MapNode = { title: string; children: MapNode[] };

function Tree({ title, items }: { title: string; items: Item[] }) {
  const root: MapNode = { title, children: [] };
  const parents = [root];
  for (const item of items) {
    const node: MapNode = { title: item.text, children: [] };
    parents[item.depth].children.push(node);
    parents[item.depth + 1] = node;
  }
  return <Branch node={root} />;
}

function Branch({ node }: { node: MapNode }) {
  return (
    <div className="flex w-max items-center">
      <span className="max-w-60 rounded-lg border bg-[var(--anx-surface-container)] p-3">{node.title}</span>
      {node.children.length > 0 && (
        <div className="flex flex-col border-l">
          {node.children.map((child, i) => (
            <div key={i} className="flex items-center py-1">
              <span className="w-5 border-t" />
              <Branch node={child} />
            </div>
          ))}
        </div>
      )}
    </div>
  );
}
