import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { MEDIA_LIMITS, mediaKindAndMime, normalizeMediaInputPath, openLocalMedia, resolveLocalMediaPath } from '../media-fetch.mjs';

test('mediaKindAndMime accepts image, video, and html extensions only', () => {
  assert.deepEqual(mediaKindAndMime('/tmp/結果.png'), { kind: 'image', mime: 'image/png', maxBytes: MEDIA_LIMITS.image, name: '結果.png' });
  assert.deepEqual(mediaKindAndMime('/tmp/demo.MP4'), { kind: 'video', mime: 'video/mp4', maxBytes: MEDIA_LIMITS.video, name: 'demo.MP4' });
  assert.deepEqual(mediaKindAndMime('/tmp/report.HTML'), { kind: 'html', mime: 'text/html', maxBytes: MEDIA_LIMITS.html, name: 'report.HTML' });
  assert.equal(mediaKindAndMime('/tmp/secret.txt'), null);
  assert.equal(mediaKindAndMime('/tmp/id_rsa'), null);
});

test('normalizeMediaInputPath expands file URL and tilde paths', () => {
  assert.equal(normalizeMediaInputPath('file:///Users/a/%E6%97%A5%E6%9C%AC%E8%AA%9E.html', '/Users/a'), '/Users/a/日本語.html');
  assert.equal(normalizeMediaInputPath('~/Downloads/1.png', '/Users/kazuph'), '/Users/kazuph/Downloads/1.png');
  assert.throws(() => normalizeMediaInputPath('relative/1.png', '/Users/a'), /絶対パス/);
  assert.throws(() => normalizeMediaInputPath('file://evil.example/a.png', '/Users/a'), /別ホスト/);
});

test('resolveLocalMediaPath blocks symlinks to sensitive dirs and non-media extensions', async t => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'ikesu-mf-'));
  const home = path.join(dir, 'home');
  await fs.mkdir(path.join(home, 'work'), { recursive: true });
  await fs.mkdir(path.join(home, '.ssh'), { recursive: true });
  t.after(() => fs.rm(dir, { recursive: true, force: true }));

  const validHtml = path.join(home, 'work', 'report.html');
  await fs.writeFile(validHtml, '<!doctype html><html><body>ok</body></html>');
  const secretPng = path.join(home, '.ssh', 'leak.png');
  await fs.writeFile(secretPng, 'fake-png');
  const escapeLink = path.join(home, 'work', 'escape.png');
  await fs.symlink(secretPng, escapeLink);
  const txtTarget = path.join(home, 'work', 'secret.txt');
  await fs.writeFile(txtTarget, 'hello');
  const disguisedLink = path.join(home, 'work', 'disguised.html');
  await fs.symlink(txtTarget, disguisedLink);

  const opened = await openLocalMedia('~/work/report.html', { homeDir: home });
  assert.equal(opened.kind, 'html');
  assert.equal(opened.mime, 'text/html');
  assert.equal(opened.name, 'report.html');
  assert.ok(opened.size > 0);

  await assert.rejects(() => resolveLocalMediaPath(secretPng, { homeDir: home }), /保護されたディレクトリ/);
  await assert.rejects(() => resolveLocalMediaPath(escapeLink, { homeDir: home }), /保護されたディレクトリ/);
  await assert.rejects(() => resolveLocalMediaPath(disguisedLink, { homeDir: home }), /実体ファイルが対応していない形式/);
});
