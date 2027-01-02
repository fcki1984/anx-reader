import { ChatFormatContext } from './chatFormat';
import { useChatDisplay } from './ChatDisplay';
import { ReadingMarkdown } from './ReadingMarkdown';
import { cloudState } from '../api/cloudState';
import type { ChatParts, DraftReference as Reference } from '../api/chatDraftParts';
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Eye, Pin, Quote, X } from 'lucide-react';
import { api, libraryStorageKey } from '../api/client';
import { storageWarning } from '../api/readingOutbox';
import type { AiChatMessage, AiSession, CloudBook, CloudNote } from '../api/types';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import { stagedPassages } from '../reader/noteReference';
import { digest } from '../reader/useEpubStyle';
import { usePendingThoughts } from '../reader/usePendingThoughts';

// Match ChatCitation.block in the native client. Every quoted line (including
// an empty one) is indented so embedded paragraphs cannot become instructions.
export function referenceBlock({ label, text }: Reference) {
  return '> 【' + label.replace(/[\r\n]+/g, ' ') + '】\n> ' + text.trim().replace(/\r\n?|\n/g, '\n> ');
}

export function parseReferences(content: string): Reference[] {
  const result: Reference[] = [];
  if (!content.startsWith('> 【')) return result;
  for (const part of content.split('\n\n')) {
    const [label, ...lines] = part.split('\n');
    if (
      !label.startsWith('> 【') ||
      !label.endsWith('】') ||
      !lines.length ||
      !lines.every((line) => line.startsWith('> '))
    )
      break;
    result.push({ label: label.slice(3, -1), text: lines.map((line) => line.slice(2)).join('\n') });
  }
  return result;
}

function unique(items: Reference[]) {
  return [...new Map(items.map((item) => [referenceBlock(item), item])).values()];
}

export function noteReferences(books: CloudBook[], notes: CloudNote[], thoughts: boolean) {
  const names = new Map(books.filter((book) => !book.isDeleted).map((book) => [book.bookKey, book.title]));
  return unique(
    notes.flatMap((note) => {
      const title = names.get(note.bookKey);
      const text = thoughts ? note.readerNote : note.content;
      if (
        !title ||
        !text?.trim() ||
        note.isDeleted ||
        note.type === 'bookmark' ||
        (thoughts && note.isAiThought)
      )
        return [];
      return [{ label: [title, note.chapter].filter(Boolean).join(' · '), text }];
    }),
  );
}

export function chatReferences(books: CloudBook[], sessions: AiSession[]) {
  const names = new Map(books.map((book) => [book.bookKey, book.title]));
  const results: Reference[] = [];
  for (const session of sessions) {
    const label = [names.get(session.bookKey ?? ''), session.customTitle || session.title || '会话']
      .filter(Boolean)
      .join(' · ');
    // Follow the actual parent, never pair an answer with its branch sibling.
    // The server exposes only public answer text. Never hydrate images here.
    for (let i = session.messages.length - 1; i > 0; i--) {
      const answer = session.messages[i];
      const index = answer.parent ?? i - 1;
      const question = session.messages[index];
      if (
        answer.internal ||
        answer.role !== 'assistant' ||
        !answer.content.trim() ||
        index >= i ||
        question?.role !== 'user' ||
        question.internal ||
        question.upload ||
        question.images?.length ||
        question.missingImage
      )
        continue;
      results.push({ label, text: question.content.trim() + '\n\n' + answer.content.trim() });
    }
  }
  return unique(results);
}

const pinKey = (session: string) => libraryStorageKey('localChatPins.' + session);
function readPins(key: string) {
  try {
    const value = JSON.parse(cloudState.getItem(key) ?? '[]');
    return new Set<string>(Array.isArray(value) ? value.filter((id) => typeof id === 'string') : []);
  } catch {
    return new Set<string>();
  }
}

export function useChatReferences(
  session: string,
  book: string,
  branch: AiChatMessage[],
  parts: ChatParts,
  tip?: number,
  reset = 0,
) {
  const scope = libraryStorageKey(JSON.stringify(['references', session, book, tip, reset, parts.key]));
  // Scope identity changes even on A → B → A. A digest that finishes late
  // cannot replace a newer selection or bring back a removed excerpt.
  const ticket = useMemo(() => ({ current: 0, active: true }), [scope]);
  const turn = ticket.current;
  useLayoutEffect(() => {
    ticket.active = true;
    return () => {
      ticket.active = false;
    };
  }, [ticket]);
  const items = parts.value.references ?? [];
  const [, setRefresh] = useState(0);
  const [resolved, setResolved] = useState<{ source: string; items: Reference[] }>();
  const key = pinKey(session);
  const pins = session ? readPins(key) : new Set<string>();
  const candidates = pins.size
    ? unique(branch.flatMap((m) => (m.role === 'user' ? parseReferences(m.content) : [])))
    : [];
  const source = JSON.stringify([scope, [...pins], candidates]);
  const saved = resolved?.source === source ? resolved.items : [];
  useEffect(() => {
    if (!candidates.length || !crypto.subtle) return;
    let active = true;
    Promise.all(candidates.map(async (item) => ({ ...item, pin: await digest(referenceBlock(item)) })))
      .then((items) => {
        if (active) setResolved({ source, items: items.filter((item) => pins.has(item.pin)) });
      })
      .catch(storageWarning);
    return () => {
      active = false;
    };
  }, [source]);
  useEffect(() => {
    function changed(e: Event) {
      if ((e as CustomEvent<string[]>).detail.includes(key)) setRefresh((n) => n + 1);
    }
    window.addEventListener('anx:cloud-state', changed);
    return () => window.removeEventListener('anx:cloud-state', changed);
  }, [key]);
  function updatePins(id: string, add: string[], remove?: string) {
    if (!id || (!add.length && !remove) || pinKey(session) !== key) return;
    const target = pinKey(id);
    const values = readPins(target);
    for (const pin of add) values.add(pin);
    if (remove) values.delete(remove);
    try {
      if (values.size) cloudState.setItem(target, JSON.stringify([...values]));
      else cloudState.removeItem(target);
      setRefresh((n) => n + 1);
    } catch {
      storageWarning();
    }
  }
  const choose = (items: Reference[]) => {
    if (!ticket.active || turn !== ticket.current) return;
    ticket.current++;
    parts.update({ references: items });
  };
  return {
    scope,
    book,
    items,
    saved,
    choose,
    hasItems: !!items.length,
    pinIds: pins.size ? [...pins] : undefined,
    question(raw: string) {
      if (raw.trim()) return raw;
      if (items.length) return '请结合引用的内容谈谈你的看法。';
      return parts.value.image ? '已附图片' : '';
    },
    attach: (raw: string) => [...items.map(referenceBlock), raw].join('\n\n'),
    committed(id: string) {
      updatePins(
        id,
        items.flatMap((item) => (item.pin ? [item.pin] : [])),
      );
      if (ticket.active && turn === ticket.current) ticket.current++;
    },
    unpin: (pin: string) => updatePins(session, [], pin),
  };
}
type References = ReturnType<typeof useChatReferences>;

function Preview({ item, close }: { item: Reference; close: () => void }) {
  const { values } = useChatDisplay();
  return (
    <ReferenceDialog title="引用预览" onClose={close}>
      <div className="min-h-0 overflow-auto overscroll-contain [overflow-wrap:anywhere]">
        <strong>{item.label}</strong>
        <div className="anx-reference-body" style={{ fontSize: values.font }}>
          <ChatFormatContext.Provider value={values}>
            <ReadingMarkdown text={item.text} preview />
          </ChatFormatContext.Provider>
        </div>
      </div>
    </ReferenceDialog>
  );
}

export function ChatReferences({
  refs,
  disabled,
  add,
  attachments,
}: {
  refs: References;
  attachments?: React.ReactNode;
  disabled: boolean;
  add?: (picker: React.ReactNode, attached: boolean) => React.ReactNode;
}) {
  const [picker, setPicker] = useState<string>();
  const [excerpt, setExcerpt] = useState('');
  useEffect(() => {
    function update() {
      const selection = document.getSelection();
      const answer = selection?.anchorNode?.parentElement?.closest('[data-chat-answer]');
      setExcerpt(
        selection && answer && answer.contains(selection.focusNode) ? selection.toString().trim() : '',
      );
    }
    document.addEventListener('selectionchange', update);
    return () => document.removeEventListener('selectionchange', update);
  }, []);
  const [preview, setPreview] = useState<Reference>();
  const pickerButton = (
    <button
      type="button"
      className="flex shrink-0 items-center gap-1 py-1.5 text-[var(--anx-primary)]"
      disabled={disabled}
      onClick={(event) => {
        event.currentTarget.closest('details')?.removeAttribute('open');
        setPicker(refs.scope);
      }}
    >
      <Quote size={15} />
      添加引用
    </button>
  );
  return (
    <>
      {add ? add(pickerButton, !!(refs.saved.length || refs.items.length)) : pickerButton}
      <div className="anx-composer-references" role="group" aria-label="本轮材料">
        {attachments}
        {excerpt && (
          <button
            type="button"
            disabled={disabled}
            className="min-h-8 max-w-full text-[var(--anx-primary)]"
            onMouseDown={(e) => e.preventDefault()}
            onClick={() => {
              const item = { label: '会话', text: excerpt };
              if (![...refs.saved, ...refs.items].some((x) => referenceBlock(x) === referenceBlock(item))) {
                refs.choose([...refs.items, item]);
              }
              document.getSelection()?.removeAllRanges();
            }}
          >
            引用选中文字
          </button>
        )}
        {[...refs.saved, ...refs.items].map((item) => {
          const saved = refs.saved.includes(item);
          return (
            <div
              key={referenceBlock(item)}
              className="anx-composer-reference"
            >
              <button
                type="button"
                className="flex min-w-0 items-center gap-1"
                title={item.label}
                onClick={() => setPreview(item)}
              >
                {item.pin && <Pin size={14} className="shrink-0" />}
                <span className="max-w-36 truncate">{item.label}</span>
              </button>
              <button
                type="button"
                className="grid size-8 shrink-0 place-items-center"
                aria-label={saved ? '取消固定' : '移除引用'}
                disabled={disabled}
                onClick={() =>
                  saved ? refs.unpin(item.pin!) : refs.choose(refs.items.filter((x) => x !== item))
                }
              >
                <X size={14} />
              </button>
            </div>
          );
        })}
      </div>
      {picker === refs.scope && !disabled && <Picker refs={refs} close={() => setPicker(undefined)} />}
      {preview && <Preview item={preview} close={() => setPreview(undefined)} />}
    </>
  );
}

function Picker({ refs, close }: { refs: References; close: () => void }) {
  const open = useRef(false);
  useLayoutEffect(() => {
    open.current = true;
    return () => {
      open.current = false;
    };
  }, []);
  const [tab, setTab] = useState(0);
  const [query, setQuery] = useState('');
  const [preview, setPreview] = useState<Reference>();
  const [staged, setStaged] = useState(() => [...stagedPassages()]);
  const [selection, select] = useState(() => new Map(refs.items.map((item) => [referenceBlock(item), item])));
  const [pins, setPins] = useState(() => new Set(refs.items.filter((item) => item.pin).map(referenceBlock)));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');
  const books = useQuery({ queryKey: ['books', 'lookup'], queryFn: () => api.listBooks(), enabled: !!tab });
  const all = useQuery({
    queryKey: ['notes', 'all'],
    queryFn: () => api.listAllNotes(),
    enabled: tab === 1 || tab === 2,
  });
  const chats = useQuery({
    queryKey: ['aiSessions'],
    queryFn: () => api.listAiSessions({ archived: true }),
    enabled: tab === 3,
  });
  const notes = usePendingThoughts(all.data?.notes ?? []);
  const available = books.data?.books ?? [];
  const items =
    tab === 0
      ? staged.map((p) => ({
          label: [p.bookTitle, p.chapter].filter(Boolean).join(' · '),
          text: p.content,
          passage: p,
        }))
      : tab === 3
        ? chatReferences(available, chats.data?.sessions ?? [])
        : noteReferences(available, notes, tab === 2);
  const locked = new Set(refs.saved.map(referenceBlock));
  const rows = items.filter((item) =>
    (item.label + ' ' + item.text).toLowerCase().includes(query.trim().toLowerCase()),
  );
  const data = tab === 3 ? chats : all;
  function toggle(item: Reference) {
    const key = referenceBlock(item);
    const next = new Map(selection);
    if (next.has(key)) {
      next.delete(key);
      const remaining = new Set(pins);
      remaining.delete(key);
      setPins(remaining);
    } else next.set(key, item);
    select(next);
  }
  async function apply() {
    setBusy(true);
    try {
      const next = await Promise.all(
        [...selection].map(async ([block, item]) => ({
          ...item,
          pin: pins.has(block) ? await digest(block) : undefined,
        })),
      );
      if (!open.current) return;
      refs.choose(next);
      close();
    } catch {
      setBusy(false);
      setError('无法固定引用，请取消固定后重试。');
    }
  }
  return (
    <ReferenceDialog title="添加引用" onClose={close}>
      <p>勾选要发给模型的内容。选中的文字会随会话保存。</p>
      <input
        className="my-2 rounded-xl border p-2"
        placeholder="查找书名、章节或内容"
        value={query}
        onChange={(e) => setQuery(e.target.value)}
      />
      <div className="flex shrink-0 gap-1 overflow-x-auto">
        {['暂存出处', '原文标注', '我的想法', '会话'].map((name, i) => (
          <button
            type="button"
            key={name}
            aria-pressed={tab === i}
            className="shrink-0 rounded-lg px-2 py-2 aria-pressed:bg-[var(--anx-primary-container)]"
            onClick={() => setTab(i)}
          >
            {name}
          </button>
        ))}
      </div>
      <div className="my-2 min-h-0 overflow-auto">
        {rows.map((item, index) => {
          const key = referenceBlock(item);
          return (
            <div key={index} className="flex items-center gap-2 border-b py-2">
              <label className="flex min-w-0 flex-1 items-center gap-2">
                <input
                  type="checkbox"
                  checked={locked.has(key) || selection.has(key)}
                  disabled={busy || locked.has(key)}
                  onChange={() => toggle(item)}
                />
                <span className="min-w-0">
                  <span className="line-clamp-3 [overflow-wrap:anywhere]">{item.text}</span>
                  <small>{locked.has(key) ? '已固定到本会话' : item.label}</small>
                </span>
              </label>
              <button type="button" aria-label="查看内容" className="p-2" onClick={() => setPreview(item)}>
                <Eye size={16} />
              </button>
              {'passage' in item && (
                <button
                  type="button"
                  aria-label="移出暂存出处"
                  className="p-2"
                  onClick={() => {
                    const list = stagedPassages(),
                      pos = list.findIndex((p) => p === item.passage);
                    if (pos >= 0) list.splice(pos, 1);
                    setStaged([...list]);
                    if (selection.has(key)) toggle(item);
                  }}
                >
                  <X size={16} />
                </button>
              )}
            </div>
          );
        })}
        {tab !== 0 && (books.isError || data.isError) ? (
          <p role="alert">暂时无法读取引用来源。</p>
        ) : tab !== 0 && (books.isLoading || data.isLoading) ? (
          '正在查找…'
        ) : (
          !rows.length && '未找到可引用的文字'
        )}
      </div>
      {selection.size > 0 && (
        <label className="my-2">
          <input
            type="checkbox"
            disabled={!crypto.subtle || busy}
            checked={pins.size === selection.size}
            onChange={(e) => setPins(new Set(e.target.checked ? selection.keys() : []))}
          />{' '}
          固定在本会话
          <small className="block">
            {crypto.subtle
              ? '在此会话中固定引用，压缩后仍保留原文。随时可取消固定。'
              : '固定引用需要 HTTPS 或本机地址。'}
          </small>
        </label>
      )}
      {error && <p role="alert">{error}</p>}
      <button
        type="button"
        disabled={busy}
        className="self-end rounded-xl bg-[var(--anx-primary)] px-4 py-2 text-[var(--anx-on-primary)]"
        onClick={() => void apply()}
      >
        确认 · {selection.size}
      </button>
      {preview && <Preview item={preview} close={() => setPreview(undefined)} />}
    </ReferenceDialog>
  );
}
