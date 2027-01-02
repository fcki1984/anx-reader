import { ChevronsDownUp, ChevronsUpDown, Expand, X } from 'lucide-react';
import { useContext, useRef, useState } from 'react';
import type { Components } from 'react-markdown';
import { ChatFormatContext, defaultFormat } from './chatFormat';
import { ChatCopy } from './ChatCopy';
import { useTurnDisclosure } from './turnBlocks';
import CodeColors from './CodeColors';

function Code({ text, language, book }: { text: string; language: string; book: boolean }) {
  const { foldCode, highlightCode, wrapCode } = useContext(ChatFormatContext) ?? defaultFormat;
  const { ref, open, preview, show } = useTurnDisclosure(!foldCode);
  const dialog = useRef<HTMLDialogElement>(null);
  const [full, setFull] = useState(false);
  const shown = (expanded: boolean) => <pre tabIndex={0} data-wrap={wrapCode && !expanded}
    hidden={!expanded && !open} data-turn-findable="">
    <code>{(expanded || open && !preview) && highlightCode && language && !/^(?:text|plain(?:text)?|txt)$/i.test(language)
      ? <CodeColors language={language.toLowerCase()} text={text} />
      : text}</code>
  </pre>;
  return <div ref={ref} className="anx-chat-code" data-turn-folded={!open || undefined}>
    <div className="anx-code-toolbar" data-turn-skip="">
      <span>{language || 'text'}</span>
      <button type="button" aria-expanded={open} aria-label={open ? '折叠代码块' : '展开代码块'}
        onClick={() => show(!open)}>
        {open ? <ChevronsDownUp size={15} /> : <ChevronsUpDown size={15} />}{open ? '折叠' : '展开'}
      </button>
      <ChatCopy text={text} code />
      {book && <button type="button" aria-label="展开代码或字符图" title="全屏查看"
        onClick={() => { dialog.current?.showModal(); setFull(true); }}>
        <Expand size={15} />
      </button>}
    </div>
    {shown(false)}
    {book && <dialog ref={dialog} aria-label="代码或字符图" className="anx-book-block-dialog"
      onClose={() => setFull(false)}>
      <div className="flex items-center justify-between gap-2 text-base">
        <strong>{language || '代码或字符图'}</strong>
        <button type="button" className="grid size-11 place-items-center" aria-label="关闭代码或字符图"
          onClick={() => dialog.current?.close()}><X size={20} /></button>
      </div>
      {full && shown(true)}
    </dialog>}
  </div>;
}

function pre(book: boolean): NonNullable<Components['pre']> {
  return function CodeBlock({ node, children }) {
    const fold = useContext(ChatFormatContext)?.foldCode;
    const child = node?.children[0];
    const value = child?.type === 'element' && child.tagName === 'code' ? child : null;
    const text = value?.children[0];
    if (!value || text?.type !== 'text') return <pre>{children}</pre>;
    const names = value.properties.className;
    const language = Array.isArray(names) ? String(names.find(n => String(n).startsWith('language-')) ?? '').slice(9) : '';
    // react-markdown appends one newline to non-empty code. Preserve real
    // blank lines and indentation when copying or displaying the sample.
    return <Code key={String(fold)} text={text.value.replace(/\n$/, '')} language={language} book={book} />;
  };
}
export const chatPre = pre(false);
export const bookChatPre = pre(true);
