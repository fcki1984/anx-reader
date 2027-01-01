declare module '*/foliate-js/src/heading-matcher.js' {
  export function headingMatcher(url: string, pattern: RegExp): {
    close(): void;
    match(labels: string[]): Promise<boolean[]>;
  };
}
