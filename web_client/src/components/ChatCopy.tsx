import { Check, Copy } from 'lucide-react';
import { useEffect, useRef, useState } from 'react';

export function ChatCopy({ text, code = false }: { text: string; code?: boolean }) {
  const [status, set] = useState<'copied' | 'select'>();
  const area = useRef<HTMLTextAreaElement>(null);
  const label = code ? '代码' : '回答';
  useEffect(() => {
    if (status === 'select') {
      area.current?.focus();
      area.current?.select();
    } else if (status === 'copied') {
      const timer = window.setTimeout(() => set(undefined), 1800);
      return () => window.clearTimeout(timer);
    }
  }, [status]);
  return <>
    <button type="button" className="anx-reply-copy" aria-label={'复制' + label} title={'复制' + label}
      onClick={async () => {
        try {
          await navigator.clipboard.writeText(text);
          set('copied');
        } catch {
          set('select');
          area.current?.select();
        }
      }}>
      {status === 'copied' ? <Check size={16} aria-hidden /> : <Copy size={16} aria-hidden />}
      {code && (status === 'copied' ? '已复制' : '复制')}
    </button>
    {status === 'copied' && <span role="status" className="sr-only">已复制{label}</span>}
    {status === 'select' && <div className="anx-copy-fallback">
      <small role="status">已选中内容，可直接复制。</small>
      <textarea ref={area} aria-label={'可复制的' + label} readOnly rows={3}
        value={text} onFocus={event => event.currentTarget.select()} />
      <button type="button" onClick={() => set(undefined)}>关闭</button>
    </div>}
  </>;
}
