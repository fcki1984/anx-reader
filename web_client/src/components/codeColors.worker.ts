import { common, createLowlight } from 'lowlight';

const lexer = createLowlight(common);
type Tokens = ReturnType<typeof lexer.highlight>['children'];
export type CodeSample = { text: string; language: string };
export type CodeMark = [style: string, start: number, end: number];

const palette = {
  keyword: ['keyword', 'type', 'literal', 'selector-tag', 'doctag'],
  string: ['string', 'regexp', 'attr', 'addition'],
  number: ['number', 'title', 'name', 'built_in', 'symbol'],
  comment: ['comment', 'quote'],
  deletion: ['deletion', 'variable', 'tag'],
};
const styles = new Map(Object.entries(palette).flatMap(([style, names]) =>
  names.map(name => ['hljs-' + name, style] as const)));

// Parse the entire sample for multiline syntax. Only send offsets and known
// styles back, never HTML or a second copy of the user's code.
function marks({ language, text }: CodeSample) {
  if (!lexer.registered(language)) return null;
  let at = 0;
  const result: CodeMark[] = [];
  function walk(tokens: Tokens, inherited?: string) {
    for (const token of tokens) {
      if (token.type === 'text') {
        const end = at + token.value.length;
        if (inherited && end > at) result.push([inherited, at, end]);
        at = end;
      } else if (token.type === 'element') {
        const classes = token.properties.className;
        const own = Array.isArray(classes) && classes.map(name => styles.get(String(name))).find(Boolean);
        walk(token.children, own || inherited);
      }
    }
  }
  walk(lexer.highlight(language, text).children);
  return at === text.length && result.length ? result : null;
}

self.onmessage = ({ data }: MessageEvent<CodeSample>) => {
  try {
    self.postMessage(marks(data));
  } catch {
    self.postMessage(null);
  }
};
