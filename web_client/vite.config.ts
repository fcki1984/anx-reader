import { pdfAssets } from './src/reader/pdfAssets';
import { readerPaper } from './src/reader/readerPaperPlugin';
import fs from 'node:fs';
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
  plugins: [pdfAssets(), readerPaper(), react(), tailwindcss(), serveRepoFoliateJs(), retryFailedImports()],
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
