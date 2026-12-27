import type { TocItem } from './foliateBridge';
export type ChapterRule = {
  id: string;
  name: string;
  pattern: string;
  samples: string[];
  multiLine: boolean;
  caseSensitive: boolean;
  isBuiltin: boolean;
};
export type OutlineRow = { label: string; href: string; position?: string; rank: number; fraction: number };
export type Outline = { name: string; rows: OutlineRow[] };
export function outlineTree(rows: OutlineRow[]) {
  const roots: TocItem[] = [];
  const path: { rank: number; node: TocItem }[] = [];
  for (const [index, row] of rows.entries()) {
    while (path.length && path.at(-1)!.rank >= row.rank) path.pop();
    const node: TocItem = {
      id: index,
      label: row.label,
      href: row.href,
      startPercentage: row.fraction,
      level: path.length + 1,
      subitems: [],
    };
    (path.at(-1)?.node.subitems ?? roots).push(node);
    path.push({ rank: row.rank, node });
  }
  return roots;
}

// Keep these five built-ins in step with chapter_split_presets.dart.
const space = String.raw`[ \t\u00a0　]`;
const number = '[0-9０-９一二三四五六七八九十零〇百千万萬两兩壹貳贰參叁肆伍陸陆柒捌玖拾佰仟]+';
const eastern =
  '第' +
  space +
  '*' +
  number +
  space +
  '*[章卷巻回节節部篇编編话話幕]|[卷巻]' +
  space +
  '*' +
  number +
  '|[上中下][卷巻篇部]|序章?|序言|序幕|前言|前[记記]|楔子|引子|引言|导言|導言|[后後][记記]|尾[声聲]|[终終]章|跋|附[录錄]|まえがき|あとがき|プロローグ|エピローグ|(?:제' +
  space +
  '*)?[0-9０-９일이삼사오육칠팔구십백천]+' +
  space +
  '*[장절부권화]|프롤로그|에필로그|머리말|맺음말';
const western = String.raw`chap(?:ter)?\.?|ch\.|vol(?:ume)?\.?|book|bk\.?|part|section|chapitre|partie|livre|tome|kapitel|teil|band|buch|cap[ií]tulo|capitolo|parte|libro|livro|глава|часть|том|книга|hoofdstuk|rozdział`;
const mixed =
  '^' +
  space +
  '*(?:(?:' +
  eastern +
  '|(?:' +
  western +
  ')' +
  space +
  '*(?:[0-9０-９]+|[ivxlcdm]{1,15}|[Ⅰ-Ⅻⅰ-ⅻ]+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve))' +
  String.raw`(?:[ \t\u00a0　：:、.．·—–-].*)?|(?:prologue|epilogue|foreword|preface|introduction|afterword)` +
  space +
  '*(?:[:：—–-].*)?)$';
export const presets: ChapterRule[] = [
  ['default_chapter_rule', '多语言混合', mixed],
  [
    'cn_only_numeric',
    '第几章',
    String.raw`^\s*第[一二三四五六七八九十零〇百千万两0123456789]+章(?:[ ：:.-].*)?$`,
  ],
  [
    'cn_sections',
    '节、回、篇',
    String.raw`^[ 　\t]*第[一二三四五六七八九十零〇百千万萬两兩0-9０-９]+[节節回篇](?:[ 　\t：:.、—-].*)?$`,
  ],
  ['en_chapter_number', '英文 Chapter', String.raw`^\s*chapter\s+\d+(?:[ .:-].*)?$`],
  ['en_volume_number', '英文 Volume / Book', String.raw`^\s*(volume|book)\s+\d+(?:[ .:-].*)?$`],
].map(([id, name, pattern]) => ({
  id,
  name,
  pattern,
  isBuiltin: true,
  multiLine: true,
  caseSensitive: false,
  samples: [],
}));
