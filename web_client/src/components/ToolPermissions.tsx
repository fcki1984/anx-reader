import { useState, useSyncExternalStore, type SetStateAction } from 'react';
import { libraryStorageKey } from '../api/client';
import type { TurnOptions } from './ReadingTools';

type Scope = 'book' | 'location' | 'epub';
export type Grant = [string, string, Scope?, string?];
export const lookupTools: Grant[] = [
  ['calculator', '计算器', undefined, '计算四则运算、括号和乘方。'],
  ['current_time', '当前时间', undefined, '提供本机日期、时间和时区偏移。'],
  ['bookshelf_lookup', '查看书架', undefined, '按书名、作者或文件夹找书，列出空文件夹。'],
  ['reading_history', '阅读历史', undefined, '按书和日期查询。全库统计需在问题里明确提出。'],
  ['tags_list', '标签列表', undefined, '列出标签字典。'],
  ['books_tags_list', '书籍的标签', undefined, '按书籍标识查询已分配的标签。'],
  ['search_chat_metadata', '对话标题和标签', undefined, '只查会话信息，不读取消息正文。'],
  ['current_reading_metadata', '本书信息和进度', 'book'],
  ['current_book_toc', '本书可读章节', 'book', '提供目录，不包含正文。'],
  ['current_chapter_content', '当前位置的章节或页', 'location'],
  ['chapter_content_by_href', '按目录读取指定章节', 'book'],
  ['list_chapter_rules', '分章规则名称', 'epub'],
  ['list_cleanup_rules', '本书替换规则', 'epub'],
];
export const proposalTools: Grant[] = [
  ['manage_chats', '整理对话', undefined, '改标题、标签或归档，不改消息内容。'],
  ['bookshelf_organize', '整理书架'],
  ['apply_book_tags', '调整标签'],
  ['create_book_note', '写笔记', undefined, '根据提供的书摘拟写笔记。'],
  ['companion_catalog', '编辑自定义角色或技能', undefined, '可提议新建、修改或删除，内置项目只读。'],
  ['personal_memory', '管理个人记忆', undefined, '新增记忆，或编辑、合并、忘记本轮附带的记忆。'],
  ['chapter_rule', '编辑分章规则', 'epub', '只保存规则，应用目录另行确认。'],
  ['cleanup_rule', '编辑本书替换规则', 'epub'],
];
export const otherTools: Grant[] = [
  ['render_visualization', '交互展示'],
  ['search_book', '书内搜索', 'book'],
  ['search_notes', '搜索笔记', 'book', '想法和 AI 回复均需逐轮授权。'],
  ['load_reading_skill', '阅读技能', undefined, '按任务加载方法，不会增加其他权限。'],
  ['search_web', '联网搜索', undefined, '需要可用的联网搜索子代理，并在当前窗口授权。'],
];
const catalog = [...lookupTools, ...proposalTools, ...otherTools];
const toolIds = [...catalog.map(([id]) => id), 'allOff'];
const special = ['load_reading_skill', 'search_book', 'search_notes', 'search_web'];
const defaultsKey = () => libraryStorageKey('tool-defaults-v1');
const chatKey = (id: string) => libraryStorageKey('chat-tools-v1.' + id);
const changed = 'anx:tools-changed';
function subscribe(notify: () => void) {
  window.addEventListener('storage', notify);
  window.addEventListener(changed, notify);
  return () => {
    window.removeEventListener('storage', notify);
    window.removeEventListener(changed, notify);
  };
}
type Choices = Record<string, boolean>;
function snapshot(key: string) {
  try {
    return localStorage.getItem(key) ?? '{}';
  } catch {
    return '';
  }
}
function parse(value: string): Choices {
  try {
    const raw = JSON.parse(value);
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return { allOff: true };
    return Object.fromEntries(
      toolIds
        .filter((id) => typeof raw[id] === 'boolean' && (id !== 'search_web' || raw[id] === false))
        .map((id) => [id, raw[id]]),
    );
  } catch {
    // Unreadable restrictions must never turn on an inherited permission.
    return { allOff: true };
  }
}
// A tab can revoke a temporary grant even when the saved choice was
// already "off". Keep only per-tool change stamps, never the temporary grants.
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
function persist(key: string, value: Choices, denied: string[] = []) {
  const raw = snapshot(key);
  const before = parse(raw);
  const changes = stamps(raw);
  const stamp = Date.now() + '-' + Math.random();
  for (const id of toolIds) if (before[id] !== value[id] || denied.includes(id)) changes[id] = stamp;
  const next = Object.keys(changes).length ? JSON.stringify({ ...value, changes }) : JSON.stringify(value);
  if (next === '{}') localStorage.removeItem(key);
  else localStorage.setItem(key, next);
  window.dispatchEvent(new Event(changed));
  return next;
}
export function forgetToolPermissions(ids: string[]) {
  try {
    for (const id of ids) localStorage.removeItem(chatKey(id));
    window.dispatchEvent(new Event(changed));
  } catch {
    // Deleting an already removed conversation must still finish.
  }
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
      setProblem('未保存，请检查站点存储或刷新后重试。');
    }
  };
  return (
    <div className="space-y-3 text-sm">
      <h3 className="font-semibold">{skills ? '按需调用技能' : '工具默认权限'} · 当前浏览器</h3>
      <p>
        仅当前书库。「默认开启」适用于跟随设置的对话，「禁用」会阻止所有会话使用该项。想法讨论仍须单独勾选。
      </p>
      <p>工具查询结果会发给对话模型。修改需再次确认，联网、附带记忆和讨论内容另行授权。</p>
      {defaults.allOff && <p role="alert">无法读取工具权限，已停用。请检查站点存储后重置。</p>}
      {(skills
        ? ([['技能', otherTools.filter(([id]) => id === 'load_reading_skill')]] as const)
        : ([
            ['读取', lookupTools],
            ['提议修改', proposalTools],
            ['检索与视图', otherTools.filter(([id]) => id !== 'load_reading_skill')],
          ] as const)
      ).map(([title, tools]) => (
        <div key={title} className="border-t border-[var(--anx-outline-variant)] pt-3">
          {!skills && <h4 className="font-semibold">{title}</h4>}
          {tools.map(([id, name, , hint]) => (
            <label key={id} className="my-2 flex flex-wrap items-center justify-between gap-1">
              <span>{name}</span>
              <select
                aria-label={name + '默认权限'}
                className="rounded border p-1"
                value={defaults[id] === undefined ? 'ask' : defaults[id] ? 'on' : 'off'}
                onChange={(e) => {
                  const next = { ...defaults };
                  if (e.target.value === 'ask') delete next[id];
                  else next[id] = e.target.value === 'on';
                  save(next);
                }}
              >
                <option value="ask">按对话选择</option>
                {id !== 'search_web' && <option value="on">默认开启</option>}
                <option value="off">禁用</option>
              </select>
              {hint && <small className="w-full opacity-75">{hint}</small>}
            </label>
          ))}
        </div>
      ))}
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
                '将工具恢复为按对话选择，技能权限保持不变。已保存的会话选择将继续生效。' +
                  (blocked.length ? '\n解除禁用后可能重新开启的项目\n' + blocked.join('、') : ''),
              )
            )
              save(
                defaults.load_reading_skill === undefined
                  ? {}
                  : { load_reading_skill: defaults.load_reading_skill },
              );
          }}
        >
          重置工具权限
        </button>
      )}
      {problem && <p role="alert">{problem}</p>}
    </div>
  );
}

type Context = { book?: boolean; format?: string; location?: boolean; thought?: boolean };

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
  if (id === 'search_web') return !!options.webSearch;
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
  const all = before.key !== after.key || revoked.has('allOff');
  return (id: string) => all || revoked.has(id);
}

function restrict(options: TurnOptions, revoked: (id: string) => boolean): TurnOptions {
  return {
    ...options,
    ...(revoked('search_web') && { webSearch: undefined, webTrail: undefined, webAgent: undefined }),
    ...(revoked('search_book') && {
      semanticModel: undefined, bookAgent: undefined, bookTrail: undefined, otherBookAgent: undefined,
    }),
    ...(revoked('search_notes') && { replyGrant: undefined, discussionGrant: undefined }),
    ...(revoked('personal_memory') && { additionalMemories: undefined }),
    otherBooks: options.otherBooks
      ?.map((b) => ({
        ...b,
        passages: b.passages && !revoked('search_book'),
        ...(revoked('search_book') && { semanticModel: undefined }),
        annotations: b.annotations && !revoked('search_notes'),
      }))
      .filter((b) => b.passages || b.annotations),
  };
}

// Authorization is local to this library and conversation. Transient data
// (web grants, active agents, memories, thought grants) is never written to storage.
export function useToolPermissions(session: string, context: Context) {
  const [draft, setDraft] = useState<Choices>({});
  const [error, setError] = useState('');
  const key = chatKey(session);
  const browser = useSyncExternalStore(subscribe, () => snapshot(defaultsKey()));
  const defaults = parse(browser);
  const saved = useSyncExternalStore(subscribe, () => (session ? snapshot(key) : '{}'));
  const source = { key, defaults: browser, saved };
  const [seen, setSeen] = useState(source);
  const [handoff, setHandoff] = useState<Source>();
  const [temporary, setTemporary] = useState<Choices>({});
  const [transient, setTransient] = useState<TurnOptions>({});
  if (seen.key !== key || seen.defaults !== browser || seen.saved !== saved) {
    // Saving a new question and moving to its URL may render separately.
    // Only that exact, newly saved session inherits this window's choices.
    const previous = handoff?.key === key ? handoff : seen;
    const revoked = changedTools(previous, source);
    setSeen(source);
    setTemporary(Object.fromEntries(Object.entries(temporary).filter(([id]) => !revoked(id))));
    setTransient(previous.key === key ? restrict(transient, revoked) : {});
    if (seen.key !== key) {
      setDraft({});
      setHandoff(undefined);
    }
  }
  const overrides = session ? parse(saved) : draft;
  const allOff = !!(defaults.allOff || overrides.allOff);
  const blocked = (id: string) => !!defaults.allOff || defaults[id] === false;
  const available = catalog.filter(
    ([id, , scope]) =>
      !blocked(id) &&
      !missingContext(scope, context) &&
      (!context.thought || ['search_book', 'search_notes', 'load_reading_skill'].includes(id)),
  );
  const resolve = (choices: Choices) =>
    available.filter(
      ([id]) =>
        !choices.allOff &&
        (id === 'search_web' ? transient.webSearch : (choices[id] ?? (!context.thought && defaults[id]))),
    );
  const ids = resolve({ ...overrides, ...temporary }).map(([id]) => id);
  // The very first global turn gets its session ID only after saving the
  // question. Only remember() below can bind this draft to that new ID.
  let destination = source;
  const options: TurnOptions = {
    ...transient,
    ...(allOff || context.thought || blocked('search_book') ? { otherBookAgent: undefined } : {}),
    otherBooks:
      allOff || context.thought
        ? undefined
        : transient.otherBooks
            ?.map((book) => ({
              ...book,
              passages: book.passages && !blocked('search_book'),
              ...(blocked('search_book') && { semanticModel: undefined }),
              annotations: book.annotations && !blocked('search_notes'),
            }))
            .filter((book) => book.passages || book.annotations),
    grants: ids.filter((id) => !special.includes(id)),
    useSkills: ids.includes('load_reading_skill'),
    searchBook: ids.includes('search_book'),
    searchNotes: ids.includes('search_notes'),
    ...(ids.includes('search_web') ? {} : { webSearch: undefined, webTrail: undefined }),
    ...(ids.includes('search_book')
      ? {}
      : { semanticModel: undefined, bookAgent: undefined, bookTrail: undefined }),
    ...(ids.includes('personal_memory') ? {} : { additionalMemories: undefined }),
    verifyTools: (id) => {
      if (chatKey(id ?? '') !== destination.key) return false;
      const revoked = changedTools(destination, {
        key: destination.key,
        defaults: snapshot(defaultsKey()),
        saved: id ? snapshot(destination.key) : '{}',
      });
      return (
        !ids.some(revoked) &&
        !options.otherBooks?.some(
          (book) =>
            (book.passages && revoked('search_book')) || (book.annotations && revoked('search_notes')),
        )
      );
    },
  };
  const remember = (id: string, value = overrides, denied: string[] = []) => {
    try {
      if (chatKey(session) !== key || snapshot(defaultsKey()) !== browser) throw Error();
      if (!id) setDraft(value);
      else {
        const target = chatKey(id);
        if (snapshot(target) !== (id === session ? saved : '{}')) throw Error();
        const next = { ...source, key: target, saved: persist(target, value, denied) };
        if (!session) {
          destination = next;
          setHandoff(next);
        } else setSeen(next);
      }
      setError('');
      return true;
    } catch {
      setError('对话权限未保存，请检查站点存储并重试。');
      return false;
    }
  };
  const change = (next: TurnOptions) => {
    const choices = { ...overrides };
    const active = { ...temporary };
    const denied: string[] = [];
    for (const [id] of available) {
      if (isChecked(id, options) === isChecked(id, next)) continue;
      if (isChecked(id, next)) {
        if (id !== 'search_web') active[id] = true;
      } else {
        delete active[id];
        choices[id] = false;
        denied.push(id);
      }
    }
    if (!denied.length || remember(session, choices, denied)) {
      setTemporary(active);
      setTransient({ ...next, verifyTools: undefined });
    }
  };
  const setOptions = (next: SetStateAction<TurnOptions>) => {
    if (typeof next !== 'function' && !Object.keys(next).length) {
      setDraft({});
      setHandoff(undefined);
      setTemporary({});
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
              setTemporary({});
              setTransient((prev) => ({
                memory: prev.memory,
                memoryAgent: prev.memoryAgent,
                memoryEffort: prev.memoryEffort,
              }));
            }
          }}
        />
        本对话使用工具与技能
      </label>
      <small>
        临时授权只在此窗口的当前对话生效。已保存的限制持续有效。子代理模型可跟随默认，联网需另行授权。另选书籍和附带材料不会保存。
      </small>
      {!!Object.keys(temporary).length && !allOff && (
        <button
          type="button"
          className="justify-self-start rounded-lg border px-2 py-1"
          onClick={() => {
            const grants = available.filter(([id]) => temporary[id]);
            const names = grants.map(([, name]) => name);
            if (
              window.confirm('在此浏览器重新打开本对话时，继续允许以下工具？\n' + names.join('、')) &&
              remember(session, { ...overrides, ...Object.fromEntries(grants.map(([id]) => [id, true])) })
            )
              setTemporary({});
          }}
        >
          记住本对话工具选择
        </button>
      )}
      {!!(Object.keys(overrides).length || Object.keys(temporary).length) && (
        <button
          type="button"
          className="justify-self-start rounded-lg border px-2 py-1"
          onClick={() => {
            const names = resolve({})
              .filter(([id]) => id !== 'search_web')
              .map(([, name]) => name);
            if (
              window.confirm(
                '清除本对话的工具选择，恢复跟随浏览器设置。\n恢复后可用的工具\n' + (names.join('、') || '无'),
              )
            ) {
              if (remember(session, {})) {
                setTemporary({});
                setTransient((prev) => ({
                  memory: prev.memory,
                  memoryAgent: prev.memoryAgent,
                  memoryEffort: prev.memoryEffort,
                }));
              }
            }
          }}
        >
          恢复跟随浏览器设置
        </button>
      )}
      {error && <p role="alert">{error}</p>}
    </>
  );
  return { options, setOptions, change, remember, controls, allOff, blocked };
}

export type ToolPermissions = ReturnType<typeof useToolPermissions>;
