import { createHash } from 'node:crypto';
import fs from 'node:fs/promises';
import { constants, createReadStream, realpathSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const MEDIA_LIMITS = Object.freeze({
  image: 20 * 1024 * 1024,
  video: 50 * 1024 * 1024,
  html: 15 * 1024 * 1024,
});

const MEDIA_TYPES = new Map([
  ['.png', { kind: 'image', mime: 'image/png', maxBytes: MEDIA_LIMITS.image }],
  ['.jpg', { kind: 'image', mime: 'image/jpeg', maxBytes: MEDIA_LIMITS.image }],
  ['.jpeg', { kind: 'image', mime: 'image/jpeg', maxBytes: MEDIA_LIMITS.image }],
  ['.gif', { kind: 'image', mime: 'image/gif', maxBytes: MEDIA_LIMITS.image }],
  ['.webp', { kind: 'image', mime: 'image/webp', maxBytes: MEDIA_LIMITS.image }],
  ['.mp4', { kind: 'video', mime: 'video/mp4', maxBytes: MEDIA_LIMITS.video }],
  ['.mov', { kind: 'video', mime: 'video/quicktime', maxBytes: MEDIA_LIMITS.video }],
  ['.m4v', { kind: 'video', mime: 'video/x-m4v', maxBytes: MEDIA_LIMITS.video }],
  ['.webm', { kind: 'video', mime: 'video/webm', maxBytes: MEDIA_LIMITS.video }],
  ['.ogv', { kind: 'video', mime: 'video/ogg', maxBytes: MEDIA_LIMITS.video }],
  ['.ogg', { kind: 'video', mime: 'video/ogg', maxBytes: MEDIA_LIMITS.video }],
  ['.html', { kind: 'html', mime: 'text/html', maxBytes: MEDIA_LIMITS.html }],
  ['.htm', { kind: 'html', mime: 'text/html', maxBytes: MEDIA_LIMITS.html }],
]);

export function sanitizeMediaName(rawName, fallback = 'media') {
  const base = path.basename(String(rawName || '')).replace(/[\x00-\x1f\x7f/\\]/g, '_').trim();
  return base || fallback;
}

export function mediaKindAndMime(filePath) {
  const ext = path.extname(String(filePath || '')).toLowerCase();
  const entry = MEDIA_TYPES.get(ext);
  if (!entry) return null;
  return { ...entry, name: sanitizeMediaName(filePath, `file${ext}`) };
}

function forbiddenRoots(homeDir) {
  const rawHome = path.resolve(homeDir || os.homedir());
  let realHome = rawHome;
  try { realHome = realpathSync(rawHome); } catch { /* ignore if nonexistent */ }
  const homes = rawHome === realHome ? [rawHome] : [rawHome, realHome];
  const bases = [];
  for (const h of homes) {
    bases.push(
      path.join(h, '.ssh'),
      path.join(h, '.gnupg'),
      path.join(h, '.aws'),
      path.join(h, '.config', 'ikesu'),
      path.join(h, 'Library', 'Keychains'),
    );
  }
  bases.push('/etc', '/private/etc', '/System', '/var/db', '/private/var/db');
  return [...new Set(bases.map(item => {
    const p = path.resolve(item);
    try { return realpathSync(p); } catch { return p; }
  }).concat(bases.map(item => path.resolve(item))))];
}

function isUnderDir(targetPath, dirPath) {
  const rel = path.relative(dirPath, targetPath);
  return rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel));
}

export function normalizeMediaInputPath(rawPath, homeDir = os.homedir()) {
  if (typeof rawPath !== 'string') throw Error('ファイルパスが不正です');
  let value = rawPath.trim();
  if (!value || value.includes('\0')) throw Error('ファイルパスが不正です');
  if (/^file:\/\//i.test(value)) {
    let url;
    try { url = new URL(value); } catch { throw Error('file URL が不正です'); }
    if (url.hostname && url.hostname !== 'localhost') throw Error('別ホストの file URL は開けません');
    value = decodeURIComponent(url.pathname);
  }
  if (value === '~' || value.startsWith('~/')) {
    value = path.join(homeDir || os.homedir(), value.slice(1));
  }
  if (!path.isAbsolute(value)) throw Error('絶対パスが必要です');
  return path.normalize(value);
}

/**
 * Resolves and validates a local image/video/html path:
 * enforces allowed extension before & after symlink resolution,
 * blocks sensitive directories, and enforces regular-file + size caps.
 */
export async function resolveLocalMediaPath(rawPath, { homeDir = os.homedir() } = {}) {
  const candidate = normalizeMediaInputPath(rawPath, homeDir);
  if (!mediaKindAndMime(candidate)) throw Error('対応していないファイル形式です（画像・動画・HTMLのみ）');
  let resolved;
  try {
    resolved = await fs.realpath(candidate);
  } catch {
    throw Error('ファイルが見つかりません');
  }
  const info = mediaKindAndMime(resolved);
  if (!info) throw Error('実体ファイルが対応していない形式です');
  const blocked = forbiddenRoots(homeDir);
  const candidateNorm = path.resolve(candidate);
  if (blocked.some(dir => isUnderDir(candidateNorm, dir) || isUnderDir(resolved, dir))) {
    throw Error('保護されたディレクトリのファイルは開けません');
  }
  let stat;
  try {
    stat = await fs.stat(resolved);
  } catch {
    throw Error('ファイルを読めません');
  }
  if (!stat.isFile()) throw Error('通常ファイルのみ開けます');
  if (stat.size > info.maxBytes) {
    throw Error(`ファイルサイズが上限（${Math.round(info.maxBytes / (1024 * 1024))} MB）を超えています`);
  }
  return { filePath: resolved, size: stat.size, ...info };
}

export async function openLocalMedia(rawPath, options = {}) {
  const resolved = await resolveLocalMediaPath(rawPath, options);
  // Ensure we can open without following a newly swapped symlink at the leaf.
  const handle = await fs.open(resolved.filePath, constants.O_RDONLY | constants.O_NOFOLLOW);
  try {
    const stat = await handle.stat();
    if (!stat.isFile()) throw Error('通常ファイルのみ開けます');
    if (stat.size > resolved.maxBytes) throw Error('ファイルサイズが上限を超えています');
    return {
      filePath: resolved.filePath,
      name: resolved.name,
      mime: resolved.mime,
      kind: resolved.kind,
      size: stat.size,
      stream: () => createReadStream(resolved.filePath, { highWaterMark: 32 * 1024 }),
    };
  } finally {
    await handle.close();
  }
}

export function sha256Hex(buffer) {
  return createHash('sha256').update(buffer).digest('hex');
}
