import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Link } from 'react-router-dom';
import { requestJson } from '../api/client';
import type { AiSession } from '../api/types';
import { chatParams, type ChatTarget } from '../components/conversationSearch';
import { discussionMatches, overlaps, type Passage, type PassageQuestion } from './passageDiscussions';
import { decodePdfSelectionAnchor } from './locators';
import { ReferenceDialog } from './ReferenceDialog';

type Props = {
  bookKey: string;
  fileSha256?: string | null;
  passages: Passage[];
  sessions?: AiSession[];
  select?: (session: AiSession, target: ChatTarget) => void;
};

export function PassageDiscussions(props: Props) {
  if (!props.bookKey || !props.fileSha256 || !props.passages.some(p => overlaps(p.locator))) return null;
  return <CurrentDiscussions {...props} fileSha256={props.fileSha256} />;
}

function CurrentDiscussions({ bookKey, fileSha256, passages, sessions, select }: Props & { fileSha256: string }) {
  const [open, setOpen] = useState(false);
  const [limit, setLimit] = useState(20);
  const native = passages.find(p => p.nativePage);
  const page = native && decodePdfSelectionAnchor(native.locator)?.startPage;
  const params = new URLSearchParams({ bookKey, fileSha256 });
  if (page) params.set('page', String(page));
  const history = useQuery({
    queryKey: ['aiSessions', 'passageDiscussions', bookKey, fileSha256, page],
    queryFn: ({signal}) => requestJson<{questions: PassageQuestion[]}>('/api/ai/passage-discussions?' + params, {signal}),
    staleTime: 30000,
  });
  if (history.isError || !Array.isArray(history.data?.questions)) return null;
  const hits = discussionMatches(history.data.questions, passages);
  if (!hits.length) return null;
  return <>
    <button type="button" className="mx-3 min-h-9 shrink-0 self-start text-sm text-[var(--anx-primary)] underline"
      onClick={() => setOpen(true)}>相关讨论 {hits.length}</button>
    {open && <ReferenceDialog title="相关讨论" onClose={() => setOpen(false)}>
      <div className="min-h-0 overflow-y-auto overscroll-contain [overflow-wrap:anywhere]">
        {hits.slice(0, limit).map(q => {
          const session = !q.archived && sessions?.find(s => s.id === q.sessionId);
          return <div key={JSON.stringify([q.sessionId,q.messageId])} className="border-t py-2">
            <strong>{q.snippet || '查看提问'}</strong>
            <span className="block text-xs">{q.title || '新对话'} · 第 {q.turn} 轮 · 提问 v{q.version}
              {q.archived && ' · 已归档'}</span>
            {(q.answers.length ? q.answers : [undefined]).map(answer => {
              const target = { messageId: q.messageId, answerId: answer?.answerId };
              const label = answer ? '回答 v' + answer.version : '打开提问';
              const className = "inline-flex min-h-11 items-center pr-4 text-[var(--anx-primary)] underline";
              return select && session && session.messages.some(m => m.id === (answer?.answerId ?? q.messageId))
                ? <button className={className} type="button" key={label} onClick={() => {
                    setOpen(false);
                    select(session, target);
                  }}>{label}</button>
                : <Link className={className} key={label} state={{ fromPassage: true }}
                    to={'/ai?' + chatParams({ id: q.sessionId }, target)}>{label}</Link>;
            })}
          </div>;
        })}
        {limit < hits.length && <button className="min-h-11 underline" onClick={() => setLimit(limit + 20)}>
          继续查看（剩余 {hits.length - limit} 条）</button>}
      </div>
    </ReferenceDialog>}
  </>;
}
