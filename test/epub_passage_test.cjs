const { chromium } = require(process.env.PLAYWRIGHT || 'playwright-core');
const path = require('path');

(async () => {
  const browser = await chromium.launch({
    executablePath: process.env.CHROMIUM,
    args: ['--no-sandbox', '--disable-dev-shm-usage', '--allow-file-access-from-files'],
  });
  try {
    const page = await browser.newPage();
    page.on('pageerror', error => console.error(error));
    page.on('console', message => {
      if (message.type() === 'error') console.error(message.text());
    });
    await page.goto(
      `file://${path.join(__dirname, 'epub_passage_test.html')}?style=%7B%22allowScript%22%3Afalse%7D`,
    );
    try {
      await page.waitForFunction(
      () => document.body.innerText.startsWith('PASS EPUB reflowable and fixed-layout citation jumps'),
        null,
        { timeout: 20000 },
      );
    } catch (error) {
      console.error(await page.locator('body').innerText());
      throw error;
    }
    console.log('PASS EPUB target reopen and stale or invalid target rejection');
  } finally {
    await browser.close();
  }
})().catch(error => {
  console.error(error);
  process.exit(1);
});
