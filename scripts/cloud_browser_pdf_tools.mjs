// The PDF toolbar is transient on entry. Pin it before a sequence of actions,
// and use the same overflow path a reader would use in a narrow book pane.
export async function pinPdfToolbar(page) {
  const grip = page.locator('.anx-pdf-book > .reader-toolbar-handle');
  await grip.waitFor();
  if (await grip.getAttribute('aria-pressed') !== 'true') await grip.click();
  await page.locator('.anx-pdf-toolbar').waitFor();
}

export async function pdfTool(page, title) {
  await pinPdfToolbar(page);
  const control = page.getByTitle(title, { exact: true });
  if (!(await control.isVisible())) await page.getByTitle('更多阅读操作', { exact: true }).click();
  await control.click();
}
