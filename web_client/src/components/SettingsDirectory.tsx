import { configuredLabel } from '../api/optionalModels';
import { useLayoutEffect, useRef } from 'react';
import { useLocation, useNavigate } from 'react-router-dom';
import {
  Archive,
  BookOpen,
  Boxes,
  ChevronRight,
  FileScan,
  FolderInput,
  Logs,
  HardDrive,
  Headphones,
  Languages,
  Palette,
  PanelsTopLeft,
  Search,
  Settings2,
  Sparkles,
  type LucideIcon,
} from 'lucide-react';
import type { CloudServicesConfig, OptionalTask } from '../api/types';

const categories = [
  ['appearance', '外观', Palette, '主题、界面字体、默认书架'],
  ['reading', '阅读', BookOpen, '排版与主题、阅读字体、书内脚本'],
  ['comic', '漫画阅读', PanelsTopLeft, '默认阅读方式、画面宽度'],
  ['sync', '同步', Boxes, '管理同步设备'],
  ['narration', '朗读', Headphones, '朗读服务、音色、试听'],
  ['translation', '翻译', Languages, '翻译服务、选文翻译、全文翻译、缓存'],
  ['ocr', '文字识别（OCR）', FileScan, 'RapidOCR、AI 文字识别、MinerU'],
  ['ai', 'AI 设置', Sparkles, 'AI 服务、伴读体验、技能与工具'],
  ['index', '书籍索引与检索', Search, '关键词、语义索引、定时更新'],
  ['storage', '存储', HardDrive, '云库空间、数据库备份、浏览器缓存'],
  ['advanced', '高级', Settings2, '扫描导入、日志、分章设置、替换规则'],
  ['archive', '历史资料', Archive, '查看与导出历史记录'],
] as const satisfies readonly (readonly [string, string, LucideIcon, string])[];

export type SettingsCategory = (typeof categories)[number][0];
const advancedItems = [
  ['scan', '扫描导入', FolderInput, '从云库服务器选择书籍与漫画'],
  ['logs', '日志', Logs, '运行日志、记录级别和总容量'],
] as const;
type AdvancedItem = (typeof advancedItems)[number][0];

const aiGroups = [
  [
    'AI 服务',
    [
      ['providers', '供应商配置中心', '管理供应商、密钥和模型'],
      ['models', '按场景指定模型', '对话、阅读与会话辅助'],
      ['rpm', 'AI 请求限流（RPM）', '云库每分钟生成次数上限'],
    ],
  ],
  [
    'AI 伴读体验',
    [
      ['sessions', 'AI 会话管理', '查看和整理会话'],
      ['memory', '记忆库', '管理个人记忆与自动提取'],
      ['thought', '想法与批注 @AI', '设置常用工具'],
      ['enter', '回车发送', '设置发送与换行按键'],
      ['titles', '会话标题与标签', '设置是否在首次回复后生成'],
      ['followup', '智能追问建议', '随回答生成或单独生成'],
    ],
  ],
  ['AI 会话设置', [['display', 'AI 会话设置', 'Markdown、工具步骤、代码块、字号和布局']]],
  [
    '系统提示词',
    [
      ['roles', '伴读角色（系统提示词）', '选择默认角色或管理自定义角色'],
      ['compression', '会话压缩设置', '设置长对话的压缩方式'],
      ['instruction', '自定义全局系统指令', '为所有讨论补充要求'],
    ],
  ],
  [
    '技能',
    [
      ['skills', '按需调用技能', '设置技能默认权限'],
      ['manageSkills', '技能管理', '查看、试用或编辑阅读技能'],
    ],
  ],
  [
    'AI 工具',
    [
      ['search', '联网搜索 · Tavily', '配置服务地址和密钥'],
      ['bookAgent', '书内搜索执行方式', '主模型直接查或指定子代理'],
      ['webAgent', '联网搜索执行方式', '主模型直接查或指定子代理'],
      ['tools', '工具默认权限', '设置各工具的默认开关'],
    ],
  ],
] as const;
type AiRow = (typeof aiGroups)[number][1][number];
const aiItems = aiGroups.flatMap<AiRow>(([, items]) => items);
export type AiItem = (typeof aiItems)[number][0];
export const taskForItem: Partial<Record<AiItem, OptionalTask>> = {
  memory: 'memory',
  compression: 'compression',
  followup: 'followUp',
  bookAgent: 'bookAgent',
  webAgent: 'webAgent',
};

// Position belongs to a history entry, including after opening a child page.
// Save only pixel offsets, never form fields or library data.
const positions = new Map<string, [number, number]>();
export function useSettingsRoute() {
  const location = useLocation();
  const navigate = useNavigate();
  const params = new URLSearchParams(location.search);
  const target = params.get('section');
  // Existing bookmarks for the former top-level scan page remain valid.
  const requested = categories.find(([key]) => key === (target === 'scan' ? 'advanced' : target));
  const [section, title] = requested ?? categories[0];
  const child = target === 'scan' ? 'scan' : params.get('item');
  const aiItem = section === 'ai' ? aiItems.find(([key]) => key === child) : undefined;
  const item = aiItem?.[0];
  const mineru = section === 'ocr' && child === 'mineru';
  const advanced = section === 'advanced' ? advancedItems.find(([key]) => key === child) : undefined;
  const detailPage = !!item || mineru || !!advanced;
  const heading = aiItem?.[1] ?? advanced?.[1] ?? (mineru ? 'MinerU' : title);
  const scroller = useRef<HTMLDivElement>(null);
  const directory = useRef<HTMLElement>(null);
  useLayoutEffect(() => {
    const content = scroller.current;
    const nav = directory.current;
    const previous = positions.get(location.key);
    if (content && !location.hash) content.scrollTop = previous?.[0] ?? 0;
    if (nav && previous) nav.scrollTop = previous[1];
    const remember = () => {
      if (positions.size > 48) positions.delete(positions.keys().next().value!);
      positions.set(location.key, [content?.scrollTop ?? 0, nav?.scrollTop ?? 0]);
    };
    content?.addEventListener('scroll', remember);
    nav?.addEventListener('scroll', remember);
    return () => {
      content?.removeEventListener('scroll', remember);
      nav?.removeEventListener('scroll', remember);
    };
  }, [location.key, location.hash]);
  const open = (
    category: SettingsCategory,
    detail?: AiItem | AdvancedItem | 'mineru',
    scene?: 'ocr' | 'translate' | 'title',
  ) => {
    const next = new URLSearchParams({ section: category });
    if (detail) next.set('item', detail);
    if (scene) next.set('scene', scene);
    navigate('/settings?' + next, {
      state: {
        chatReturn: location.state?.chatReturn,
        settingsChild: !!location.state?.chatReturn || !!detail || !requested,
        parentTitle: requested ? heading : '设置',
      },
    });
  };
  const back = () => {
    if (location.state?.settingsChild) navigate(-1);
    else navigate(detailPage ? '/settings?section=' + section : '/settings', { replace: true });
  };
  return {
    section,
    title,
    heading,
    scene: item === 'models' ? params.get('scene') : null,
    item,
    mineru,
    advanced: advanced?.[0],
    scroller,
    directory,
    open,
    back,
    showContent: !!requested,
    child: detailPage || !!location.state?.chatReturn,
    entry: location.key,
    backLabel:
      '返回' +
      (location.state?.settingsChild ? location.state?.parentTitle : detailPage ? title : '设置'),
  };
}
type Route = ReturnType<typeof useSettingsRoute>;

export function SettingsDirectory({ route, archive }: { route: Route; archive: boolean }) {
  return (
    <nav
      ref={route.directory}
      aria-label="设置分类"
      className={
        (route.showContent ? 'hidden md:block ' : '') +
        'w-full shrink-0 space-y-1 overflow-y-auto px-3 pb-8 md:w-60 md:border-r md:border-[var(--anx-outline-variant)]'
      }
    >
      {categories.map(([id, label, Icon, hint]) =>
        id === 'archive' && !archive ? null : (
          <button
            key={id}
            type="button"
            aria-label={label}
            aria-pressed={route.section === id}
            className="flex w-full items-center gap-3 rounded-2xl px-3 py-2.5 text-left hover:bg-[var(--anx-surface-container)]"
            onClick={() => route.open(id)}
          >
            <Icon size={20} className="shrink-0" />
            <span className="min-w-0 flex-1 text-[15px] font-medium">
              {label}
              <span className="mt-0.5 block text-xs font-normal opacity-75 md:hidden">{hint}</span>
            </span>
            <ChevronRight className="shrink-0 opacity-60 md:hidden" size={17} />
          </button>
        ),
      )}
    </nav>
  );
}

export function AdvancedDirectory({ route }: { route: Route }) {
  return (
    <div className="anx-panel divide-y divide-[var(--anx-outline-variant)]">
      {advancedItems.map(([id, label, Icon, hint]) => (
        <button
          key={id}
          type="button"
          className="flex w-full items-center gap-3 px-4 py-3 text-left hover:bg-[var(--anx-surface)]"
          aria-label={label}
          onClick={() => route.open('advanced', id)}
        >
          <Icon size={20} className="shrink-0 text-[var(--anx-primary)]" />
          <span className="min-w-0 flex-1 text-[15px] font-medium">
            {label}
            <span className="mt-0.5 block text-[13px] font-normal text-[var(--anx-on-surface-variant)]">
              {hint}
            </span>
          </span>
          <ChevronRight size={18} className="shrink-0 opacity-60" />
        </button>
      ))}
    </div>
  );
}

export function AiDirectory({ route, config }: { route: Route; config?: CloudServicesConfig['ai'] }) {
  const current = configuredLabel(config, config?.scenes?.chat);
  const summary: Partial<Record<AiItem, string>> = {
    providers: config ? `已启用 ${config.providers.filter((p) => p.enabled !== false).length} 家` : undefined,
    models: current ? '新会话 · ' + current : undefined,
    rpm: config ? (config.rpm ? config.rpm + ' 次/分钟' : '不限') : undefined,
    followup: configuredLabel(config, config?.taskDefaults?.followUp),
    compression: configuredLabel(config, config?.taskDefaults?.compression),
    bookAgent: configuredLabel(config, config?.taskDefaults?.bookAgent),
    webAgent: configuredLabel(config, config?.taskDefaults?.webAgent),
  };
  return (
    <div className="space-y-5">
      {aiGroups.map(([group, items]) => (
        <section key={group}>
          <h3 className="mb-1.5 px-2 text-sm font-semibold text-[var(--anx-primary)]">{group}</h3>
          <div className="anx-panel divide-y divide-[var(--anx-outline-variant)]">
            {items.map(([id, label, hint]) => (
              <button
                key={id}
                className="flex w-full items-center gap-3 px-4 py-3 text-left hover:bg-[var(--anx-surface)]"
                aria-label={label}
                onClick={() => route.open('ai', id)}
              >
                <span className="min-w-0 flex-1 text-[15px] font-medium">
                  {label}
                  <span className="mt-0.5 block text-[13px] font-normal text-[var(--anx-on-surface-variant)]">
                    {summary[id] ?? hint}
                  </span>
                </span>
                <ChevronRight size={18} className="shrink-0 opacity-60" />
              </button>
            ))}
          </div>
        </section>
      ))}
    </div>
  );
}
