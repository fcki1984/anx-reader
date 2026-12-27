import { describe, expect, it } from 'vitest';
import { MarkdownDraft, caret } from '../components/markdownDraft';

describe('editable Markdown', () => {
  it('keeps partially typed syntax and immediately exposes a completed heading', () => {
    let raw = '';
    for (const text of ['#', '# ', '# A']) {
      const doc = new MarkdownDraft(raw);
      const edit = doc.edit(text, caret(doc.visible.length), caret(text.length));
      raw = edit.raw;
      expect(raw).toBe(text);
    }
    const doc = new MarkdownDraft(raw);
    expect(doc.visible).toEqual('A');
    expect(doc.runs[0].heading).toBe(1);
    expect(doc.toRaw(caret(1))).toEqual(caret(3));
    expect(doc.toView(caret(3))).toEqual(caret(1));
    expect(doc.edit('B', { start: 0, end: 1, direction: 'backward' }, caret(1)).raw).toBe('# B');
    expect(doc.edit('## A', { start: 0, end: 1 }, caret(4)).raw).toBe('## A');
  });
  it('maps all native styles, emoji and backward selections', () => {
    const raw = '## C\n- **粗体** *斜体*\n> 引用 🐳\n1. 条目\n~~删除~~ __B__ _I_';
    const doc = new MarkdownDraft(raw);
    expect(doc.visible).toBe('C\n• 粗体 斜体\n│ 引用 🐳\n1. 条目\n删除 B I');
    expect(doc.runs.filter((r) => r.inline === 'bold').map((r) => r.text)).toEqual(['粗体', 'B']);
    expect(doc.runs.find((r) => r.text === ' 引用 🐳')?.quote).toBe(true);
    expect(doc.runs.some((r) => r.inline === 'strike')).toBe(true);
    const ime = new MarkdownDraft('🐳 **中文**');
    const range = { start: 3, end: 5, direction: 'backward' } as const;
    expect(ime.toRaw(range)).toEqual({ ...range, start: 5, end: 7 });
    expect(ime.toView(ime.toRaw(range))).toEqual(range);
    expect(ime.edit('🐳 中文输入', caret(5), caret(7), caret(7)).raw).toBe('🐳 **中文输入**');
    expect(ime.edit('🐳 中文输入', caret(5), caret(7)).raw).toBe('🐳 **中文**输入');
  });
  it('leaves escaped text and fenced code literal and treats input as plain text', () => {
    const raw = '`# A`\n```md\n# A\n**literal**\n```\n\\# A \\*plain\\*\n## B';
    const doc = new MarkdownDraft(raw);
    expect(doc.visible).toBe('# A\n# A\n**literal**\n# A *plain*\nB');
    expect(doc.runs.filter((r) => r.inline === 'code').map((r) => r.text)).toEqual([
      '# A',
      '# A\n**literal**',
    ]);
    expect(new MarkdownDraft(raw, true).visible).toBe(raw);
    expect(new MarkdownDraft('```\n**literal**').visible).toBe('```\n**literal**');
    expect(new MarkdownDraft('<img src="https://invalid">').visible).toBe('<img src="https://invalid">');
  });
  it('keeps delimiters balanced while replacing, erasing, joining or crossing a span', () => {
    const doc = new MarkdownDraft('前 **甲乙** 后');
    expect(doc.edit('前 新 后', { start: 2, end: 4 }, caret(3)).raw).toBe('前 **新** 后');
    expect(doc.edit('前  后', { start: 2, end: 4 }, caret(2)).raw).toBe('前  后');
    expect(doc.edit('乙 后', { start: 0, end: 3 }, caret(0)).raw).toBe('**乙** 后');
    expect(doc.edit('前 甲', { start: 3, end: 6 }, caret(3)).raw).toBe('前 **甲**');
    expect(new MarkdownDraft('甲\n## 乙').edit('甲乙', caret(2), caret(1)).raw).toBe('甲乙');
    expect(new MarkdownDraft('A**A**A').edit('AA', caret(2), caret(1)).raw).toBe('AA');
  });
});
