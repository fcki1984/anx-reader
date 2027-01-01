declare module '*/foliate-js/src/epubcfi.js' {
  type Path = { index: number; offset?: number }[][];
  type Range = { parent: Path; start: Path; end: Path };
  export function parse(cfi: string): Path | Range;
  export function collapse(range: Range, end?: boolean): Path;
  export function compare(a: Path, b: Path): number;
}
