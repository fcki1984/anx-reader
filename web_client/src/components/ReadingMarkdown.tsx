import { useContext } from 'react';
import { chatPre, bookChatPre } from './ChatCode';
import { ChatFormatContext } from './chatFormat';
import { nativeExternalLink } from '../nativeHost';
import ReactMarkdown from 'react-markdown';
import { BookMarkdownSource, bookBlocks } from './BookMarkdown';
import remarkGfm from 'remark-gfm';

// Book extracts and generated Markdown must never load external resources
// simply by being displayed. Keep the text of unsupported links and images.
export function ReadingMarkdown({ text, book = false, preview = false }: {
  text: string; book?: boolean; preview?: boolean;
}) {
  const format = useContext(ChatFormatContext);
  if (preview && format && !format.markdownPreview) return <div className="anx-chat-raw">{text}</div>;
  const content = (
    <div className="anx-reading-markdown min-w-0 whitespace-normal break-words leading-relaxed [&_p]:whitespace-pre-wrap [&_p+p]:mt-2 [&_h1]:text-xl [&_h2]:text-lg [&_h3]:text-base [&_:is(h1,h2,h3,h4,h5,h6)]:font-semibold [&_:is(h1,h2,h3,h4,h5,h6)]:my-2 [&_ul]:list-disc [&_ol]:list-decimal [&_:is(ul,ol)]:pl-5 [&_blockquote]:my-2 [&_blockquote]:border-l-2 [&_blockquote]:pl-3 [&_pre]:overflow-x-auto [&_pre]:rounded-lg [&_pre]:bg-black/5 [&_pre]:p-2 [&_code]:font-mono [&_table]:block [&_table]:overflow-x-auto [&_:is(td,th)]:border [&_:is(td,th)]:p-1">
      <ReactMarkdown
        remarkPlugins={[remarkGfm]}
        skipHtml
        components={{
          ...(book && bookBlocks),
          ...(format && { pre: book ? bookChatPre : chatPre }),
          img: ({ alt }) => <span>{alt}</span>,
          a: ({ href, children }) =>
            href && /^https?:\/\//i.test(href) ? (
              <a className="underline" href={href} target="_blank" rel="noopener noreferrer" onClick={nativeExternalLink}>
                {children}
              </a>
            ) : (
              <span>{children}</span>
            ),
        }}
      >
        {text}
      </ReactMarkdown>
    </div>
  );
  return book ? <BookMarkdownSource.Provider value={text}>{content}</BookMarkdownSource.Provider> : content;
}
