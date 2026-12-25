import React, { useState } from 'react';
import { Check, Copy, X } from 'lucide-react';

interface ExcerptShareModalProps {
  bookTitle: string;
  author: string;
  chapter: string;
  quote: string;
  onClose: () => void;
}

export function ExcerptShareModal({
  bookTitle,
  author,
  chapter,
  quote,
  onClose,
}: ExcerptShareModalProps) {
  const [copied, setCopied] = useState(false);

  const formattedText = `「${quote}」\n\n—— ${bookTitle}${author ? ` · ${author}` : ''}${chapter ? `（${chapter}）` : ''}`;

  const handleCopy = async () => {
    await navigator.clipboard.writeText(formattedText);
    setCopied(true);
    setTimeout(() => setCopied(false), 1800);
  };

  return (
    <div
      className="fixed inset-0 z-50 flex items-center justify-center bg-black/50 p-4 backdrop-blur-xs"
      onClick={onClose}
    >
      <div
        className="anx-panel w-full max-w-md overflow-hidden p-5 shadow-2xl"
        onClick={(e) => e.stopPropagation()}
      >
        <div className="mb-3 flex items-center justify-between">
          <span className="font-semibold text-[16px]">摘录分享卡</span>
          <button
            type="button"
            onClick={onClose}
            className="flex h-8 w-8 items-center justify-center rounded-full hover:opacity-75"
          >
            <X size={18} />
          </button>
        </div>

        <div
          className="rounded-2xl border p-6"
          style={{
            backgroundColor: 'var(--anx-paper)',
            color: 'var(--anx-ink)',
            borderColor: 'var(--anx-outline-variant)',
          }}
        >
          <div className="font-serif text-[32px] leading-none opacity-30">“</div>
          <p className="mt-1 whitespace-pre-wrap font-serif text-[16px] leading-8">
            {quote}
          </p>
          <div
            className="mt-6 border-t pt-3 text-[13px]"
            style={{ borderColor: 'var(--anx-outline-variant)' }}
          >
            <div className="font-semibold">{bookTitle}</div>
            <div className="mt-0.5 opacity-75">
              {[author, chapter].filter(Boolean).join(' · ')}
            </div>
          </div>
        </div>

        <div className="mt-4 flex justify-end gap-2">
          <button
            type="button"
            onClick={onClose}
            className="rounded-xl px-4 py-2 text-[14px]"
          >
            关闭
          </button>
          <button
            type="button"
            onClick={() => void handleCopy()}
            className="flex items-center gap-1.5 rounded-xl px-4 py-2 font-medium text-[14px]"
            style={{
              backgroundColor: 'var(--anx-primary)',
              color: 'var(--anx-on-primary)',
            }}
          >
            {copied ? <Check size={16} /> : <Copy size={16} />}
            {copied ? '已复制摘录' : '复制摘录文本'}
          </button>
        </div>
      </div>
    </div>
  );
}
