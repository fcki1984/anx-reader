// Run from the repository root after the web build. Serve the actual Vite
// output with the same Dart static file handler used by the cloud image.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readFile, readdir, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createInterface } from 'node:readline';
import { setTimeout as delay } from 'node:timers/promises';

export async function checkAssets(base) {
  const papers = (await readdir('assets/images/bgimg')).filter((name) => name.endsWith('.jpg'));
  assert.ok(papers.length >= 18, 'Incomplete native paper assets');
  const files = papers.map((name) => [`reader-paper/${name}`, `assets/images/bgimg/${name}`]);
  for (let i = 1; i <= 7; i++) {
    files.push([`excerpt-card/bg${i}.jpg`, `assets/images/book_share/bg${i}.jpg`]);
  }
  const frame = await fetch(base + '/reader-frame.html', { signal: AbortSignal.timeout(15000) });
  assert.equal(frame.status, 200);
  assert.equal(frame.headers.get('content-type'), 'text/html; charset=utf-8');
  assert.match(frame.headers.get('cache-control'), /no-cache/);
  const html = await frame.text();
  const assetDir = html.match(/href="\/(engine\/[a-f0-9]{20}\/src\/)book\.js"/)?.[1];
  assert.ok(assetDir, 'Reader must load versioned modules');
  const sourceFrame = await readFile('web_client/public/reader-frame.html', 'utf8');
  assert.equal(html, sourceFrame.replaceAll('/foliate-js/src/', '/' + assetDir));
  for (const name of ['book.js', 'book-interactions.js', 'paginator.js', 'vendor/zip.js', 'vendor/prism/prism-core.min.js'])
    files.push([assetDir + name, 'assets/foliate-js/src/' + name]);
  files.push(['book-interactions.js', 'web_client/public/book-interactions.js']);
  files.push(['foliate-js/src/book-interactions.js', 'assets/foliate-js/src/book-interactions.js']);
  const font = 'SourceHanSerifSC-Regular.otf';
  files.push([`excerpt-card/${font}`, `assets/fonts/${font}`]);
  for (const [path, original] of files) {
    const response = await fetch(`${base}/${path}`, { redirect: 'error', signal: AbortSignal.timeout(15000) });
    assert.equal(response.status, 200, path);
    const type = path.endsWith('.jpg') ? 'image/jpeg'
      : path.endsWith('.html') ? 'text/html; charset=utf-8'
      : path.endsWith('.js') ? 'application/javascript; charset=utf-8'
      : 'font/otf';
    assert.equal(response.headers.get('content-type'), type, path);
    if (path.startsWith(assetDir)) assert.match(response.headers.get('cache-control'), /immutable/);
    const bytes = Buffer.from(await response.arrayBuffer());
    assert.ok(bytes.length && bytes.equals(await readFile(original)), `Incorrect response for ${path}`);
  }
  console.log(`PASS ${papers.length} reader papers, 7 excerpt backgrounds, Source Han Serif, reader frame and exercise script, MIME and bytes`);
}

export async function checkOutput(webDir) {
  const data = await mkdtemp(join(tmpdir(), 'anx-reader-assets-'));
  const server = spawn('dart', ['bin/server.dart', '--data-dir', data, 'serve',
    '--web-dir', resolve(webDir), '--foliate-dir', resolve('assets/foliate-js'),
    '--host', '127.0.0.1', '--port', '0'],
    { cwd: 'server', stdio: ['ignore', 'pipe', 'inherit'] });
  const closed = once(server, 'close');
  const timeout = setTimeout(() => server.kill('SIGKILL'), 90000);
  try {
    for await (const line of createInterface({ input: server.stdout })) {
      const base = line.match(/listening on (http:\/\/127\.0\.0\.1:\d+) /)?.[1];
      if (!base) continue;
      await checkAssets(base);
      return;
    }
    throw Error('Temporary Dart server failed to start');
  } finally {
    clearTimeout(timeout);
    server.kill();
    await Promise.race([closed, delay(5000, undefined, { ref: false })]);
    if (server.exitCode === null && server.signalCode === null) server.kill('SIGKILL');
    await closed;
    await rm(data, { recursive: true, force: true });
  }
}

if (import.meta.main) await checkOutput('web_client/dist');
