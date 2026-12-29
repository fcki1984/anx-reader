import { type Ref, useMemo, useRef } from 'react';
import { TtsControlBar } from './TtsControlBar';

type Highlight = { page: number; start: number; end: number };
interface Props {
  closing?: boolean;
  page: number;
  total: number;
  goToPage: (p: number) => void;
  readPage: (p: number) => Promise<string | { text: string; native: boolean }>;
  onHighlight?: (range: Highlight | null) => void;
  narrating?: { current: boolean };
  initialOffset?: number;
  textRevision?: string;
  onClose: () => void;
  backRef?: Ref<() => void>;
}

export function splitPdfSentences(text: string) {
  const result: { start: number; end: number; text: string }[] = [];
  let cursor = 0;
  const emit = (end: number) => {
    const original = text.slice(cursor, end);
    const trimmed = original.trim();
    if (trimmed) {
      const start = cursor + original.indexOf(trimmed);
      result.push({
        start,
        end: start + trimmed.length,
        text: trimmed.replace(/\s+/gu, ' '),
      });
    }
    cursor = end;
  };
  for (const match of text.matchAll(/[。！？!?]+|(?<=\.)\s+|\n\s*\n+/gu)) emit(match.index + match[0].length);
  emit(text.length);
  return result;
}

export function pdfNarration(props: () => Props) {
  let page = 0,
    index = -1,
    generation = 0;
  let native = false;
  let sentences: ReturnType<typeof splitPdfSentences> = [];
  function show() {
    const { start, end, text } = sentences[index];
    props().onHighlight?.(native ? { page, start, end } : null);
    return text;
  }
  async function load(target: number, step: 1 | -1, offset = 0, last = false) {
    const request = ++generation;
    for (let skipped = 0; skipped < 20 && target >= 1 && target <= props().total; skipped++, target += step) {
      const data = await props().readPage(target);
      if (request !== generation) return '';
      const lines = splitPdfSentences(typeof data === 'string' ? data : data.text);
      if (!lines.length) continue;
      page = target;
      native = typeof data !== 'string' && data.native;
      sentences = lines;
      index = last
        ? lines.length - 1
        : skipped
          ? 0
          : Math.max(
              0,
              lines.findIndex((line) => line.end > offset),
            );
      if (props().page !== page) props().goToPage(page);
      return show();
    }
    return '';
  }
  const here = () => load(props().page, 1);
  return {
    ttsHere: here,
    ttsFromCfi: (offset: string) => load(props().page, 1, Number(offset)),
    ttsNext: async () => {
      if (!sentences.length) return here();
      if (index + 1 >= sentences.length) return load(page + 1, 1);
      index++;
      return show();
    },
    ttsPrev: async () => {
      if (!sentences.length) return here();
      if (index === 0) return load(page - 1, -1, 0, true);
      index--;
      return show();
    },
    ttsNextSection: () => load((page || props().page) + 1, 1),
    ttsPrevSection: () => load((page || props().page) - 1, -1),
    ttsStop: async () => {
      generation++;
      page = 0;
      sentences = [];
      props().onHighlight?.(null);
    },
    accepts: (number: number) => page === number,
  };
}

export function PdfTtsControl(props: Props) {
  const current = useRef(props);
  const manuallyMoved = props.page !== current.current.page;
  // Do not continue speaking buffered sentences from a superseded page.
  const textChanged = !manuallyMoved && current.current.textRevision !== undefined &&
    props.textRevision !== current.current.textRevision;
  current.current = props;
  const revision = useRef(0);
  const active = useRef<ReturnType<typeof pdfNarration> | null>(null);
  if (textChanged || (manuallyMoved && !active.current?.accepts(props.page))) revision.current++;
  const bridge = useMemo(() => pdfNarration(() => current.current), [revision.current]);
  active.current = bridge;
  return (
    <TtsControlBar
      key={revision.current}
      bridge={bridge}
      backRef={props.backRef}
      closing={props.closing}
      section="页"
      narrating={props.narrating}
      onClose={props.onClose}
      initialCfi={revision.current === 0 ? props.initialOffset?.toString() : undefined}
    />
  );
}
