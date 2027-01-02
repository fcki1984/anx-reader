import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

// Retain the old helper export for scripts which load both Web versions.
export { revealReaderToolbar as pinPdfToolbar };
export async function pdfTool(page, title) {
  await revealReaderToolbar(page);
  const control = page.getByTitle(title, { exact: true });
  if (title === '顺时针旋转 90°') {
    await page.getByTitle('阅读设置', { exact: true }).click();
    await control.click();
    await page.getByRole('button', { name: '关闭 PDF 面板' }).click();
  } else {
    await control.click();
  }
}

export async function setPdfLayout(page, layout) {
  await pdfTool(page, '阅读设置');
  await page.locator('[data-pdf-tool="layout"]').selectOption(layout);
  await page.getByRole('button', { name: '关闭 PDF 面板' }).click();
}
