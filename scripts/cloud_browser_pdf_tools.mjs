import { revealReaderToolbar } from './cloud_browser_reader_tools.mjs';

// Retain the old helper export for scripts which load both Web versions.
export { revealReaderToolbar as pinPdfToolbar };
export async function pdfTool(page, title) {
  await revealReaderToolbar(page);
  const control = page.getByTitle(title, { exact: true });
  if (!(await control.isVisible())) await page.getByTitle('更多阅读操作', { exact: true }).click();
  await control.click();
}
