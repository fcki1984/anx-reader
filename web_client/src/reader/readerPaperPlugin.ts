import fs from 'node:fs';
import { fileURLToPath } from 'node:url';
import type { Plugin } from 'vite';

// Use the native papers verbatim in development and in the web image.
export function readerPaper(): Plugin {
  const directory = new URL('../../../assets/images/bgimg/', import.meta.url);
  const papers = new Map(
    fs
      .readdirSync(directory)
      .filter((name) => /^(?:bg[1-6]|paper_[a-z]+(?:_night)?)\.jpg$/.test(name))
      .map((name) => ['/reader-paper/' + name, fileURLToPath(new URL(name, directory))]),
  );
  for (let i = 1; i <= 7; i++) {
    const name = 'bg' + i + '.jpg';
    papers.set('/excerpt-card/' + name, fileURLToPath(new URL('../book_share/' + name, directory)));
  }
  const font = 'SourceHanSerifSC-Regular.otf';
  papers.set('/excerpt-card/' + font, fileURLToPath(new URL('../../fonts/' + font, directory)));
  return {
    name: 'reader-paper',
    configureServer(server) {
      server.middlewares.use((req, res, next) => {
        const path = papers.get(req.url?.split('?')[0] ?? '');
        if (!path) return next();
        res.setHeader('Content-Type', path.endsWith('.otf') ? 'font/otf' : 'image/jpeg');
        fs.createReadStream(path).pipe(res);
      });
    },
    generateBundle() {
      for (const [url, path] of papers)
        this.emitFile({ type: 'asset', fileName: url.slice(1), source: fs.readFileSync(path) });
    },
  };
}
