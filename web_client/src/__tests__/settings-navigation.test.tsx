import { act } from 'react';
import { createRoot } from 'react-dom/client';
import { MemoryRouter } from 'react-router-dom';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { SettingsDirectory, AiDirectory, AdvancedDirectory, useSettingsRoute } from '../components/SettingsDirectory';
import { ToolDefaults } from '../components/ToolPermissions';
import { BookChatDisplaySettings } from '../components/ChatDisplay';

beforeEach(() => {
  vi.stubGlobal('IS_REACT_ACT_ENVIRONMENT', true);
});
afterEach(() => {
  vi.unstubAllGlobals();
  localStorage.clear();
});
function Directory() {
  const route = useSettingsRoute();
  return (
    <>
      <SettingsDirectory route={route} archive={false} />
      <div ref={route.scroller}>
        <button title={route.backLabel} onClick={route.back}>返回</button>
        {route.section === 'advanced' && !route.advanced && <AdvancedDirectory route={route} />}
        <h2>{route.heading}</h2>
        {route.section === 'ai' && !route.item && <AiDirectory route={route} />}
      </div>
    </>
  );
}

it('opens the six AI sections from settings and restores the list on return', async () => {
  const el = document.createElement('main');
  const root = createRoot(el);
  const click = async (label: string) =>
    act(async () => {
      [...el.querySelectorAll('button')]
        .find((b) => (b.getAttribute('aria-label') || b.textContent) === label)!
        .click();
    });
  try {
    await act(async () =>
      root.render(
        <MemoryRouter initialEntries={['/settings']}>
          <Directory />
        </MemoryRouter>,
      ),
    );
    expect([...el.querySelectorAll('nav button')].map((b) => b.getAttribute('aria-label'))).toEqual([
      '外观',
      '阅读',
      '漫画阅读',
      '同步',
      '朗读',
      '翻译',
      '文字识别（OCR）',
      'AI 设置',
      '书籍索引与检索',
      '存储',
      '高级',
    ]);
    await click('AI 设置');
    expect([...el.querySelectorAll('h3')].map((h) => h.textContent)).toEqual([
      'AI 服务',
      'AI 伴读体验',
      'AI 会话设置',
      '系统提示词',
      '技能',
      'AI 工具',
    ]);
    const scroller = el.querySelector('nav + div')!;
    scroller.scrollTop = 320;
    scroller.dispatchEvent(new Event('scroll'));
    await click('按场景指定模型');
    expect(el.querySelector('h2')?.textContent).toBe('按场景指定模型');
    expect(scroller.scrollTop).toBe(0);
    await click('返回');
    expect(scroller.scrollTop).toBe(320);
    expect(el.querySelector('h2')?.textContent).toBe('AI 设置');
    for (const title of ['AI 会话管理', '伴读角色（系统提示词）', '记忆库', '技能管理', 'AI 会话设置']) {
      await click(title);
      expect(el.querySelector('h2')?.textContent).toBe(title);
      await click('返回');
      expect(el.querySelector('h2')?.textContent).toBe('AI 设置');
      expect(scroller.scrollTop).toBe(320);
    }
    await click('返回');
    expect(el.querySelector('h2')?.textContent).toBe('外观');
  } finally {
    await act(async () => root.unmount());
  }
});

it('keeps book layout settings across visits and preserves skills on tool reset', async () => {
  const el = document.createElement('main');
  const root = createRoot(el);
  const choose = (label: string, value: string) =>
    act(() => {
      const select = el.querySelector<HTMLSelectElement>('select[aria-label="' + label + '"]')!;
      select.value = value;
      select.dispatchEvent(new Event('change', { bubbles: true }));
    });
  vi.stubGlobal('confirm', () => true);
  try {
    act(() => root.render(<BookChatDisplaySettings />));
    choose('书内对话显示模式', 'split');
    choose('面板位置', 'bottom');
    act(() => root.render(<ToolDefaults skills />));
    choose('阅读技能默认权限', 'off');
    act(() => root.render(<ToolDefaults />));
    expect(el.textContent).not.toContain('阅读技能');
    choose('查看书架默认权限', 'on');
    act(() => el.querySelector('button')!.click());
    expect(el.querySelector<HTMLSelectElement>('[aria-label="查看书架默认权限"]')!.value).toBe('ask');
    act(() => root.render(<ToolDefaults skills />));
    expect(el.querySelector('select')!.value).toBe('off');
    act(() => root.render(<BookChatDisplaySettings />));
    expect([...el.querySelectorAll('select')].map((s) => s.value)).toEqual(['split', 'bottom']);
    choose('书内对话显示模式', 'popup');
    expect(el.querySelector('[aria-label="面板位置"]')).toBeNull();
  } finally {
    act(() => root.unmount());
  }
});

it('keeps scan bookmarks, scan import and logs under Advanced with a working return path', async () => {
  const el = document.createElement('main');
  const root = createRoot(el);
  const click = async (label: string) => act(async () => el.querySelector<HTMLButtonElement>(label)!.click());
  try {
    await act(async () =>
      root.render(<MemoryRouter initialEntries={['/settings?section=scan']}><Directory /></MemoryRouter>),
    );
    expect(el.querySelector('h2')?.textContent).toBe('扫描导入');
    expect(el.querySelector('nav [aria-pressed=true]')?.getAttribute('aria-label')).toBe('高级');
    for (const title of ['日志', '扫描导入']) {
      await click('button[title="返回高级"]');
      expect(el.querySelector('h2')?.textContent).toBe('高级');
      await click('button[aria-label="' + title + '"]');
      expect(el.querySelector('h2')?.textContent).toBe(title);
    }
    await click('button[title="返回高级"]');
    await click('button[title="返回设置"]');
    expect(el.querySelector('h2')?.textContent).toBe('外观');
  } finally {
    await act(async () => root.unmount());
  }
});
