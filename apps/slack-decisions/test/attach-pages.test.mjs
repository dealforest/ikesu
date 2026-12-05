// Local HTML pages and videos named in a decision body are attached to the decision's
// thread. Fake Slack only; no request leaves this machine.
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";
import assert from "node:assert/strict";
import { FakeSlack } from "./fakes.mjs";
import { SlackClient, localMediaPaths, localPagePaths, attachableMedia, attachablePages } from "../slack-decisions.mjs";

test("local pages are found in a body: labelled lines with spaces, paths in a sentence, videos, at most four", () => {
  assert.deepEqual(localPagePaths("【確認する項目】\n1. 流れ\n\nHTML: /Users/u/out put/確認 資料.html"), ["/Users/u/out put/確認 資料.html"]);
  assert.deepEqual(localPagePaths("参照：/Users/x/a.html、/Users/x/b.htm と https://example.test/c.html"), ["/Users/x/a.html", "/Users/x/b.htm"]);
  assert.deepEqual(localPagePaths("/a/1.html\n/a/1.html\n/a/2.html\n/a/3.html\n/a/4.html\n/a/5.html"), ["/a/1.html", "/a/2.html", "/a/3.html", "/a/4.html"]);
  assert.deepEqual(localPagePaths("動画: /Users/x/a.mp4\n秘密 /Users/x/***.html"), []);
  assert.deepEqual(localMediaPaths("動画: /Users/x/r36 out/全編.mp4\nHTML: /Users/x/a.html\n画像: /Users/x/a.png\nhttps://example.test/b.mp4 と /Users/x/c.MOV、/Users/x/d.webm と /Users/x/e.m4v"), ["/Users/x/r36 out/全編.mp4", "/Users/x/a.html", "/Users/x/c.MOV", "/Users/x/d.webm"]);
});

test("only regular non-empty files are attached, and the upload goes to the decision's thread", async (t) => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "slack-attach-"));
  const slack = new FakeSlack();
  await slack.start();
  t.after(async () => { await slack.stop(); fs.rmSync(root, { recursive: true, force: true }); });
  const page = path.join(root, "確認 資料.html");
  fs.writeFileSync(page, "<!doctype html><title>x</title>");
  fs.writeFileSync(path.join(root, "empty.html"), "");
  fs.symlinkSync(page, path.join(root, "link.html"));
  const body = `HTML: ${page}\nHTML: ${path.join(root, "empty.html")}\nHTML: ${path.join(root, "link.html")}\nHTML: ${path.join(root, "missing.html")}`;
  assert.deepEqual(attachablePages(body), [page]);
  const video = path.join(root, "短い 映像.mp4");
  fs.writeFileSync(video, Buffer.alloc(21 * 1024 * 1024));
  const big = path.join(root, "big.html");
  fs.writeFileSync(big, Buffer.alloc(21 * 1024 * 1024));
  assert.deepEqual(attachableMedia(`動画: ${video}\nHTML: ${big}\nHTML: ${page}`), [video, page]);
  const client = new SlackClient({ token: "xoxb-fake", channel: "CFAKE", apiBase: slack.base });
  const result = await client.uploadFile({ filePath: page, threadTs: "111.222" });
  assert.equal(result.message_ts, "");
  assert.equal(slack.completedUploads.length, 1);
  assert.equal(slack.completedUploads[0].thread_ts, "111.222");
  assert.equal(slack.completedUploads[0].channel_id, "CFAKE");
  await client.uploadFile({ filePath: page });
  assert.equal(slack.completedUploads[1].thread_ts, undefined);
});
