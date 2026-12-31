import { imageModelIssue } from './chatDraftParts';
import type { CloudServicesConfig } from './types';
import { decodePdfPageCfi } from '../reader/locators';

type Check = {
  draft: string;
  book?: { title: string; format?: string; fileSha256?: string | null };
  currentCfi?: string;
  grants?: string[];
  allowCopy?: boolean;
  model: { label?: string; request: { chatTarget?: string; providerId?: string; model?: string } };
  config?: CloudServicesConfig;
};

// Parse only the fresh draft, before injecting quotes, references and book
// context. No approval is persisted or replayed when editing/regenerating.
export function confirmPdfOriginal(check: Check): { page?: number; stop?: boolean; issue?: string } {
  const { book, currentCfi, grants = [], model } = check;
  if (book?.format?.toLowerCase() !== 'pdf') return {};
  const text = check.draft
    .replace(/```.*?(?:```|$)|~~~.*?(?:~~~|$)/gs, ' ')
    .split('\n')
    .filter((line) => !line.trimStart().startsWith('>'))
    .join('\n')
    .replace(/“[^”]*”|「[^」]*」|『[^』]*』|《[^》]*》|"[^"]*"|`[^`]*`/g, ' ')
    .toLowerCase();
  if (
    !/原[图圖页頁]|[页頁]面?[截图圖]{1,2}|扫描[图件]|(?:original|page) (?:page |scan )?(?:image|scan)|page screenshot/.test(
      text,
    ) ||
    !/核对|核实|对照|对比|看看|看[一下原图这本第]|查看|检查|识别|校对|辨认|分析|读取|读一|确认|附上|发送|发给|\b(?:see|look|check|verify|compare|inspect|read|attach|use|review|send)\b/.test(
      text,
    ) ||
    /不要|不必|不用|禁止|别看|别发|不发|不看|不传|勿|仅文字|只看文字|无需|無需|\b(?:do not|don't|never|without|no image)\b/.test(
      text,
    )
  )
    return {};

  const current = currentCfi ? decodePdfPageCfi(currentCfi) : null;
  const pages = new Set(
    [...text.matchAll(/(\d+)\s*[页頁]|\bpage\s*#?\s*(\d+)\b/g)].map((m) => Number(m[1] ?? m[2])),
  );
  const page = pages.size ? [...pages][0] : current;
  if (
    !page ||
    page > 999999 ||
    pages.size > 1 ||
    /\d\s*[-–—~～到至、与和,，]\s*(?:第\s*)?\d|多[页頁]|全[书書]|\b(?:all pages|pages)\b/.test(text) ||
    (!pages.size &&
      /第\s*[^，。！？\n]{1,10}[页頁]|上[一页]|下[一页]|[前后]一?[页頁]|上一[页頁]|下一[页頁]|\b(previous|next)\b/.test(
        text,
      ))
  ) {
    return { issue: '每次核对一页原图。请写出 PDF 的实际页码，例如「核对第 35 页原图」。' };
  }
  if (!book.fileSha256 || check.allowCopy === false) return { issue: '这本 PDF 的原件不可用或不允许复制。' };
  if (
    !grants.includes('chapter_content_by_href') &&
    !(page === current && grants.includes('current_chapter_content'))
  )
    return {
      issue: '请在工具的「读取章节或页」中允许读取' + (page === current ? '当前页。' : '指定章节或页。'),
    };
  const issue = imageModelIssue(model.request, check.config);
  if (issue || !model.request.chatTarget) return { issue: issue ?? '请重新选择接收这页原图的对话模型。' };
  const confirmed = window.confirm(
    '将《' +
      book.title +
      '》第 ' +
      page +
      ' 页原图和本页文字发给对话模型 ' +
      model.label +
      ' 核对？\n仅用于本轮，原图不存入会话。',
  );
  return confirmed ? { page } : { stop: true };
}
