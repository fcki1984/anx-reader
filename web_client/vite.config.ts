import { pdfAssets } from './src/reader/pdfAssets';
import { readerPaper } from './src/reader/readerPaperPlugin';
import fs from 'node:fs';
import { createHash } from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import react from '@vitejs/plugin-react';
import tailwindcss from '@tailwindcss/vite';
import { defineConfig, type Plugin } from 'vite';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const foliateRoot = path.resolve(__dirname, '../assets/foliate-js');

const MIME_MAP: Record<string, string> = {
  '.js': 'application/javascript; charset=utf-8',
  '.mjs': 'application/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.html': 'text/html; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.wasm': 'application/wasm',
};

/**
 * Mounts repo-root `assets/foliate-js` directly at `/foliate-js/` in dev
 * so Web Reader always executes the exact same EPUB engine as native clients.
 */
function serveRepoFoliateJs(): Plugin {
  return {
    name: 'serve-repo-foliate-js',
    configureServer(server) {
      server.middlewares.use('/foliate-js', (req, res, next) => {
        const cleanUrl = (req.url ?? '/').split('?')[0];
        const rel = cleanUrl === '/' ? 'index.html' : cleanUrl.replace(/^\/+/, '');
        const resolved = path.resolve(foliateRoot, rel);
        if (!resolved.startsWith(foliateRoot + path.sep) || !fs.existsSync(resolved) || fs.statSync(resolved).isDirectory()) {
          next();
          return;
        }
        const ext = path.extname(resolved).toLowerCase();
        res.setHeader('Content-Type', MIME_MAP[ext] ?? 'application/octet-stream');
        fs.createReadStream(resolved).pipe(res);
      });
    },
  };
}

// Keep all relative imports (including vendor files and late chapter loads)
// in one content-versioned directory. One changed module updates every entry.
function readerEngine(): Plugin {
  const root = path.join(foliateRoot, 'src');
  const hash = createHash('sha256');
  const files = new Map<string, Buffer>();
  let url: string;
  return {
    name: 'reader-engine',
    apply: 'build',
    config() {
      const names = fs.readdirSync(root, { recursive: true, encoding: 'utf8' })
        .map((name) => name.split(path.sep).join('/')).sort();
      for (const name of names) {
        const file = path.join(root, name);
        if (!fs.statSync(file).isFile()) continue;
        const data = fs.readFileSync(file);
        files.set(name, data);
        hash.update(JSON.stringify([name, data.length])).update(data);
      }
      url = '/engine/' + hash.digest('hex').slice(0, 20) + '/src/';
      return { define: { 'import.meta.env.ANX_ENGINE_URL': JSON.stringify(url) } };
    },
    generateBundle() {
      for (const [name, source] of files)
        this.emitFile({ type: 'asset', fileName: url.slice(1) + name, source });
    },
    writeBundle({ dir }) {
      // The public bridge is intentionally left unbundled to match native.
      if (!dir) return;
      const frame = path.join(dir, 'reader-frame.html');
      const html = fs.readFileSync(frame, 'utf8');
      if (!html.includes('/foliate-js/src/book.js')) this.error('Missing reader engine entry');
      fs.writeFileSync(frame, html.replaceAll('/foliate-js/src/', url));
    },
  };
}

// Older Chromium caches a failed module request for the lifetime of the tab.
// Only change the URL of a previously failed chunk, when it is requested again.
// Rollup still resolves the path, the export names and the content hash.
function retryFailedImports(): Plugin {
  return {
    name: 'retry-failed-imports',
    apply: 'build',
    renderDynamicImport({ format, targetModuleId }) {
      if (format !== 'es' || !targetModuleId?.startsWith(path.join(__dirname, 'src') + path.sep)) {
        return null;
      }
      return {
        left: `((file) => {
          const errors = import.meta.failedChunks ??= new Map();
          const n = errors.get(file) || 0;
          return import(n ? file + '?retry=' + n : file).catch(error => {
            errors.set(file, n + 1);
            throw error;
          });
        })(`,
        right: ')',
      };
    },
  };
}

export default defineConfig({
  // Discover the worker-only grammar dependency before opening the first chat.
  optimizeDeps: { include: ['lowlight'] },
  plugins: [pdfAssets(), readerPaper(), react(), tailwindcss(), readerEngine(), serveRepoFoliateJs(), retryFailedImports()],
  build: {
    // retryFailedImports rewrites literal imports, so Vite cannot discover
    // their CSS preload dependencies. Keep JS lazy and load all page styles
    // through the entry stylesheet covered by the boot failure handler.
    cssCodeSplit: false,
    rollupOptions: {
      output: {
        // Retrying a page with a fresh URL cannot retry failed static imports
        // in WebKit. Keep small shared helpers in the entry and both PDF
        // views together, so each lazy page needs only its own request.
        manualChunks: {
          index: [
            'index.html',
            './src/components/NotePreview.tsx',
            './src/reader/EpubSourcePreview.tsx',
            './src/reader/pdfOcrCache.ts',
            './src/reader/pdfOcrEngines.ts',
          ],
          PdfReaderView: ['./src/reader/PdfReaderView.tsx', './src/reader/PdfReferencePreview.tsx'],
        },
      },
    },
  },
  server: {
    proxy: {
      '/api': {
        target: 'http://127.0.0.1:8080',
        changeOrigin: false,
      },
    },
  },
  test: {
    environment: 'jsdom',
    globals: true,
  },
});
