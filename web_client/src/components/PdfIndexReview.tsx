import { useState } from 'react';
import { Link } from 'react-router-dom';
import { libraryUrl } from '../api/client';
import type { IndexBook } from '../api/indexCatalog';
import { encodePdfPageCfi } from '../reader/locators';

const reasons = { empty: '未提取到文字', sparse: '文字较少', partial: '仅局部校正' };
type Reason = keyof typeof reasons;
const action = 'px-1.5 py-1 text-[var(--anx-primary)] underline underline-offset-2';

function PageLinks({
  ranges,
  show,
}: {
  ranges: NonNullable<IndexBook['ranges']>;
  show: (page: number) => void;
}) {
  const [limit, setLimit] = useState(24);
  const pages: number[] = [];
  let total = 0;
  for (const [first, last] of ranges) {
    total += last - first + 1;
    for (let page = first; pages.length < limit && page <= last; page++) pages.push(page);
  }
  return (
    <div className="flex flex-wrap items-baseline">
      {pages.map((page) => (
        <button type="button" className={action} key={page} onClick={() => show(page)}>
          第 {page} 页
        </button>
      ))}
      {total > pages.length && (
        <button type="button" className={action} onClick={() => setLimit((n) => n + 24)}>
          显示更多（剩余 {total - pages.length} 页）
        </button>
      )}
    </div>
  );
}

export function PdfIndexReview({ book }: { book: IndexBook }) {
  const [page, setPage] = useState(0);
  const [failed, setFailed] = useState(false);
  const [outside, setOutside] = useState(false);
  const { bookKey, fileSha256: sha, ranges } = book;
  if (!sha || !ranges?.length) return null;
  const active = ranges.find(([start, end]) => page >= start && page <= end);
  const show = (next: number) => {
    setOutside(false);
    setFailed(false);
    setPage(next);
  };
  const path = encodeURIComponent(bookKey);
  const params = new URLSearchParams({ cfi: encodePdfPageCfi(page), review: '1', sha });
  return (
    <section
      className="col-span-full space-y-1 rounded-xl bg-[var(--anx-surface)] p-2 text-sm"
      aria-label={book.title + ' PDF 核对'}
    >
      {(Object.keys(reasons) as Reason[]).map((reason) => {
        const group = ranges.filter((range) => range[2] === reason);
        return group.length ? (
          <div className="flex flex-wrap items-baseline gap-x-2" key={reason}>
            <span className="text-xs opacity-80">{reasons[reason]}</span>
            <PageLinks ranges={group} show={show} />
          </div>
        ) : null;
      })}
      {(book.gapPages ?? 0) > 24 && (
        <form
          className="flex flex-wrap items-center gap-2 text-xs"
          onSubmit={(event) => {
            event.preventDefault();
            const next = Number(new FormData(event.currentTarget).get('page'));
            if (ranges.some(([a, b]) => a <= next && next <= b)) show(next);
            else setOutside(true);
          }}
        >
          <label>
            跳到待核对页
            <input type="number" name="page" className="ml-1 w-20 rounded-lg border p-1.5" min={1} required />
          </label>
          <button type="submit" className={action}>
            预览
          </button>
          {outside && <span role="alert">该页不在待核对清单内。</span>}
        </form>
      )}
      {active && (
        <div className="space-y-2 border-t border-[var(--anx-outline-variant)] pt-2">
          <div className="flex flex-wrap items-center gap-x-3">
            <strong>
              第 {page} 页 · {reasons[active[2]]}
            </strong>
            <button type="button" className={action} onClick={() => show(0)}>
              收起预览
            </button>
            <Link to={'/read/' + path + '?' + params} className={action}>
              在原书中核对
            </Link>
            {page > active[0] && (
              <button type="button" className={action} onClick={() => show(page - 1)}>
                上一页
              </button>
            )}
            {page < active[1] && (
              <button type="button" className={action} onClick={() => show(page + 1)}>
                下一页
              </button>
            )}
          </div>
          <p className="text-xs opacity-75">预览不改变阅读进度。进入原书后可确认无误、补字或重新识别。</p>
          {failed ? (
            <p role="alert">无法预览，请检查连接和原件版本后重试。</p>
          ) : (
            <img
              key={page}
              className="mx-auto max-h-[clamp(10rem,55dvh_-_8rem,28rem)] max-w-full"
              alt={`第 ${page} 页预览`}
              src={libraryUrl(`/api/pdf/${path}/thumbnail/${page}?sha=${encodeURIComponent(sha)}`)}
              onLoad={(event) => event.currentTarget.scrollIntoView?.({ block: 'nearest' })}
              onError={() => setFailed(true)}
            />
          )}
        </div>
      )}
    </section>
  );
}
