// Reveal each pane through the same top-edge hover as a desktop reader.
// Move back into the pane first when the cursor is already at the top.
export async function revealReaderToolbar(page, index = 0) {
  const selector = index ? '[aria-label="参考阅读"]' : '[data-epub-main],.anx-pdf-book';
  const pane = page.locator(selector).first();
  const toolbar = pane.locator('[data-reader-toolbar]').first();
  const box = await pane.boundingBox();
  if (!box) throw new Error('Reading pane has no visible bounds');
  await page.mouse.move(box.x + box.width / 2, box.y + 55);
  await page.mouse.move(box.x + box.width / 2, box.y + 5);
  await toolbar.waitFor({ state: 'visible' });
}
