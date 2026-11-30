import { createReadStream, realpathSync, statSync } from 'node:fs';
import { realpath, stat } from 'node:fs/promises';
import { extname, isAbsolute, relative, resolve, sep } from 'node:path';
import { pipeline } from 'node:stream/promises';

const contentTypes = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8', '.json': 'application/json; charset=utf-8',
  '.css': 'text/css; charset=utf-8', '.wasm': 'application/wasm',
  '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg',
  '.webp': 'image/webp', '.gif': 'image/gif', '.svg': 'image/svg+xml',
  '.ico': 'image/vnd.microsoft.icon', '.ttf': 'font/ttf', '.otf': 'font/otf',
  '.woff': 'font/woff', '.woff2': 'font/woff2', '.map': 'application/json; charset=utf-8',
  '.txt': 'text/plain; charset=utf-8', '.webmanifest': 'application/manifest+json; charset=utf-8'
};

function inside(root, target) {
  const path = relative(root, target);
  return path === '' || (!isAbsolute(path) && path !== '..' && !path.startsWith('..' + sep));
}

function httpError(status, code, message) {
  return Object.assign(new Error(message), { status, code });
}

// No arbitrary repository files are exposed; only this explicit build directory.
export function createWebAssets(directory) {
  if (!directory) return null;
  const root = realpathSync(resolve(directory));
  if (!statSync(resolve(root, 'index.html')).isFile()) {
    throw new Error('Web build has no index.html. Run npm run build:web first.');
  }
  return async (req, res) => {
    if (!['GET', 'HEAD'].includes(req.method)) return false;
    const rawPath = (req.url ?? '/').split(/[?#]/, 1)[0];
    let pathname;
    try { pathname = decodeURIComponent(rawPath); }
    catch { throw httpError(400, 'INVALID_PATH', 'Invalid URL encoding.'); }
    if (!pathname.startsWith('/') || /[\\\0:]/.test(pathname) ||
        pathname.split('/').some(part => part === '.' || part === '..' || part.startsWith('.'))) {
      throw httpError(400, 'INVALID_PATH', 'Invalid asset path.');
    }
    if (/^\/(?:api|health)(?:\/|$)/.test(pathname)) return false;
    let candidate = resolve(root, pathname.slice(1) || 'index.html');
    if (!inside(root, candidate)) throw httpError(400, 'INVALID_PATH', 'Invalid asset path.');
    let resolved;
    let info;
    try {
      resolved = await realpath(candidate);
      info = await stat(resolved);
      if (info.isDirectory()) {
        candidate = resolve(resolved, 'index.html');
        resolved = await realpath(candidate);
        info = await stat(resolved);
      }
    } catch (error) {
      if (!['ENOENT', 'ENOTDIR'].includes(error.code)) throw error;
      // SPA fallback is for browser document navigation, never missing assets/API.
      if (extname(pathname) || !(req.headers.accept ?? '').includes('text/html')) return false;
      resolved = await realpath(resolve(root, 'index.html'));
      info = await stat(resolved);
    }
    if (!inside(root, resolved)) throw httpError(403, 'ASSET_FORBIDDEN', 'Asset is outside the web build.');
    if (!info.isFile()) return false;
    const extension = extname(resolved).toLowerCase();
    res.writeHead(200, {
      'Content-Type': contentTypes[extension] ?? 'application/octet-stream',
      'Content-Length': info.size,
      'Cache-Control': extension === '.html' || /(?:bootstrap|service_worker)/.test(resolved) ? 'no-store' : 'no-cache',
      'X-Content-Type-Options': 'nosniff',
      'Referrer-Policy': 'same-origin',
      'Cross-Origin-Resource-Policy': 'same-origin',
      'X-Frame-Options': 'DENY'
    });
    if (req.method === 'HEAD') res.end();
    else await pipeline(createReadStream(resolved), res);
    return true;
  };
}
