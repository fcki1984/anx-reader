import { sessionsRemoved } from '../api/sessionChoice';
import { memoryEvent, memorySettings } from '../api/personalMemory';
import { cloudState } from '../api/cloudState';
import { useMemo, useState, useSyncExternalStore, type ReactNode, type SetStateAction } from 'react';
import { libraryStorageKey } from '../api/client';
import type { TurnOptions } from './ReadingTools';

// A new choice starts a separate search trail, even after reselecting
// the same agent. getRandomValues is available on plain LAN HTTP as well.
export const freshTrail = () =>
  Array.from(crypto.getRandomValues(new Uint8Array(16)), (byte) => byte.toString(16).padStart(2, '0')).join(
    '',
  );

type Scope = 'book' | 'location' | 'epub';
export type Grant = [string, string, Scope?, string?];
export const lookupTools: Grant[] = [
  ['calculator', '计算器', undefined, '计算四则运算、括号和乘方。'],
  ['current_time', '当前时间', undefined, '提供本机日期、时间和时区偏移。'],
  ['bookshelf_lookup', '查看书架', undefined, '按书名、作者、文件夹或书柜找书，查看柜内文件夹、空柜和未分柜的书。'],
  ['reading_history', '阅读历史', undefined, '按书和日期查询，也可统计全库阅读情况。'],
  ['tags_list', '标签列表', undefined, '列出标签字典。'],
  ['books_tags_list', '书籍的标签', undefined, '按书籍标识查询已分配的标签。'],
  ['search_chat_metadata', '对话标题和标签', undefined, '只查会话信息，不读取消息正文。'],
  ['search_chat_messages', '对话正文', undefined,
    '可浏览和检索归档对话、历史分支和各版回答。命中的可见提问和回答正文会发给模型。关联书籍时仅查本书对话。'],
  ['current_reading_metadata', '本书信息和进度', 'book'],
  ['current_book_toc', '本书可读章节', 'book', '提供目录，不包含正文。'],
  [
    'current_chapter_content',
    '当前位置的章节或页',
    'location',
    '读取当前位置的文字。需要核对 PDF 原图时，在「＋」中选择本页。只有这次提问会附上原图。',
  ],
  [
    'chapter_content_by_href',
    '读取指定章节或页',
    'book',
    '按目录读取章节或按页码读取 PDF 文字。需要核对原图时，在「＋」中选择 PDF 页码。',
  ],
  ['list_chapter_rules', '分章规则名称', 'epub'],
  ['list_cleanup_rules', '本书替换规则', 'epub'],
];
export const proposalTools: Grant[] = [
  ['manage_chats', '整理对话', undefined, '改标题、标签或归档，不改消息内容。'],
  ['bookshelf_organize', '整理书架', undefined, '新建书柜和柜内文件夹，把书放进一个或多个书柜。也能单独整理普通文件夹。确认后生效。'],
  ['apply_book_tags', '调整标签'],
  ['create_book_note', '写笔记', undefined, '根据提供的书摘拟写笔记。'],
  ['companion_catalog', '编辑自定义角色或技能', undefined, '可提议新建、修改或删除，内置项目只读。'],
  ['personal_memory', '管理个人记忆', undefined, '允许 AI 提议新增、编辑、合并或忘记记忆，由你确认。是否附带记忆由记忆库设置决定。'],
  ['chapter_rule', '编辑分章规则', 'epub', '只保存规则，应用目录另行确认。'],
  ['cleanup_rule', '编辑本书替换规则', 'epub'],
];
export const otherTools: Grant[] = [
  ['render_visualization', '交互展示'],
  ['search_book', '书内搜索', undefined, '按问题查找范围内的正文，自动使用已有索引。'],
  [
    'search_notes',
    '搜索笔记',
    undefined,
    '可查范围内的标注、书签和想法（含 AI 消息），命中内容会发送给对话模型。不包括独立 AI 会话和个人记忆。',
  ],
  ['load_reading_skill', '阅读技能', undefined, '按任务加载方法，不会增加其他权限。'],
  ['search_web', '联网搜索', undefined, '在对话中点地球可单独开关。搜索词会发送给已配置的联网搜索服务。'],
];
const catalog = [...lookupTools, ...proposalTools, ...otherTools];

const byId = new Map(catalog.map((tool) => [tool[0], tool]));
const groups: [title: string, ids: string[], foldDefaults?: boolean][] = [
  ['本书信息与目录', ['current_reading_metadata', 'current_book_toc']],
  ['读取章节或页', ['current_chapter_content', 'chapter_content_by_href']],
  ['书架与阅读历史', ['bookshelf_lookup', 'bookshelf_organize', 'reading_history']],
  ['查询与调整标签', ['tags_list', 'books_tags_list', 'apply_book_tags']],
  ['分章规则', ['list_chapter_rules', 'chapter_rule']],
  ['替换规则', ['list_cleanup_rules', 'cleanup_rule']],
  ['对话管理', ['search_chat_metadata', 'search_chat_messages', 'manage_chats']],
  ['角色、技能与记忆', ['companion_catalog', 'personal_memory']],
  ['时间与计算器', ['current_time', 'calculator'], true],
];

export function ToolLabel({ tool }: { tool: Grant }) {
  return (
    <span>
      {tool[1]}
      {proposalTools.includes(tool) && (
        <small className="ml-1 inline-block rounded bg-[var(--anx-primary-container)] px-1 text-[var(--anx-on-primary-container)]">
          需确认
        </small>
      )}
    </span>
  );
}

// Skills and web access keep their own menus. Group headings never grant permissions.
export function ToolGroups({
  render,
  conversation,
}: {
  render: (tool: Grant) => ReactNode;
  conversation?: { search: ReactNode; notes: ReactNode; grants: string[] };
}) {
  const field = (id: string) => render(byId.get(id)!);
  const section = 'min-w-0 border-t border-[var(--anx-outline-variant)] pt-1';
  return (
    <>
      <small className="block">
        读取与修改分开授权。标有「需确认」的操作会先展示方案，由你决定是否执行。
      </small>
      <section className={section}>
        <h4 className="py-1 font-semibold">搜索</h4>
        <div className="grid min-w-0 gap-2">
          {conversation ? (
            conversation.search
          ) : (
            <>
              {field('search_book')}
              {field('search_web')}
            </>
          )}
        </div>
      </section>
      <section className={section}>
        <h4 className="py-1 font-semibold">笔记</h4>
        {conversation ? conversation.notes : field('search_notes')}
        {field('create_book_note')}
      </section>
      <div className={section}>{field('render_visualization')}</div>
      {groups.map(([title, ids, foldDefaults]) => {
        if (!conversation && !foldDefaults) {
          return (
            <section key={title} className={section}>
              <h4 className="py-1 font-semibold">{title}</h4>
              {ids.map(field)}
            </section>
          );
        }
        const selected = ids.filter((id) => conversation?.grants.includes(id)).length;
        return (
          <details key={title} className={section}>
            <summary className="min-h-9 cursor-pointer py-2 font-semibold">
              <span>{title}</span>
              {selected > 0 && (
                <small className="ml-2 font-normal text-[var(--anx-primary)]">已选 {selected} 项</small>
              )}
            </summary>
            {ids.map(field)}
          </details>
        );
      })}
    </>
  );
}

const thoughtTools = [
  ['search_book', '书内搜索', 'searchBook'],
  ['search_notes', '搜索笔记', 'searchNotes'],
  ['load_reading_skill', '阅读技能', 'useSkills'],
] as const;
const thoughtKey = (id: string) => 'thought_' + id;
const toolIds = [...catalog.map(([id]) => id), 'allOff', ...thoughtTools.map(([id]) => thoughtKey(id))];
const special = ['load_reading_skill', 'search_book', 'search_notes', 'search_web'];
const defaultsKey = () => libraryStorageKey('tool-defaults-v1');
const chatKey = (id: string) => libraryStorageKey('chat-tools-v1.' + id);
const changed = 'anx:tools-changed';
function subscribe(notify: () => void) {
  window.addEventListener('anx:cloud-state', notify);
  window.addEventListener(changed, notify);
  window.addEventListener(memoryEvent, notify);
  window.addEventListener(sessionsRemoved, notify);
  return () => {
    window.removeEventListener('anx:cloud-state', notify);
    window.removeEventListener(changed, notify);
    window.removeEventListener(memoryEvent, notify);
    window.removeEventListener(sessionsRemoved, notify);
  };
}
type Choices = Record<string, boolean>;
function snapshot(key: string) {
  try {
    return cloudState.getItem(key) ?? '{}';
  } catch {
    return '';
  }
}
// Only consent changes invalidate a pending question. Extraction preferences
// are resolved independently after the cloud state has finished flushing.
function memoryGrant() {
  const { enabled, attachAll, scope } = memorySettings();
  return JSON.stringify([enabled === true, attachAll === true, scope]);
}
function parse(value: string): Choices {
  try {
    const raw = JSON.parse(value);
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return { allOff: true };
    return Object.fromEntries(
      toolIds.filter((id) => typeof raw[id] === 'boolean').map((id) => [id, raw[id]]),
    );
  } catch {
    // Unreadable restrictions must never turn on an inherited permission.
    return { allOff: true };
  }
}
// Keep only settings that apply to future turns of this conversation.
// Selected material and search trails are never part of these defaults.
const selections = ['webSearch', 'skillIds'] as const;
type Selection = Pick<TurnOptions, (typeof selections)[number]>;
function selection(raw: string): Selection {
  try {
    const data = JSON.parse(raw);
    return Object.fromEntries(
      selections.flatMap((id) => {
        const value = data?.[id];
        const valid =
          id === 'skillIds'
            ? Array.isArray(value) && value.every((skill) => typeof skill === 'string')
            : typeof value === 'string' && value.length > 0;
        return valid ? [[id, value]] : [];
      }),
    );
  } catch {
    return {};
  }
}
function changedSelections(a: Selection, b: Selection) {
  const keys: string[] = [];
  if (a.webSearch !== b.webSearch) keys.push('search_web');
  if (JSON.stringify(a.skillIds) !== JSON.stringify(b.skillIds)) keys.push('load_reading_skill');
  return keys;
}
// Revoking then restoring a tool must still invalidate a pending request.
function stamps(raw: string): Record<string, string> {
  try {
    const values = JSON.parse(raw)?.changes;
    return Object.fromEntries(
      toolIds.filter((id) => typeof values?.[id] === 'string').map((id) => [id, values[id]]),
    );
  } catch {
    return {};
  }
}
function persist(key: string, value: Choices, settings: Selection = {}) {
  const raw = snapshot(key);
  const before = parse(raw);
  const changes = stamps(raw);
  const stamp = Date.now() + '-' + Math.random();
  for (const id of toolIds) if (before[id] !== value[id]) changes[id] = stamp;
  for (const id of changedSelections(selection(raw), settings)) changes[id] = stamp;
  // Keep the older client's saved preferences intact. They no longer
  // select a route or an index and must never enter a new request.
  let previous: Record<string, unknown> = {};
  try {
    const data = JSON.parse(raw);
    previous = Object.fromEntries(
      ['webAgent', 'bookAgent', 'semanticModel']
        .filter((id) => typeof data?.[id] === 'string')
        .map((id) => [id, data[id]]),
    );
    // Preserve a legacy refusal when unrelated tool permissions change.
    if (data?.memoryAgent === 'off') previous.memoryAgent = 'off';
  } catch {
    /* Invalid settings remain blocked until explicitly reset. */
  }
  const next = JSON.stringify({
    ...previous,
    ...value,
    ...settings,
    ...(Object.keys(changes).length ? { changes } : {}),
  });
  if (next === '{}') cloudState.removeItem(key);
  else cloudState.setItem(key, next);
  window.dispatchEvent(new Event(changed));
  return next;
}
export function ThoughtDefaults() {
  const key = defaultsKey();
  const raw = useSyncExternalStore(subscribe, () => snapshot(key));
  const defaults = parse(raw);
  const [problem, setProblem] = useState('');
  return (
    <section className="anx-panel space-y-3 p-4 text-sm">
      <h3 className="font-semibold">想法与批注 @AI · 当前云库</h3>
      <p>仅在邀请 AI 时启用。书内搜索和搜索笔记只查本书，结果会发给对话模型。本次调整不改常用设置。</p>
      {thoughtTools.map(([id, label]) => {
        const blocked = defaults.allOff || defaults[id] === false;
        return (
          <label key={id} className="flex min-h-9 items-center gap-2">
            <input
              type="checkbox"
              checked={!blocked && !!defaults[thoughtKey(id)]}
              disabled={blocked}
              onChange={(e) => {
                try {
                  if (snapshot(key) !== raw) throw Error();
                  persist(key, { ...defaults, [thoughtKey(id)]: e.target.checked });
                  setProblem('');
                } catch {
                  setProblem('未保存，请重新连接云库后核对。');
                }
              }}
            />
            {label}{blocked && '（云库已禁用）'}
          </label>
        );
      })}
      <p>云库禁用的权限在这里也不可用。记忆沿用记忆库中的开关。</p>
      {problem && <p role="alert">{problem}</p>}
    </section>
  );
}

export function ThoughtTools({ permissions, disabled }: { permissions: ToolPermissions; disabled: boolean }) {
  const { options, blocked, change } = permissions;
  return (
    <fieldset disabled={disabled} className="flex flex-wrap items-center gap-x-3 text-xs" aria-label="本次调整">
      <span>仅本次</span>
      {thoughtTools.map(([id, label, name]) => (
        <label key={id} className="flex min-h-8 items-center gap-1">
          <input
            type="checkbox"
            aria-label={label}
            checked={!!options[name]}
            disabled={blocked(id)}
            onChange={(e) => change({ ...options, [name]: e.target.checked })}
          />
          {label}{blocked(id) && '（已禁用）'}
        </label>
      ))}
    </fieldset>
  );
}

export function ToolDefaults({ skills = false }: { skills?: boolean } = {}) {
  const key = defaultsKey();
  const source = useSyncExternalStore(subscribe, () => snapshot(key));
  const defaults = parse(source);
  const [problem, setProblem] = useState('');
  const save = (next: Choices) => {
    try {
      if (snapshot(key) !== source) throw Error();
      persist(key, next);
      setProblem('');
    } catch {
      setProblem('未保存，请重新连接云库后核对。');
    }
  };
  const field = (tool: Grant) => {
    const [id, name, , hint] = tool;
    return (
      <label key={id} className="my-2 flex flex-wrap items-center justify-between gap-1">
        <ToolLabel tool={tool} />
        <select
          aria-label={name + '默认权限'}
          className="min-h-9 max-w-full rounded border p-1"
          value={defaults[id] === undefined ? 'ask' : defaults[id] ? 'on' : 'off'}
          onChange={(e) => {
            const next = { ...defaults };
            if (e.target.value === 'ask') delete next[id];
            else next[id] = e.target.value === 'on';
            save(next);
          }}
        >
          <option value="ask">{id === 'search_web' || id === 'search_chat_messages' ? '默认关闭' : '按对话选择'}</option>
          <option value="on">默认开启</option>
          <option value="off">禁用</option>
        </select>
        {hint && <small className="w-full opacity-75">{hint}</small>}
      </label>
    );
  };
  return (
    <div className="space-y-3 text-sm">
      <h3 className="font-semibold">{skills ? '按需调用技能' : '工具默认权限'} · 当前云库</h3>
      <p>「默认开启」适用于跟随设置的对话。「禁用」会阻止所有对话使用该项，保留各对话原来的选择。</p>
      <p>工具查询结果会发给对话模型。记忆统一在记忆库设置。</p>
      {defaults.allOff && <p role="alert">无法读取工具权限，已停用。请刷新云库后核对。</p>}
      {skills ? field(byId.get('load_reading_skill')!) : <ToolGroups render={field} />}
      {!skills && (
        <button
          type="button"
          className="rounded-lg border px-3 py-1"
          onClick={() => {
            const blocked = catalog
              .filter(([id]) => id !== 'load_reading_skill' && defaults[id] === false)
              .map(([, name]) => name);
            if (
              window.confirm(
                '联网恢复为默认关闭，其他工具恢复为按对话选择，技能权限保持不变。已保存的会话选择将继续生效。' +
                  (blocked.length ? '\n解除禁用后可能重新开启的项目\n' + blocked.join('、') : ''),
              )
            )
              save(Object.fromEntries(Object.entries(defaults).filter(
                ([id]) => id === 'load_reading_skill' || id.startsWith('thought_'),
              )));
          }}
        >
          重置工具权限
        </button>
      )}
      {problem && <p role="alert">{problem}</p>}
    </div>
  );
}

type Context = { book?: boolean; format?: string; location?: boolean; thought?: boolean; webUrl?: string };

export function missingContext(scope: Scope | undefined, ctx: Context) {
  if (scope && !ctx.book) return '需先关联书籍';
  if (scope === 'location' && !ctx.location) return '需在书内打开阅读位置';
  if (scope === 'epub' && ctx.format?.toLowerCase() !== 'epub') return '仅适用于 EPUB';
  return '';
}

function isChecked(id: string, options: TurnOptions): boolean {
  if (id === 'load_reading_skill') return !!options.useSkills;
  if (id === 'search_book') return !!options.searchBook;
  if (id === 'search_notes') return !!options.searchNotes;
  if (id === 'search_web') return options.webSearch !== undefined;
  return !!options.grants?.includes(id);
}

type Source = { key: string; defaults: string; saved: string };
function changedTools(before: Source, after: Source) {
  const revoked = new Set<string>();
  for (const k of ['defaults', 'saved'] as const) {
    if (before[k] === after[k]) continue;
    const a = parse(before[k]),
      b = parse(after[k]);
    const old = stamps(before[k]),
      current = stamps(after[k]);
    for (const id of toolIds) if (a[id] !== b[id] || old[id] !== current[id]) revoked.add(id);
  }
  if (before.saved !== after.saved) {
    for (const id of changedSelections(selection(before.saved), selection(after.saved))) revoked.add(id);
  }
  const all = before.key !== after.key || revoked.has('allOff');
  return (id: string) => all || revoked.has(id);
}

// Draft choices are bound only after the server creates the first question.
// A thought has no conversation ID and never inherits a chat's permissions.
export function useToolPermissions(session: string, context: Context) {
  const [draft, setDraft] = useState<{ choices: Choices; settings: Selection }>({
    choices: {},
    settings: {},
  });
  const [error, setError] = useState('');
  const key = chatKey(session);
  const shared = useSyncExternalStore(subscribe, () => snapshot(defaultsKey()));
  const defaults = parse(shared);
  const memorySource = useSyncExternalStore(subscribe, memoryGrant);
  const saved = useSyncExternalStore(subscribe, () => (session ? snapshot(key) : '{}'));
  const source = { key, defaults: shared, saved };
  const [seen, setSeen] = useState(source);
  const [handoff, setHandoff] = useState<Source>();
  const [transient, setTransient] = useState<TurnOptions>({});
  const overrides = session ? parse(saved) : { ...draft.choices };
  const settings = session ? selection(saved) : draft.settings;
  // Older chats stored an authorized endpoint without a boolean override.
  if (settings.webSearch && overrides.search_web === undefined) overrides.search_web = true;
  const allOff = !!(defaults.allOff || overrides.allOff);
  const blocked = (id: string) => !!defaults.allOff || defaults[id] === false;
  const available = catalog.filter(
    ([id, , scope]) =>
      !blocked(id) &&
      !missingContext(scope, context) &&
      (!context.thought || thoughtTools.some(([tool]) => id === tool)),
  );
  const resolve = (choices: Choices) =>
    available.filter(([id]) => !choices.allOff && (choices[id] ?? defaults[context.thought ? thoughtKey(id) : id]));
  const ids = resolve(overrides).map(([id]) => id);
  const bookEnabled = ids.includes('search_book');
  const webEnabled = ids.includes('search_web');
  const notesEnabled = ids.includes('search_notes');
  const canChooseBooks = !context.thought && (bookEnabled || notesEnabled);
  if (seen.key !== key || seen.defaults !== shared || seen.saved !== saved) {
    // Saving a new question and moving to its URL may render separately.
    // Only that exact, newly saved session inherits this window's choices.
    const previous = handoff?.key === key ? handoff : seen;
    setSeen(source);
    const remaining = previous.key === key ? { ...transient } : {};
    if (!canChooseBooks) delete remaining.otherBooks;
    setTransient(remaining);
    if (seen.key !== key) {
      setDraft({ choices: {}, settings: {} });
      setHandoff(undefined);
    }
  }
  // A restored grant is valid for this session. Search history itself is
  // short-lived, and must not resume a previous visit's agent conversation.
  const bookTrail = useMemo(() => (bookEnabled ? freshTrail() : undefined), [key, bookEnabled]);
  const webTrail = useMemo(
    () => (webEnabled ? freshTrail() : undefined),
    [key, webEnabled, settings.webSearch, context.webUrl],
  );
  // The very first global turn gets its session ID only after saving the
  // question. Only remember() below can bind this draft to that new ID.
  let destination = source;
  const verify = (using: string[]) => (id?: string) => {
    if (chatKey(id ?? '') !== destination.key) return false;
    const revoked = changedTools(destination, {
      key: destination.key,
      defaults: snapshot(defaultsKey()),
      saved: id ? snapshot(destination.key) : '{}',
    });
    return !using.some(tool => revoked(tool) || (context.thought && revoked(thoughtKey(tool)))) &&
      memorySource === memoryGrant();
  };
  // Retrying a posted invitation must neither borrow nor consume another
  // draft's checkboxes. A targeted retry asks again for just its failed tools.
  const thoughtRetry = (failed?: string[]) => {
    const requested = failed ? [...new Set(failed)] : resolve({}).map(([id]) => id);
    if (!context.thought || (failed && !requested.length) ||
      requested.some(id => !available.some(([tool]) => tool === id))) return;
    const searchBook = requested.includes('search_book');
    return {
      labels: thoughtTools.filter(([id]) => requested.includes(id)).map(([, label]) => label),
      options: {
        searchBook,
        searchNotes: requested.includes('search_notes'),
        useSkills: requested.includes('load_reading_skill'),
        bookTrail: searchBook ? freshTrail() : undefined,
        verifyTools: verify(requested),
      },
    };
  };
  const options: TurnOptions = {
    ...transient,
    ...settings,
    otherBooks: canChooseBooks ? transient.otherBooks : undefined,
    grants: ids.filter((id) => !special.includes(id)),
    useSkills: ids.includes('load_reading_skill'),
    searchBook: bookEnabled,
    searchNotes: notesEnabled,
    // An empty value keeps a missing service visible and actionable.
    webSearch: webEnabled ? (settings.webSearch ?? context.webUrl ?? '') : undefined,
    webTrail: webEnabled ? webTrail : undefined,
    bookTrail: bookEnabled ? bookTrail : undefined,
    verifyTools: verify(ids),
  };
  const initial = !session && !context.thought ? JSON.stringify({ ...overrides, ...settings }) : '{}';
  const initialSettings = initial === '{}' ? undefined : initial;
  const remember = (id: string, value = overrides, selected = settings) => {
    try {
      if (chatKey(session) !== key || snapshot(defaultsKey()) !== shared) throw Error();
      if (!id) setDraft({ choices: value, settings: selected });
      else {
        const target = chatKey(id);
        const current = snapshot(target);
        if (!session) {
          // The server accepted these exact choices with the first question.
          // A concurrent refresh may already have populated the cloud view.
          if (current !== '{}' && current !== initial) throw Error();
          if (current !== initial) {
            cloudState.setItem(target, initial);
            window.dispatchEvent(new Event(changed));
          }
          destination = { ...source, key: target, saved: initial };
          setHandoff(destination);
        } else {
          if (id !== session || current !== saved) throw Error();
          setSeen({ ...source, saved: persist(target, value, selected) });
        }
      }
      setError('');
      return true;
    } catch {
      setError('对话权限未保存，请重新连接云库后核对。');
      return false;
    }
  };
  const change = (next: TurnOptions) => {
    const choices = { ...overrides };
    const selected = { ...settings };
    let modified = false;
    for (const [id] of available) {
      if (isChecked(id, options) === isChecked(id, next)) continue;
      choices[id] = isChecked(id, next);
      modified = true;
    }
    const turn = {
      otherBooks: next.searchBook || next.searchNotes ? next.otherBooks : undefined,
    };
    for (const id of selections) {
      if (next[id] !== options[id]) {
        Object.assign(selected, { [id]: next[id] });
        modified = true;
      }
    }
    if (!modified || remember(session, choices, selected)) setTransient(turn);
  };
  const setOptions = (next: SetStateAction<TurnOptions>) => {
    if (typeof next !== 'function' && !Object.keys(next).length) {
      setDraft({ choices: {}, settings: {} });
      setHandoff(undefined);
    }
    setTransient(next);
  };
  const controls = (
    <>
      <label className="flex items-center gap-2">
        <input
          type="checkbox"
          checked={!allOff}
          disabled={!!defaults.allOff}
          onChange={(e) => {
            const next = { ...overrides };
            if (e.target.checked) delete next.allOff;
            else next.allOff = true;
            if (remember(session, next)) {
              setTransient({});
            }
          }}
        />
        本对话使用工具与技能
      </label>
      <small>关闭工具后不再查询资料。已附的选文、本章、原页和聊天记录仍可用于回答。</small>
      {!!(
        Object.keys(overrides).length ||
        selections.some((id) => settings[id] !== undefined)
      ) && (
        <button
          type="button"
          className="justify-self-start rounded-lg border px-2 py-1"
          onClick={() => {
            const names = resolve({}).map(([, name]) => name);
            if (
              window.confirm(
                '清除本对话的工具选择，恢复跟随云库设置。\n恢复后可用的工具\n' + (names.join('、') || '无'),
              )
            ) {
              if (remember(session, {}, {})) setTransient({});
            }
          }}
        >
          恢复跟随云库设置
        </button>
      )}
      {error && <p role="alert">{error}</p>}
    </>
  );
  const web = {
    inherited: overrides.search_web === undefined,
    defaultEnabled: !!defaults.search_web,
    reset: () => {
      const { search_web: _choice, ...choices } = overrides;
      const { webSearch: _url, ...remaining } = settings;
      remember(session, choices, remaining);
    },
  };
  return { options, setOptions, change, remember, initialSettings, controls, allOff, blocked, web, thoughtRetry };
}

export type ToolPermissions = ReturnType<typeof useToolPermissions>;
