import { useState } from 'react';
import { imageModelIssue } from './chatDraftParts';
import type { ChatModel } from './chatModel';
import type { CloudServicesConfig } from './types';
import { decodePdfPageCfi } from '../reader/locators';

type Check = {
  book?: { title: string; format?: string; fileSha256?: string | null; hasFile?: boolean };
  currentCfi?: string;
  pageCount?: number;
  grants?: string[];
  allowCopy?: boolean;
  model: Pick<ChatModel, 'label' | 'request'>;
  config?: CloudServicesConfig;
};

export function pdfOriginalIssue(check: Check, page: number) {
  const { book, currentCfi, grants = [], model } = check;
  if (book?.format?.toLowerCase() !== 'pdf' || !book.fileSha256 || book.hasFile === false || check.allowCopy === false)
    return '这本 PDF 的原件不可用或不允许复制。';
  const current = currentCfi ? decodePdfPageCfi(currentCfi) : null;
  if (!grants.includes('chapter_content_by_href') && !(current && grants.includes('current_chapter_content'))) {
    return '请先在工具的「读取章节或页」中允许读取' + (current ? '当前页或指定页。' : '指定章节或页。');
  }
  if (!Number.isSafeInteger(page) || page < 1) return '请输入 PDF 的实际页码。';
  if (check.pageCount != null && page > check.pageCount)
    return `这本 PDF 共 ${check.pageCount} 页，请输入实际页码。`;
  if (!grants.includes('chapter_content_by_href') && page !== current)
    return '当前仅允许读取本页。请在工具中开启「读取指定章节或页」。';
  return imageModelIssue(model.request, check.config) ||
    (!model.request.chatTarget ? '请重新选择接收这页原图的对话模型。' : undefined);
}

// The selection is explicit, scoped to this draft and edition, and consumed
// once. Never infer consent from a question, quote, earlier message or retry.
export function usePdfOriginal(scope: string, check: Check & { model: Pick<ChatModel, 'choices'> }) {
  const [choice, setChoice] = useState<{ scope: string; page: number; target: string }>();
  const { book, model, currentCfi } = check;
  const isPdf = book?.format?.toLowerCase() === 'pdf';
  if (choice && (choice.scope !== scope || !isPdf)) setChoice(undefined);
  if (!isPdf) return;
  const target = model.request.chatTarget;
  const destination = model.choices.find(choice => choice.route === target);
  const issueFor = (page: number) => pdfOriginalIssue(check, page);
  return {
    scope,
    current: currentCfi ? decodePdfPageCfi(currentCfi) : null,
    page: choice?.page,
    pageCount: check.pageCount,
    choice,
    destination: [destination?.group, model.label].filter(Boolean).join(' · '),
    title: book.title,
    issueFor,
    issue: choice && (choice.target !== target
      ? '接收原图的模型已变化，请重新选择原页或移除。' : issueFor(choice.page)),
    attach(page: number) {
      if (target && !issueFor(page)) setChoice({ scope, page, target });
    },
    remove: () => setChoice(previous => previous === choice ? undefined : previous),
  };
}
