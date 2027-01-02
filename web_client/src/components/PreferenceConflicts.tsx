import { useState } from 'react';
import { useMutation, useQuery, useQueryClient } from '@tanstack/react-query';
import { requestJson } from '../api/client';
import type { CloudBook } from '../api/types';
import { ReferenceDialog } from '../reader/ReferenceDialog';
import type { useSharedPreferences } from '../theme/sharedPreferences';

type Group = Parameters<typeof useSharedPreferences>[0] | 'books';
type Review = {
  field: string;
  revision: string;
  choices: { time: number; value: unknown }[];
};
const groups: Record<Group, string> = {
  shelf: '书架', reading: '阅读排版', notes: '笔记', comicPdf: '漫画与 PDF',
  appearance: '外观', translation: '翻译', ai: 'AI', narration: '朗读', books: '本书',
};
const labels: Record<string, string> = {
  webShelfCabinetMode: '书柜模式', webShelfRecentCount: '最近阅读显示数量',
  webShelfBookCabinet: '书籍所在书柜', webShelfComicCabinet: '漫画所在书柜',
  bookCoverWidth: '网格封面宽度', customCSSEnabled: '启用自定义样式',
  sortField: '排序依据', sortOrder: '排序方向', bookshelfListView: '书架列表视图',
  bottomNavigatorShowStatistics: '显示统计', bottomNavigatorShowAI: '显示 AI',
  bottomNavigatorShowNote: '显示笔记', autoHideBottomBar: '自动隐藏底栏',
  bookshelfFolderStyle: '分组样式', useOriginalCoverRatio: '原封面比例',
  showBookTitleOnDefaultCover: '默认封面显示书名', showAuthorOnDefaultCover: '默认封面显示作者',
  openBookAnimation: '开书动效', statisticsDashboardTiles: '统计卡片', webShelfHome: '默认书架', webShelfGridDescription: '网格显示两行简介',
  readStyle: '正文样式', readTheme: '阅读主题', font: '字体', bgimg: '背景图',
  bgimgFit: '背景适配', pageTurnStyle: '翻页动效', pageTurnMode: '翻页方式',
  pageTurningType: '翻页方向', swapPageTurnArea: '交换翻页区域',
  customPageTurnConfig: '自定义翻页区域', readingInfo: '页眉页脚', writingMode: '书写方向',
  textAlignment: '正文对齐', codeHighlightTheme: '代码配色', useBookStyles: '使用书内样式',
  customCSS: '自定义样式', readingRules: '阅读规则', autoAdjustReadingTheme: '日夜用纸',
  followReadingAppearance: '阅读纸张跟随外观',
  epubIsolatedExercises: 'EPUB 书内互动', pageCurlEnabled: '仿真翻页', annotationType: '批注类型', annotationColor: '批注颜色',
  notesLayout: '笔记布局', notesViewSortField: '笔记排序依据', notesViewSortDirection: '笔记排序方向',
  notesExportMergeChapters: '导出时合并章节', notesExportSortField: '导出排序依据',
  notesExportSortDirection: '导出排序方向', showThoughtCounts: '显示想法数',
  excerptShareTemplate: '摘录模板', excerptShareFont: '摘录字体',
  excerptShareColorIndex: '摘录颜色', excerptShareBgimgIndex: '摘录背景',
  comicDefaultMode: '漫画阅读方向', comicDefaultLayout: '漫画版式',
  comicDefaultTrim: '漫画裁边', comicDefaultWidth: '漫画宽度', comicAutoFlipSeconds: '漫画自动翻页间隔', pdfConfig: 'PDF 阅读设置',
  aiReadingPersona: '伴读角色', aiCustomSystemPrompt: '自定义全局系统指令',
  'localReadingSkill.selectedRole': '自定义角色', ttsRate: '语速', ttsPitch: '音调',
  translationRequirements: '翻译要求', translateFrom: '选文翻译源语言', translateTo: '选文翻译目标语言',
  fullTextTranslateFrom: '全文原文语言', fullTextTranslateTo: '全文译文语言',
};

const values: Record<string, string> = {
  book: '书籍', comic: '漫画',
  title: '书名', author: '作者', lastReadTime: '上次阅读时间', progress: '阅读进度',
  importTime: '导入时间', ascending: '升序', descending: '降序', asc: '升序', desc: '降序',
  createdTime: '创建时间', cfi: '书中位置', stacked: '堆叠', grid2x2: '四宫格',
  cards: '卡片', compact: '紧凑', journal: '日记', ltr: '从左到右', rtl: '从右到左',
  single: '单页', pair: '双页', split: '拆页', strip: '条漫', slide: '滑动', curl: '仿真',
  noAnimation: '无动画', scroll: '滚动',
};
function display(field: string, value: unknown): string {
  if (value == null) return '恢复默认设置';
  if (typeof value === 'boolean') return value ? '开启' : '关闭';
  if (typeof value === 'string') {
    if (field === 'webShelfHome') return value === 'comic' ? '漫画' : '书籍';
    if (['sortField', 'sortOrder', 'bookshelfFolderStyle', 'notesLayout',
      'notesViewSortField', 'notesExportSortField', 'notesViewSortDirection', 'notesExportSortDirection',
      'comicDefaultLayout', 'comicDefaultMode', 'pageTurnStyle'].includes(field) && Object.hasOwn(values, value))
      return values[value];
    if (value.startsWith('{') && !['translationRequirements', 'aiCustomSystemPrompt', 'customCSS'].includes(field)) {
      try { return JSON.stringify(JSON.parse(value), null, 2); } catch { /* Plain user text. */ }
    }
    return value || '（空）';
  }
  return JSON.stringify(value, null, 2);
}

type ReviewProps = { group: Group; fields?: string[]; book?: CloudBook };

export function PreferenceConflicts({ group, fields, book }: ReviewProps) {
  return fields?.length ? <ReviewButton group={group} fields={fields} book={book} /> : null;
}

function ReviewButton({ group, fields, book }: ReviewProps & { fields: string[] }) {
  const [open, setOpen] = useState(false);
  const client = useQueryClient();
  const url = '/api/preferences/' + group + '/conflicts' + (book
    ? '?' + new URLSearchParams({ book: book.bookKey, sha: book.fileSha256 || '' }) : '');
  const key = ['preferences', group];
  const query = useQuery({
    queryKey: [...key, 'conflicts', url],
    queryFn: ({ signal }) => requestJson<{ items: Review[] }>(url, { signal }),
    enabled: open, retry: false,
  });
  const choose = useMutation({
    mutationFn: (choice: { field: string; revision: string; index: number }) =>
      requestJson(url, { method: 'POST', body: JSON.stringify(choice) }),
    onSettled: async () => { await client.invalidateQueries({ queryKey: key }); },
  });
  const items = query.data?.items.filter((item) => fields.includes(item.field)) ?? [];
  const title = '核对' + groups[group] + '设置';
  return <>
    <button type="button" className="my-1 rounded-xl border px-3 py-2 text-sm"
      onClick={() => { choose.reset(); setOpen(true); }}>{title}（{fields.length} 项冲突）</button>
    {open && (
      <ReferenceDialog title={title} onClose={() => setOpen(false)} guardReaderTouch>
        <div className="space-y-3 overflow-y-auto overscroll-contain py-3">
          {query.isFetching && <p role="status">正在核对当前版本…</p>}
          {choose.isError && <p role="alert">未能保存，设置可能已经变化。请核对最新版本再选择。</p>}
          {query.isError && <button type="button" onClick={() => void query.refetch()}>无法读取版本，点此重试</button>}
          {query.isSuccess && !query.isFetching && items.length < fields.length && (
            <p role="alert">部分设置无法在网页安全核对，请在已连接的应用中查看。</p>
          )}
          {items.map(({ field, revision, choices }) => (
            <section key={field + revision} className="space-y-2">
              <h4 className="font-semibold">{book?.title ?? labels[field] ?? field}</h4>
              <p className="text-xs opacity-80">选定的版本会同步到同一云库的设备。关闭窗口可暂不处理。</p>
              {choices.map(({ time, value }, index) => (
                <div key={index} className="rounded-xl border p-3">
                  <p className="text-xs opacity-75">版本 {index + 1} · {new Date(time).toLocaleString()}</p>
                  <pre className="my-2 whitespace-pre-wrap break-words font-sans">{display(field, value)}</pre>
                  <button type="button" className="rounded-lg bg-[var(--anx-primary-container)] px-3 py-2"
                    disabled={choose.isPending || query.isFetching || query.isError}
                    onClick={() => choose.mutate({ field, revision, index })}>
                    使用版本 {index + 1}
                  </button>
                </div>
              ))}
            </section>
          ))}
        </div>
      </ReferenceDialog>
    )}
  </>;
}
