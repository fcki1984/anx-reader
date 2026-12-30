import { Expand, X } from 'lucide-react';
import { createContext, useContext, useRef, useState, type ReactNode } from 'react';
import type { Components } from 'react-markdown';
import './bookMarkdown.css';

// Markdown folds leading spaces on continuation lines. For an unfenced text
// diagram recover that paragraph from the original message before displaying it.
export const BookMarkdownSource = createContext('');

function Block({ label, children }: { label: string; children: ReactNode }) {
  const ref = useRef<HTMLDialogElement>(null);
  const [open, setOpen] = useState(false);
  return (
    <div className="anx-book-block">
      <button
        type="button"
        aria-label={'展开' + label}
        className="ml-auto flex min-h-10 select-none items-center gap-1.5 rounded-lg px-2 text-sm text-[var(--anx-primary)]"
        onClick={() => {
          ref.current?.showModal();
          setOpen(true);
        }}
      >
        <Expand size={15} />
        展开
      </button>
      <div className="anx-book-block-scroll" tabIndex={0}>
        {children}
      </div>
      <dialog
        ref={ref}
        aria-label={label}
        onCancel={(event) => event.currentTarget.close()}
        onClose={() => setOpen(false)}
        className="anx-book-block-dialog"
      >
        <div className="flex items-center justify-between gap-2 text-base">
          <strong>{label}</strong>
          <button
            type="button"
            className="grid size-11 place-items-center rounded-full"
            onClick={() => ref.current?.close()}
            aria-label={'关闭' + label}
          >
            <X size={20} />
          </button>
        </div>
        {open && (
          <div className="anx-book-block-scroll" tabIndex={0}>
            {children}
          </div>
        )}
      </dialog>
    </div>
  );
}

const paragraph: Components['p'] = function Paragraph({ node, children, ...props }) {
  const source = useContext(BookMarkdownSource);
  const range = node?.position;
  if (range && range.start.line !== range.end.line) {
    const text = source.slice(range.start.offset, range.end.offset);
    const lines = text
      .split('\n')
      .filter((line) => /[┌┐└┘├┤┬┴┼│╔╗╚╝╠╣╦╩╬║┣┗┏┓┛┃]|[+|][-+=]{2}|\|.*\||[-=]{2,}>|<[-=]{2,}/.test(line));
    if (lines.length >= 2)
      return (
        <Block label="字符图">
          <pre>{text}</pre>
        </Block>
      );
  }
  return <p {...props}>{children}</p>;
};

export const bookBlocks: Components = {
  p: paragraph,
  pre: ({ node: _, children, ...props }) => (
    <Block label="代码或字符图">
      <pre {...props}>{children}</pre>
    </Block>
  ),
  table: ({ node: _, children, ...props }) => (
    <Block label="表格">
      <table {...props}>{children}</table>
    </Block>
  ),
};
