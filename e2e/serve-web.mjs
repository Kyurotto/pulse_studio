import { createReadStream, existsSync, statSync } from 'node:fs';
import { createServer } from 'node:http';
import { extname, join, resolve, sep } from 'node:path';

const root = resolve('build/web');
const port = Number(process.env.E2E_PORT ?? 4173);
const indexFile = join(root, 'index.html');

if (!existsSync(indexFile)) {
  console.error('build/web/index.html not found. Run `npm run build:web` first.');
  process.exit(1);
}

const mimeTypes = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.wasm': 'application/wasm',
  '.png': 'image/png',
  '.jpg': 'image/jpeg',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.ttf': 'font/ttf',
  '.otf': 'font/otf',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
};

createServer((req, res) => {
  let urlPath;
  try {
    urlPath = decodeURIComponent(
      new URL(req.url ?? '/', 'http://127.0.0.1').pathname,
    );
  } catch {
    res.writeHead(400).end();
    return;
  }
  let filePath = resolve(join(root, urlPath));
  if (filePath !== root && !filePath.startsWith(root + sep)) {
    res.writeHead(403).end();
    return;
  }
  if (existsSync(filePath) && statSync(filePath).isDirectory()) {
    filePath = join(filePath, 'index.html');
  }
  if (!existsSync(filePath)) {
    res.writeHead(404).end();
    return;
  }
  res.writeHead(200, {
    'Content-Type':
      mimeTypes[extname(filePath).toLowerCase()] ?? 'application/octet-stream',
  });
  createReadStream(filePath).pipe(res);
}).listen(port, '127.0.0.1', () => {
  console.log(`Serving build/web at http://127.0.0.1:${port}`);
});
