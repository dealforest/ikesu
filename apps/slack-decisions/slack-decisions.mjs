#!/usr/bin/env node
import { ClientViews, displayedByFocusedClient } from "../mac-dialog-decisions/client-views.mjs";
import { locationLabel, approvalCommand, approvalTargetRange, approvalFields, approvalUnits, approvalUnitsHeading, decisionText, isClaudeCommandPermission } from "../mac-dialog-decisions/spec.mjs";
// ikesu plugin daemon: mirror pending decisions to Slack when the Sabera
// glasses are not answering, and turn Slack answers (number reactions or
// thread replies) into `ikesu decision answer --responder slack`.
//
// Slack sends only happen when credentials resolve and (if `allowed_user` /
// `SLACK_DECISIONS_ALLOWED_USER` is configured) the real OS user matches.
// Otherwise this exits quietly after logging the reason.

import { execFile, execFileSync, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import process from "node:process";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

// Resending an answer a saved machine could not take yet (Tailscale SSH
// re-approval): every 15 s for up to 30 minutes, until the decision resolves.
const ANSWER_RETRY_MS = 15_000;
const ANSWER_RETRY_LIMIT = 120;
const PLUGIN_ID = "kazuph.slack-decisions";
const RUN_LABEL = "slack-decisions";
const DEFAULT_POST_DELAY_MS = 180_000; // glasses connected: wait before posting
const DEFAULT_POLL_INTERVAL_MS = 5_000;
const SABERA_TIMEOUT_MS = 3_000;
const WATCH_RETRY_MS = 2_000;
const SOCKET_RECONNECT_MS = 1_000;
const RECONCILE_DELAY_MS = 3_000;
const STALE_POST_MAX_AGE_MS = 7 * 24 * 60 * 60 * 1000;
const POST_RETRY_MS = 60_000;
// Initial request plus two retries, using the existing post retry interval.
const POST_MUTATION_ATTEMPTS = 3;
const POST_MUTATION_RETRY_MS = POST_RETRY_MS;
// How long a cancelled decision's Slack post stays adoptable by a
// recreated copy of the same question before it is deleted (screen-prompt
// churn rebuilds the decision ~1s apart; the recreated post can arrive
// only after the glasses post delay, so the window must outlast it).
const RECREATED_POST_REUSE_MARGIN_MS = 30_000;
const RECREATED_POST_REUSE_MIN_MS = 60_000;
const NUMBER_EMOJIS = [
  "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
];
const SLACK_GET_METHODS = new Set([
  "conversations.replies",
  "conversations.history",
  "conversations.info",
  "reactions.get",
  "users.info",
]);
const DAEMON_PID_FILE = "daemon.json";
const POSTS_FILE = "posts.json";

export function boldLines(text) {
  // A line already starting or ending with "*" would break the markup.
  return text.split("\n").map((line) => {
    const trimmed = line.trim();
    return trimmed && !trimmed.startsWith("*") && !trimmed.endsWith("*") ? `*${trimmed}*` : line;
  }).join("\n");
}

function log(...args) {
  const at = new Date().toTimeString().slice(0, 8);
  process.stderr.write(`[slack-decisions ${at}] ${args.join(" ")}\n`);
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function homePath(...parts) {
  return path.join(os.homedir(), ...parts);
}

function parseEnvFile(filePath) {
  let content;
  try {
    content = fs.readFileSync(filePath, "utf8");
  } catch {
    return {};
  }
  const env = {};
  for (const rawLine of content.split("\n")) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#") || !line.includes("=")) continue;
    const [key, ...rest] = line.split("=");
    env[key.trim()] = rest.join("=").trim().replace(/^["']|["']$/g, "");
  }
  return env;
}

function defaultCredentialEnvFiles() {
  // Same files slack-ask's get-credentials.sh reads.
  return [
    homePath("dotfiles", "claude", "hooks", ".env"),
    homePath(".claude", "hooks", ".env"),
    homePath(".config", "claude-slack", "credentials"),
  ];
}

function execFileTextSync(file, args) {
  try {
    return execFileSync(file, args, {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    }).trim();
  } catch {
    return "";
  }
}

function keychainValue(service) {
  // Same store slack-ask reads: security -a claude-slack -s <key>.
  return execFileTextSync(
    "security",
    ["find-generic-password", "-w", "-a", "claude-slack", "-s", service],
  );
}

function passValue(entry) {
  return execFileTextSync("pass", ["show", entry]).split("\n")[0].trim();
}

function loadConfig(env = process.env) {
  const configDir =
    env.IKESU_PLUGIN_CONFIG_DIR ||
    homePath(".config", "ikesu", "plugins", "config", PLUGIN_ID);
  const configPath =
    env.SLACK_DECISIONS_CONFIG || path.join(configDir, "config.json");
  let file = {};
  try {
    file = JSON.parse(fs.readFileSync(configPath, "utf8"));
  } catch {
    file = {};
  }
  const pickNumber = (envValue, fileValue, fallback) => {
    const parsed = Number(envValue ?? fileValue);
    return Number.isFinite(parsed) && parsed >= 0 ? parsed : fallback;
  };
  const pickString = (...values) => {
    for (const v of values) {
      if (typeof v === "string" && v.trim() !== "") return v.trim();
    }
    return "";
  };
  const stateDir =
    env.SLACK_DECISIONS_STATE_DIR ||
    env.IKESU_PLUGIN_STATE_DIR ||
    homePath(".local", "state", "ikesu", "plugins", PLUGIN_ID);
  return {
    enabled:
      (env.SLACK_DECISIONS_ENABLED ?? file.enabled ?? true) !== false &&
      env.SLACK_DECISIONS_ENABLED !== "0",
    postDelayMs: pickNumber(
      env.SLACK_DECISIONS_POST_DELAY_MS,
      file.post_delay_ms,
      DEFAULT_POST_DELAY_MS,
    ),
    pollIntervalMs: pickNumber(
      env.SLACK_DECISIONS_POLL_INTERVAL_MS,
      file.poll_interval_ms,
      DEFAULT_POLL_INTERVAL_MS,
    ),
    saberaSocket:
      env.SLACK_DECISIONS_SABERA_SOCK ||
      file.sabera_socket ||
      homePath(".sabera-relay.sock"),
    apiBase:
      env.SLACK_DECISIONS_API_BASE ||
      file.slack_api_base ||
      "https://slack.com/api",
    allowedUser: pickString(env.SLACK_DECISIONS_ALLOWED_USER, file.allowed_user),
    slackChannel: env.SLACK_DECISIONS_CHANNEL || file.slack_channel || "",
    mention: env.SLACK_DECISIONS_MENTION ?? file.mention ?? "",
    socketMode:
      (env.SLACK_DECISIONS_SOCKET_MODE ?? file.socket_mode ?? true) !== false &&
      env.SLACK_DECISIONS_SOCKET_MODE !== "0",
    credentialEnvFiles:
      Array.isArray(file.credentials_env_files) &&
      file.credentials_env_files.length > 0
        ? file.credentials_env_files.map((p) => p.replace(/^~/, os.homedir()))
        : defaultCredentialEnvFiles(),
    noKeychain:
      env.SLACK_DECISIONS_NO_KEYCHAIN === "1" || file.no_keychain === true,
    noPass: env.SLACK_DECISIONS_NO_PASS === "1" || file.no_pass === true,
    ikesuBin: env.IKESU_BIN_PATH || file.ikesu_bin || "ikesu",
    stateDir,
    configDir,
    configPath,
  };
}

function loadCredentials(config, env = process.env) {
  let token = env.SLACK_BOT_TOKEN || "";
  let channel = env.SLACK_CHANNEL || env.SLACK_CHANNEL_ID || "";
  let appToken = env.SLACK_APP_TOKEN || "";
  let mention = config.mention || "";

  for (const filePath of config.credentialEnvFiles) {
    const parsed = parseEnvFile(filePath);
    token ||= parsed.SLACK_BOT_TOKEN || "";
    channel ||= parsed.SLACK_CHANNEL || parsed.SLACK_CHANNEL_ID || "";
    appToken ||= parsed.SLACK_APP_TOKEN || "";
    mention ||=
      parsed.SLACK_APPROVAL_MENTION || parsed.SLACK_DECISIONS_MENTION || "";
  }

  if (!config.noKeychain) {
    token ||= keychainValue("SLACK_BOT_TOKEN");
    channel ||=
      keychainValue("SLACK_CHANNEL") || keychainValue("SLACK_CHANNEL_ID");
    appToken ||= keychainValue("SLACK_APP_TOKEN");
  }
  if (!config.noPass) {
    token ||= passValue("claude/slack-bot-token");
    channel ||= passValue("claude/slack-channel");
    appToken ||= passValue("claude/slack-app-token");
  }

  if (config.slackChannel) channel = config.slackChannel;
  return { token, channel, appToken, mention };
}

// The daemon outlives the server that launched it: a Homebrew install
// records IKESU_BIN_PATH as a versioned Cellar path that `brew upgrade`
// deletes, so every ikesu invocation resolves the binary afresh — the
// configured path while it exists, then PATH, then the usual prefixes.
function resolveIkesuBin(config, logFn = () => {}) {
  const configured = config.ikesuBin;
  if (configured && configured !== "ikesu" && fs.existsSync(configured)) {
    return configured;
  }
  const candidates = [
    ...(process.env.PATH || "")
      .split(path.delimiter)
      .filter(Boolean)
      .map((dir) => path.join(dir, "ikesu")),
    "/opt/homebrew/bin/ikesu",
    path.join(os.homedir(), ".local", "bin", "ikesu"),
  ];
  for (const candidate of candidates) {
    if (fs.existsSync(candidate)) {
      if (configured && configured !== "ikesu" && !fs.existsSync(configured)) {
        logFn(
          `IKESU_BIN_PATH (${configured}) が存在しないため ${candidate} を使います`,
        );
      }
      return candidate;
    }
  }
  return null;
}

function execFileText(file, args, options = {}) {
  return new Promise((resolve) => {
    execFile(
      file,
      args,
      { encoding: "utf8", timeout: options.timeoutMs ?? 30_000, ...options },
      (error, stdout, stderr) => {
        resolve({
          code:
            error && typeof error.code === "number" ? error.code : error ? 1 : 0,
          stdout: String(stdout || ""),
          stderr: String(stderr || (error ? error.message : "")),
        });
      },
    );
  });
}

// --- Slack API client -------------------------------------------------------

class SlackClient {
  constructor({ token, appToken, channel, apiBase }) {
    this.token = token;
    this.appToken = appToken;
    this.channel = channel;
    this.apiBase = (apiBase || "https://slack.com/api").replace(/\/+$/, "");
    this.mention = "";
  }

  async api(method, params = {}, { form = false } = {}) {
    const url = new URL(`${this.apiBase}/${method}`);
    const headers = { Authorization: `Bearer ${this.token}` };
    const init = { signal: AbortSignal.timeout(30_000) };
    if (SLACK_GET_METHODS.has(method)) {
      for (const [key, value] of Object.entries(params)) {
        url.searchParams.set(key, String(value));
      }
      init.method = "GET";
      init.headers = headers;
    } else if (form) {
      init.method = "POST";
      headers["Content-Type"] = "application/x-www-form-urlencoded";
      init.headers = headers;
      init.body = new URLSearchParams(params).toString();
    } else {
      init.method = "POST";
      headers["Content-Type"] = "application/json; charset=utf-8";
      init.headers = headers;
      init.body = JSON.stringify(params);
    }
    const response = await fetch(url.toString(), init);
    const json = await response.json();
    if (!json.ok) {
      const error = new Error(json.error || "unknown_slack_error");
      error.payload = json;
      throw error;
    }
    return json;
  }

  authTest() {
    return this.api("auth.test", {});
  }

  postMessage({ text, blocks }) {
    return this.api("chat.postMessage", { channel: this.channel, text, blocks });
  }

  updateMessage(ts, { text, blocks }) {
    return this.api("chat.update", { channel: this.channel, ts, text, blocks });
  }

  deleteMessage(ts) {
    return this.api("chat.delete", { channel: this.channel, ts });
  }

  postThreadReply(threadTs, text) {
    return this.api("chat.postMessage", {
      channel: this.channel,
      thread_ts: threadTs,
      text,
    });
  }

  postThreadBlocks(threadTs, text, blocks) {
    return this.api("chat.postMessage", {channel: this.channel, thread_ts: threadTs, text, blocks});
  }

  async addReactions(ts, names) {
    for (const name of names) {
      try {
        await this.api("reactions.add", {
          channel: this.channel,
          timestamp: ts,
          name,
        });
      } catch {
        // already reacted / propagation lag — safe to ignore
      }
    }
  }

  async message(ts) {
    const result = await this.api("conversations.history", {
      channel: this.channel,
      latest: ts,
      inclusive: true,
      limit: 1,
    });
    return result.messages?.[0] || null;
  }

  async replies(threadTs) {
    const result = await this.api("conversations.replies", {
      channel: this.channel,
      ts: threadTs,
      inclusive: true,
      limit: 100,
    });
    if (!Array.isArray(result.messages)) throw Error("Slack の返信履歴が不正です");
    return result.messages;
  }

  async openSocketUrl() {
    const response = await fetch(`${this.apiBase}/apps.connections.open`, {
      method: "POST",
      headers: { Authorization: `Bearer ${this.appToken}` },
      signal: AbortSignal.timeout(30_000),
    });
    const json = await response.json();
    if (!json.ok || !json.url) {
      throw new Error(json.error || "socket_mode_open_failed");
    }
    return json.url;
  }

  // Same flow as slack-ask's slack-send.mjs: optional comment message, then
  // files.getUploadURLExternal -> raw upload -> files.completeUploadExternal.
  async uploadFile({ filePath, title = "", comment = "", threadTs = "" }) {
    const resolved = path.resolve(filePath);
    if (!fs.existsSync(resolved)) {
      throw new Error(`file not found: ${resolved}`);
    }
    const data = fs.readFileSync(resolved);
    const fileName = path.basename(resolved);
    const fileTitle = title || fileName;

    let messageTs = "";
    if (comment.trim()) {
      const posted = await this.postMessage({ text: comment });
      messageTs = posted.ts || "";
    }

    const meta = await this.api(
      "files.getUploadURLExternal",
      { filename: fileName, length: String(data.length) },
      { form: true },
    );
    const upload = await fetch(meta.upload_url, {
      method: "POST",
      body: data,
      // Five minutes, and longer for a large video (about 1 MB/s at worst).
      signal: AbortSignal.timeout(Math.max(300_000, Math.ceil(data.length / 1_000_000) * 1_000)),
    });
    if (!upload.ok) {
      throw new Error(`binary upload failed: ${upload.status}`);
    }
    const completed = await this.api("files.completeUploadExternal", {
      files: [{ id: meta.file_id, title: fileTitle }],
      channel_id: this.channel,
      ...(threadTs ? { thread_ts: threadTs } : {}),
    });
    return {
      ok: true,
      type: "file",
      channel: this.channel,
      file_id: meta.file_id,
      message_ts: messageTs,
      path: resolved,
      file: completed.files?.[0] || null,
    };
  }
}

// --- local files named in a decision body -----------------------------------
// A decision body can name an HTML page or a video on this machine
// ("HTML: /…/x.html" or "動画: /…/x.mp4" on a line of its own, or a path
// without spaces inside a sentence). The Mac panel shows such files; here
// they are attached to the decision's thread so they can be opened from
// Slack too.
const MEDIA_ATTACH_LIMIT = 4;
const PAGE_ATTACH_BYTES = 20 * 1024 * 1024;
const VIDEO_ATTACH_BYTES = 1024 * 1024 * 1024;
const MEDIA_EXTENSIONS = "html?|mp4|mov|m4v|webm";
function isPagePath(file) { return /\.html?$/i.test(file); }
function localMediaPaths(body) {
  const found = [];
  const add = (value) => { if (!found.includes(value) && !value.includes("***")) found.push(value); };
  const wholeLine = new RegExp(`^\\s*(?:[^\\/:：\\n]{1,12}[:：])?\\s*(\\/[^、。,，]*\\.(?:${MEDIA_EXTENSIONS}))\\s*$`, "i");
  const inSentence = new RegExp(`(?:^|[\\s(（「"'\`:：、，,])(\\/(?!\\/)[^\\s<>"'\`「」()（）、。]+\\.(?:${MEDIA_EXTENSIONS}))(?=$|[\\s)）」"'\`、。,])`, "gi");
  for (const line of String(body || "").split("\n")) {
    const whole = line.match(wholeLine);
    if (whole && !whole[1].includes("://")) { add(whole[1]); continue; }
    for (const match of line.matchAll(inSentence)) add(match[1]);
  }
  return found.slice(0, MEDIA_ATTACH_LIMIT);
}
function localPagePaths(body) { return localMediaPaths(body).filter(isPagePath); }
// Regular files only, within the size limit; anything else is skipped.
function attachableMedia(body) {
  return localMediaPaths(body).filter((file) => {
    try {
      const stat = fs.lstatSync(file);
      return stat.isFile() && stat.size > 0 && stat.size <= (isPagePath(file) ? PAGE_ATTACH_BYTES : VIDEO_ATTACH_BYTES);
    } catch { return false; }
  });
}
function attachablePages(body) { return attachableMedia(body).filter(isPagePath); }

// --- Sabera relay (unix-socket WebSocket) -----------------------------------
// The saberante hub (`sabera.py serve`) owns ~/.sabera-relay.sock. A local
// request client sends {"type":"hello"} and the hub replies {"type":"link",
// ..., "glasses": "connected"|null}. Only the glasses field matters here.

function wsFrameText(text) {
  const payload = Buffer.from(text, "utf8");
  const mask = crypto.randomBytes(4);
  let header;
  if (payload.length < 126) {
    header = Buffer.from([0x81, 0x80 | payload.length]);
  } else if (payload.length < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x81;
    header[1] = 0x80 | 126;
    header.writeUInt16BE(payload.length, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x81;
    header[1] = 0x80 | 127;
    header.writeBigUInt64BE(BigInt(payload.length), 2);
  }
  const masked = Buffer.alloc(payload.length);
  for (let i = 0; i < payload.length; i += 1) {
    masked[i] = payload[i] ^ mask[i % 4];
  }
  return Buffer.concat([header, mask, masked]);
}

// Incremental parser for server->client (unmasked) WebSocket frames.
function createWsParser(onText, onClose) {
  let buffer = Buffer.alloc(0);
  let fragments = [];
  return (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    for (;;) {
      if (buffer.length < 2) return;
      const fin = (buffer[0] & 0x80) !== 0;
      const opcode = buffer[0] & 0x0f;
      const masked = (buffer[1] & 0x80) !== 0;
      let length = buffer[1] & 0x7f;
      let offset = 2;
      if (length === 126) {
        if (buffer.length < 4) return;
        length = buffer.readUInt16BE(2);
        offset = 4;
      } else if (length === 127) {
        if (buffer.length < 10) return;
        length = Number(buffer.readBigUInt64BE(2));
        offset = 10;
      }
      const maskLen = masked ? 4 : 0;
      if (buffer.length < offset + maskLen + length) return;
      let payload = buffer.subarray(offset + maskLen, offset + maskLen + length);
      if (masked) {
        const mask = buffer.subarray(offset, offset + 4);
        const unmasked = Buffer.alloc(payload.length);
        for (let i = 0; i < payload.length; i += 1) {
          unmasked[i] = payload[i] ^ mask[i % 4];
        }
        payload = unmasked;
      }
      buffer = buffer.subarray(offset + maskLen + length);
      if (opcode === 0x8) {
        onClose?.();
        return;
      }
      if (opcode === 0x9) continue; // ping: no reply needed for a 3s probe
      if (opcode === 0x1 || opcode === 0x0) {
        fragments.push(payload);
        if (fin) {
          const text = Buffer.concat(fragments).toString("utf8");
          fragments = [];
          onText(text);
        }
      }
    }
  };
}

function wsUnixRequest(sockPath, sendObj, timeoutMs = SABERA_TIMEOUT_MS) {
  return new Promise((resolve) => {
    let settled = false;
    const socket = net.connect({ path: sockPath });
    const timer = setTimeout(() => done(null), timeoutMs);
    const done = (value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      socket.destroy();
      resolve(value);
    };
    let handshakeDone = false;
    let handshake = Buffer.alloc(0);
    const parser = createWsParser(
      (text) => {
        try {
          done(JSON.parse(text));
        } catch {
          done(null);
        }
      },
      () => done(null),
    );
    socket.on("connect", () => {
      const key = crypto.randomBytes(16).toString("base64");
      socket.write(
        "GET / HTTP/1.1\r\n" +
          "Host: localhost\r\n" +
          "Upgrade: websocket\r\n" +
          "Connection: Upgrade\r\n" +
          `Sec-WebSocket-Key: ${key}\r\n` +
          "Sec-WebSocket-Version: 13\r\n\r\n",
      );
    });
    socket.on("data", (chunk) => {
      if (!handshakeDone) {
        handshake = Buffer.concat([handshake, chunk]);
        const marker = handshake.indexOf("\r\n\r\n");
        if (marker === -1) return;
        const head = handshake.subarray(0, marker).toString("utf8");
        if (!/^HTTP\/1\.1 101/i.test(head)) {
          done(null);
          return;
        }
        handshakeDone = true;
        socket.write(wsFrameText(JSON.stringify(sendObj)));
        const rest = handshake.subarray(marker + 4);
        if (rest.length > 0) parser(rest);
        return;
      }
      parser(chunk);
    });
    socket.on("error", () => done(null));
    socket.on("close", () => done(null));
  });
}

// "connected" / other status string, or null when the hub socket is missing
// or does not answer — treated as "glasses not connected".
async function saberaGlassesState(sockPath, timeoutMs = SABERA_TIMEOUT_MS) {
  try {
    fs.statSync(sockPath);
  } catch {
    return null;
  }
  const reply = await wsUnixRequest(sockPath, { type: "hello" }, timeoutMs);
  if (!reply || typeof reply !== "object") return null;
  return typeof reply.glasses === "string" ? reply.glasses : null;
}

// Local notify request (saberante relay-protocol): hello -> link -> notify ->
// queued. Returns false when the hub socket is missing or does not answer;
// delivery callers skip the notification in that case rather than failing.
function saberaNotify(sockPath, { text, from }, timeoutMs = SABERA_TIMEOUT_MS) {
  return new Promise((resolve) => {
    try {
      fs.statSync(sockPath);
    } catch {
      resolve(false);
      return;
    }
    let settled = false;
    const socket = net.connect({ path: sockPath });
    const timer = setTimeout(() => done(false), timeoutMs);
    const done = (value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      socket.destroy();
      resolve(value);
    };
    let handshakeDone = false;
    let notifySent = false;
    let handshake = Buffer.alloc(0);
    const parser = createWsParser(
      (raw) => {
        let message;
        try {
          message = JSON.parse(raw);
        } catch {
          return;
        }
        if (message?.type === "link" && !notifySent) {
          notifySent = true;
          try {
            socket.write(
              wsFrameText(JSON.stringify({ type: "notify", text, from })),
            );
          } catch {
            done(false);
          }
          return;
        }
        if (message?.type === "queued" && notifySent) done(true);
      },
      () => done(false),
    );
    socket.on("connect", () => {
      const key = crypto.randomBytes(16).toString("base64");
      socket.write(
        "GET / HTTP/1.1\r\n" +
          "Host: localhost\r\n" +
          "Upgrade: websocket\r\n" +
          "Connection: Upgrade\r\n" +
          `Sec-WebSocket-Key: ${key}\r\n` +
          "Sec-WebSocket-Version: 13\r\n\r\n",
      );
    });
    socket.on("data", (chunk) => {
      if (!handshakeDone) {
        handshake = Buffer.concat([handshake, chunk]);
        const marker = handshake.indexOf("\r\n\r\n");
        if (marker === -1) return;
        const head = handshake.subarray(0, marker).toString("utf8");
        if (!/^HTTP\/1\.1 101/i.test(head)) {
          done(false);
          return;
        }
        handshakeDone = true;
        socket.write(wsFrameText(JSON.stringify({ type: "hello" })));
        const rest = handshake.subarray(marker + 4);
        if (rest.length > 0) parser(rest);
        return;
      }
      parser(chunk);
    });
    socket.on("error", () => done(false));
    socket.on("close", () => done(false));
  });
}

// Approved by the user: number reactions stay editable for fifteen seconds.
export const REACTION_GRACE_MS = 15_000;
const reactionClock = {now: () => Date.now(), setTimeout: (fn, ms) => setTimeout(fn, ms), clearTimeout: timer => clearTimeout(timer)};

// --- Slack message rendering -------------------------------------------------

function fmtDeadline(decision, now = Date.now()) {
  if (!decision.expires_unix_ms) return "期限なし";
  const at = new Date(decision.expires_unix_ms);
  const remainSec = Math.max(
    0,
    Math.round((decision.expires_unix_ms - now) / 1000),
  );
  const hh = String(at.getHours()).padStart(2, "0");
  const mm = String(at.getMinutes()).padStart(2, "0");
  const remain =
    remainSec >= 120 ? `${Math.round(remainSec / 60)}分` : `${remainSec}秒`;
  return `${hh}:${mm}（残り約${remain}）`;
}

function originLines(decision) {
  const origin = decision.origin || {};
  if (decision.kind === "command_guard") return origin.cwd ? [`*場所* \`${origin.cwd}\``] : [];
  const lines = [];
  if (origin.machine) lines.push(`*出どころマシン* ${origin.machine}`);
  if (origin.workspace_label)
    lines.push(`*スペース* ${origin.workspace_label}`);
  if (origin.tab_label) lines.push(`*タブ* ${origin.tab_label}`);
  if (origin.pane_label) lines.push(`*ペイン* ${origin.pane_label}`);
  if (origin.pane_id) lines.push(`*ペインID* \`${origin.pane_id}\``);
  if (origin.agent) lines.push(`*エージェント* \`${origin.agent}\``);
  if (origin.cwd) lines.push(`*ディレクトリ* \`${origin.cwd}\``);
  if (origin.branch) lines.push(`*ブランチ* \`${origin.branch}\``);
  if (origin.command) lines.push(`*コマンド* \`${origin.command}\``);
  if (origin.reason) lines.push(`*理由* ${origin.reason}`);
  return lines;
}

const STATUS_TEXT = {
  pending: ":hourglass_flowing_sand: 回答待ち",
  answered: ":white_check_mark: 決定済み",
  expired: ":hourglass: 期限切れ",
  cancelled: ":no_entry_sign: 取り消し",
  machine_down: ":warning: マシン切断",
};

// Slack caps a section's mrkdwn text around 3000 characters; keep a margin.
const SLACK_SECTION_TEXT_LIMIT = 2800;
const SLACK_MESSAGE_BLOCK_LIMIT = 50;
// Slack truncates a message's top-level text above 40,000 characters.
const SLACK_MESSAGE_TEXT_LIMIT = 40000;

function blockPlainText(block) {
  if (block.type === "section") return block.text?.text || "";
  if (block.type === "context") return (block.elements || []).map(element => element.text || "").join(" ");
  if (block.type === "rich_text") return (block.elements || []).flatMap(element => element.elements || []).map(element => element.text || "").join("");
  return "";
}

function blockPages(blocks) {
  const pages = [];
  let page = [], length = 0;
  for (const block of blocks) {
    const size = blockPlainText(block).length + (page.length ? 1 : 0);
    if (page.length && (page.length >= SLACK_MESSAGE_BLOCK_LIMIT || length + size > SLACK_MESSAGE_TEXT_LIMIT)) {
      pages.push(page); page = []; length = 0;
    }
    length += blockPlainText(block).length + (page.length ? 1 : 0);
    page.push(block);
  }
  if (page.length) pages.push(page);
  return pages;
}

function pageFallback(blocks) {
  return blocks.map(blockPlainText).filter(Boolean).join("\n");
}

function splitExactText(text, limit = SLACK_SECTION_TEXT_LIMIT) {
  const parts = [];
  for (let start = 0; start < text.length;) {
    let end = Math.min(start + limit, text.length);
    if (end < text.length && /[\uD800-\uDBFF]/.test(text[end - 1])) end--;
    parts.push(text.slice(start, end));
    start = end;
  }
  return parts;
}

function optionDescription(option) {
  return typeof option?.description === "string" ? option.description : "";
}

function optionPreview(option) {
  return typeof option?.preview === "string" ? option.preview.trimEnd() : "";
}

function optionEntryText(option, index, multiSelect = false) {
  const emoji = NUMBER_EMOJIS[index] || `${index + 1}番`;
  const box = multiSelect ? ":white_medium_square: " : "";
  const label = `:${emoji}: ${box}${option.label || option.id}`;
  const description = optionDescription(option);
  let entry = description
    ? `${label}\n> ${description.replace(/\n/g, "\n> ")}`
    : label;
  const preview = optionPreview(option);
  if (preview) {
    entry += `\n\`\`\`\n${preview.replace(/\`\`\`/g, "'\`\`'")}\n\`\`\``;
  } else if (option?.preview_unavailable) {
    entry += "\n> プレビューあり（画面で確認）";
  }
  return entry;
}

// Split text into pieces that each fit the section limit — newline cut when
// possible, code-point-safe hard cut otherwise. Nothing is ever truncated.
function splitOptionText(text, limit) {
  return splitExactText(text, limit);
}

function optionBlockChunks(options, multiSelect = false) {
  const pieces = options
    .map((option, index) => optionEntryText(option, index, multiSelect))
    .flatMap((entry) => splitOptionText(entry, SLACK_SECTION_TEXT_LIMIT));
  const chunks = [];
  let current = "";
  for (const piece of pieces) {
    if (current && current.length + 1 + piece.length > SLACK_SECTION_TEXT_LIMIT) {
      chunks.push(current);
      current = piece;
    } else {
      current = current ? `${current}\n${piece}` : piece;
    }
  }
  if (current) {
    chunks.push(current);
  }
  return chunks;
}

function buildDecisionBlocks({
  decision,
  machine,
  status = "pending",
  mention = "",
  now = Date.now(),
  repeatCount = 1,
}) {
  const statusText = STATUS_TEXT[status] || status;
  const machineLabel = locationLabel(decision, machine);
  const headParts = [machineLabel, `【${statusText}】判断待ち`];
  if (decision.kind !== "agent_prompt" && decision.question_label) headParts.push(decision.question_label);
  if (mention) headParts.push(mention);
  const head = headParts.join(" | ");
  const presentation = decisionText(decision);
  const blocks = [{ type: "context", elements: [{ type: "mrkdwn", text: head }] }];
  if (repeatCount > 1) blocks.push({type: "context", elements: [{type: "mrkdwn", text: `同じ申請 ${repeatCount}回目`}]});
  // Slack bold does not span lines, so a question with its own line breaks
  // is bolded line by line.
  if (presentation.title) {
    const marks = 2 * (presentation.title.split("\n").length);
    for (const chunk of splitExactText(presentation.title, Math.max(500, SLACK_SECTION_TEXT_LIMIT - marks))) blocks.push({type: "section", text: {type: "mrkdwn", text: boldLines(chunk)}});
  }
  if (isClaudeCommandPermission(decision) && decision.origin?.explanation) for (const chunk of splitExactText(decision.origin.explanation)) blocks.push({type: "section", text: {type: "plain_text", text: chunk}});
  const units = approvalUnits(decision);
  if (units) {
    const [headLine, ...headRest] = approvalUnitsHeading(units, decision.origin).split("\n");
    blocks.push({type: "section", text: {type: "mrkdwn", text: [`*${headLine}*`, ...headRest].join("\n")}});
    units.forEach((unit, index) => {
      const flagged = unit.verdict === "ask" || unit.verdict === "block";
      const tag = `\`${index + 1} ${unit.label}\``;
      const joiner = unit.op === "\n" ? "⏎" : unit.op;
      const rawNotes = [];
      if (flagged) {
        if (unit.target) rawNotes.push(`中で: ${unit.target}`);
        if (unit.reason || unit.rule) rawNotes.push(`理由: ${unit.reason}${unit.reason && unit.rule ? " ／ " : ""}${unit.rule ? `規則 ${unit.rule}` : ""}`);
      } else rawNotes.push(unit.verdict === "unjudged" ? "未判定" : "確認なし");
      // 利用者の打った文字列が入るので、Slack の mrkdwn として解釈されないよう & < > を置き換える。
      // 置き換えで最大5倍になるため、元の文字列を500字ずつに分けてから置き換える。
      const noteLines = rawNotes.flatMap(note => splitExactText(note, 500).map(chunk => {
        const safe = chunk.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
        return flagged ? `>${safe}` : `_${safe}_`;
      }));
      const lead = `${flagged ? "🔴 " : ""}${tag}${joiner ? ` ${joiner}` : ""}`;
      const notesText = noteLines.length ? "\n" + noteLines.join("\n") : "";
      const inline = unit.text.length * 5 <= SLACK_SECTION_TEXT_LIMIT - 400 && !/[`\n]/.test(unit.text) && lead.length + unit.text.length * 5 + 3 + notesText.length <= SLACK_SECTION_TEXT_LIMIT;
      if (inline) {
        blocks.push({type: "section", text: {type: "mrkdwn", text: `${lead} \`${(unit.text || " ").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;")}\`${notesText}`}});
      } else {
        blocks.push({type: "section", text: {type: "mrkdwn", text: lead}});
        for (const chunk of splitExactText(unit.text)) blocks.push({type: "rich_text", elements: [{type: "rich_text_preformatted", elements: [{type: "text", text: chunk}]}]});
        let page = "";
        for (const line of noteLines) {
          if (page && page.length + 1 + line.length > SLACK_SECTION_TEXT_LIMIT) {
            blocks.push({type: "section", text: {type: "mrkdwn", text: page}});
            page = "";
          }
          page = page ? `${page}\n${line}` : line;
        }
        if (page) blocks.push({type: "section", text: {type: "mrkdwn", text: page}});
      }
    });
  } else if (approvalCommand(decision)) {
    if (isClaudeCommandPermission(decision)) blocks.push({type: "section", text: {type: "plain_text", text: "画面の表示どおり（折り返しを含む）"}});
    for (const chunk of splitExactText(approvalCommand(decision))) blocks.push({type: "rich_text", elements: [{type: "rich_text_preformatted", elements: [{type: "text", text: chunk}]}]});
    const range = approvalTargetRange(decision);
    if (range && range.length !== approvalCommand(decision).length) {
      const before = Array.from(approvalCommand(decision).slice(0, range.start)).length;
      const length = Array.from(approvalCommand(decision).slice(range.start, range.start + range.length)).length;
      blocks.push({type: "context", elements: [{type: "mrkdwn", text: `止めた部分：${before + 1}文字目から${length}文字`} ]});
    }
  }
  if (isClaudeCommandPermission(decision) && decision.origin?.warning) for (const chunk of splitExactText(decision.origin.warning)) blocks.push({type: "section", text: {type: "plain_text", text: chunk}});
  const body = decision.kind === "agent_prompt" || isClaudeCommandPermission(decision) ? presentation.body : decision.body;
  const fields = decision.kind === "command_guard" ? approvalFields(body) : null;
  if (body) for (const chunk of splitExactText(fields ? fields.map(field => `*${field.label}* ${field.value}`).join("\n") : body)) blocks.push({type: "section", text: {type: "mrkdwn", text: chunk}});
  const origins = originLines(decision);
  if (origins.length > 0) {
    blocks.push({
      type: "section",
      text: { type: "mrkdwn", text: origins.join("\n") },
    });
  }

  if (status === "pending") {
    const options = Array.isArray(decision.options) ? decision.options : [];
    if (options.length > 0) {
      blocks.push({ type: "divider" });
      for (const chunk of optionBlockChunks(
        options,
        decision.multi_select === true,
      )) {
        blocks.push({ type: "section", text: { type: "mrkdwn", text: chunk } });
      }
      const hints = decision.multi_select
        ? [
            "複数選択: 番号リアクションをいくつでも付ける（そのまま送られる） or スレッドに「1,3」と番号を並べて返信",
          ]
        : ["数字リアクションで選択 or スレッドに番号で返信"];
      if (decision.allow_text) {
        hints.push("自由記述はスレッドに文で返信");
      }
      hints.push(`番号を押してから${REACTION_GRACE_MS/1000}秒は書き足せる（最後の番号操作から数え直し）`);
      const hint = hints.join(" / ");
      blocks.push({
        type: "context",
        elements: [
          {
            type: "mrkdwn",
            text: `${hint}  |  ⏱️ 期限: ${fmtDeadline(decision, now)}  |  ${decision.decision_id}`,
          },
        ],
      });
    } else {
      blocks.push({
        type: "context",
        elements: [
          {
            type: "mrkdwn",
            text: `スレッドに返信してください  |  ⏱️ 期限: ${fmtDeadline(decision, now)}  |  ${decision.decision_id}`,
          },
        ],
      });
    }
    return blocks;
  }

  if (decision.delivery?.status === "pending" || decision.delivery?.status === "failed") {
    const message = decision.delivery.status === "pending"
      ? "配達待ち：Codex が入力を待つ状態になったら、会話で届けます"
      : `届けられなかった：${decision.delivery.reason || "理由不明"}`;
    blocks.push({ type: "divider" });
    for (const chunk of splitExactText([message, decision.delivery.text].filter(Boolean).join("\n"))) {
      blocks.push({ type: "section", text: { type: "mrkdwn", text: chunk } });
    }
    return blocks;
  }
  const answer = decision.answer || {};
  const answerIds = Array.isArray(answer.option_ids) && answer.option_ids.length
    ? answer.option_ids
    : [answer.option_id].filter(Boolean);
  const what = answerIds
    .map(
      (id) =>
        (decision.options || []).find((o) => o.id === id)?.label || id,
    )
    .join(" + ") || answer.text || "";
  const who = answer.responder || "";
  let resultText;
  if (status === "answered") {
    resultText = `*結果* ${what || "（空）"}${who ? `\n*回答者* ${who}` : ""}`;
  } else if (status === "expired") {
    resultText = "期限切れになりました";
  } else if (status === "cancelled") {
    resultText = "取り消されました";
  } else if (status === "machine_down") {
    resultText = "マシンとの接続が切れました（回答を送れません）";
  } else {
    resultText = `状態: ${status}`;
  }
  blocks.push({ type: "divider" });
  blocks.push({ type: "section", text: { type: "mrkdwn", text: resultText } });
  return blocks;
}

function fallbackText({ decision, machine }) {
  const options = (decision.options || [])
    .map((option, index) => {
      const line = `${index + 1}. ${option.label || option.id}`;
      const description = optionDescription(option);
      return description ? `${line}\n   ${description}` : line;
    })
    .join("\n");
  const presentation = decisionText(decision);
  return [
    [locationLabel(decision, machine), approvalCommand(decision) || presentation.title].filter(Boolean).join("\n"),
    decision.kind === "agent_prompt" ? presentation.body : decision.body || "",
    options,
  ]
    .filter(Boolean)
    .join("\n");
}

// --- Daemon -------------------------------------------------------------------

function decisionKey(machineId, decisionId) {
  return `${machineId}\u0000${decisionId}`;
}

function decisionIdOf(decision) {
  return String(decision?.decision_id || "");
}

// Identity of the question a decision carries. A churned decision comes
// back under a new decision_id while the question — same pane, title,
// options, question_label — is unchanged, which is what the post-reuse
// path matches on.
function questionKey(machineId, decision) {
  const origin = decision?.origin || {};
  const options = (decision?.options || [])
    .map((option) => `${option?.id ?? ""}\u0000${option?.label ?? ""}\u0000${option?.description ?? ""}`)
    .join("");
  return JSON.stringify([
    String(machineId),
    origin.pane_id || "",
    decision?.kind || "",
    decision?.title || "",
    decision?.question_label || "",
    decision?.body || "",
    options,
    decision?.allow_text === true,
    decision?.multi_select === true,
  ]);
}

function guardRequestKey(machineId, decision) {
  if (decision?.kind !== "command_guard") return "";
  const origin = decision.origin || {};
  if (!origin.pane_id || !origin.cwd || !origin.command || !origin.reason) return "";
  if ([origin.command, origin.target_command, origin.reason].some(value => String(value || "").includes("***"))) return "";
  return JSON.stringify([machineId, origin.pane_id || "", origin.cwd || "", origin.command || "", origin.target_command || "", origin.reason || "", (decision.options || []).map(o => [o.id, o.label, o.role, o.description, o.preview, o.preview_unavailable])]);
}

// --- 通知の振り分け（[notify]、ikesu config notify --json） -------------------
export const NOTIFY_RELOAD_MS = 60_000;

/**
 * 設定とその判断待ちの reach から、Slack に投稿する時刻を求める。
 * 設定が無効、slack が send="unanswered" でないときは null（今の動き: メガネの3分）。
 * 時刻は判断待ちの created_unix_ms と reach の at から毎回計算するので、再起動しても残りの時間から続く。
 */
export function notifyPlan(cfg, decision, now) {
  if (!cfg?.enabled) return null;
  const slack = (cfg.channels || []).find(channel => channel.id === "slack");
  if (!slack || slack.send !== "unanswered") return null;
  const reach = decision?.reach || {};
  const sources = slack.fallback_for || [];
  if (sources.some(id => reach[id]?.state === "no_client")) return { at: now, reason: "no_client（アプリに届かない）" };
  const shown = sources.map(id => reach[id]).filter(item => item?.state === "shown").map(item => Number(item.at_unix_ms) || 0);
  if (shown.length) {
    const after = Number(slack.after_ms) || 0;
    return { at: Math.min(...shown) + after, reason: `shown+${Math.round(after / 1000)}秒（アプリに届いて未回答）` };
  }
  const timeout = Number(cfg.reach_timeout_ms) || 0;
  return { at: (Number(decision?.created_unix_ms) || now) + timeout, reason: `届かない（${Math.round(timeout / 1000)}秒たっても届いた返事なし）` };
}

export class SlackDecisionsDaemon {
  constructor({
    config,
    slack,
    botUserId = "",
    spawnWatch, // () => {lines: AsyncIterable<object>, close()}
    runAnswer, // (argv: string[]) => Promise<{code, stdout, stderr}>
    getDecision, // (machineId, decisionId) => Promise<decision|null>
    clientViews,
    clock = reactionClock,
    glassesState, // () => Promise<string|null>
    notifyConfig = null, // () => Promise<object>: ikesu config notify --json の中身
    log: logFn = log,
    postsFilePath = null,
  }) {
    this.config = config;
    this.notifyConfig = notifyConfig;
    this.notify = null; // 読み込んだ [notify]。null は今の動き
    this._notifyKey = "";
    this._notifyTimer = null;
    this.clientViews = clientViews;
    this.clock = clock;
    this.slack = slack;
    this.botUserId = botUserId;
    this.spawnWatch = spawnWatch;
    this.runAnswer = runAnswer;
    this.getDecision = getDecision;
    this.glassesState = glassesState;
    this.log = logFn;
    this.postsFilePath = postsFilePath;
    this.entries = new Map(); // key -> entry
    this.machinesDown = new Set();
    this.machineDownReasons = new Map();
    this.posts = new Map(); // key -> {channel, ts, machineId, decisionId}
    // questionKey -> {channel, ts, at, mapKey, timer}: posts of decisions
    // cancelled moments ago, adoptable by a recreated copy of the same
    // question, deleted when the window ends.
    this.reusablePosts = new Map();
    this.guardPostTails = new Map();
    this.lastGuardByPane = new Map();
    this.recreateReuseMs =
      config.recreatePostReuseMs ??
      Math.max(
        RECREATED_POST_REUSE_MIN_MS,
        (config.postDelayMs ?? DEFAULT_POST_DELAY_MS) +
          RECREATED_POST_REUSE_MARGIN_MS,
      );
    this.stopped = false;
    this.pollTimer = null;
    this.socketAbort = new AbortController();
    this._watchHandle = null;
    this._watchDone = null;
    this._socketDone = null;
  }

  loadPostsFile() {
    if (!this.postsFilePath) return;
    try {
      const raw = JSON.parse(fs.readFileSync(this.postsFilePath, "utf8"));
      const now = Date.now();
      for (const [key, value] of Object.entries(raw?.__guard_last__ || {})) {
        if (Array.isArray(value?.order) && now - value.order[0] <= STALE_POST_MAX_AGE_MS) this.lastGuardByPane.set(key, value);
      }
      for (const [key, value] of Object.entries(raw || {})) {
        if (!value || typeof value.ts !== "string" || !value.ts) continue;
        if (now - (value.saved_at || 0) > STALE_POST_MAX_AGE_MS) continue;
        this.posts.set(key, {
          channel: value.channel,
          ts: value.ts,
          machineId: value.machine_id,
          decisionId: value.decision_id,
          answerAfter: value.answer_after || 0,
          answerReady: value.answer_ready !== false,
          seenReactions: value.seen_reactions || [],
          repeatCount: value.repeat_count || 1,
          superseded: value.superseded === true,
          continuations: value.continuations || [],
          waitingGuardRefresh: value.waiting_guard_refresh === true,
        });
      }
      if (this.posts.size > 0) {
        this.log(`Slack 投稿記録を復元: ${this.posts.size} 件`);
      }
    } catch {
      // no posts file yet
    }
  }

  savePostsFile() {
    if (!this.postsFilePath) return;
    try {
      fs.mkdirSync(path.dirname(this.postsFilePath), { recursive: true });
      const out = {};
      if (this.lastGuardByPane.size) out.__guard_last__ = Object.fromEntries(this.lastGuardByPane);
      for (const [key, value] of this.posts) {
        out[key] = {
          channel: value.channel,
          ts: value.ts,
          machine_id: value.machineId,
          decision_id: value.decisionId,
          answer_after: value.answerAfter || 0,
          answer_ready: value.answerReady !== false,
          seen_reactions: value.seenReactions || [],
          repeat_count: value.repeatCount || 1,
          superseded: value.superseded === true,
          continuations: value.continuations || [],
          waiting_guard_refresh: value.waitingGuardRefresh === true,
          saved_at: Date.now(),
        };
      }
      fs.writeFileSync(this.postsFilePath, JSON.stringify(out, null, 2), {
        mode: 0o600,
      });
    } catch (error) {
      this.log(`posts ファイルの保存に失敗: ${error.message}`);
    }
  }

  async start() {
    this.clientViews?.start(() => this.refreshVisibleDecisions());
    this.loadPostsFile();
    await this.reloadNotify();
    this._scheduleNotifyReload();
    this._watchDone = this.watchLoop();
    this._schedulePoll();
    if (this.config.socketMode && this.slack.appToken) {
      this._socketDone = this.socketLoop();
    } else if (!this.slack.appToken) {
      this.log(
        "SLACK_APP_TOKEN なし: Socket Mode なしで履歴ポーリングだけで回答を拾います",
      );
    }
  }

  async stop() {
    this.stopped = true;
    this.clientViews?.stop();
    if (this.pollTimer) clearTimeout(this.pollTimer);
    if (this._notifyTimer) clearTimeout(this._notifyTimer);
    for (const entry of this.entries.values()) {
      if (entry.postTimer) clearTimeout(entry.postTimer);
      if (entry.routeTimer) this.clock.clearTimeout(entry.routeTimer);
      this.clearReaction(entry);
    }
    for (const record of this.reusablePosts.values()) {
      if (record.timer) clearTimeout(record.timer);
    }
    this.reusablePosts.clear();
    this.socketAbort.abort();
    this._watchHandle?.close?.();
    await Promise.allSettled([this._watchDone, this._socketDone]);
  }

  // ---- watch stream ---------------------------------------------------------

  async watchLoop() {
    while (!this.stopped) {
      const watch = await this.spawnWatch();
      this._watchHandle = watch;
      try {
        for await (const line of watch.lines) {
          if (this.stopped) break;
          try {
            this.onWatchLine(line);
          } catch (error) {
            this.log(`watch 行の処理に失敗: ${error.message}`);
          }
        }
      } catch (error) {
        this.log(`decision watch が切れました: ${error.message}`);
      }
      if (this.stopped) break;
      this.log("decision watch を再接続します");
      await sleep(WATCH_RETRY_MS);
    }
  }

  onWatchLine(line) {
    const event = line?.event;
    const machine = line?.machine || {};
    const mid = String(machine.id || "local");
    const decision = line?.decision || {};
    const did = decisionIdOf(decision);

    if (event === "machine_up") {
      void this.onMachineUp(mid);
      return;
    }
    if (event === "machine_down") {
      void this.onMachineDown(mid, line?.reason || "");
      return;
    }
    if (event === "created" && did) {
      void this.onCreated(mid, machine, decision);
      return;
    }
    if (event === "updated" && did) {
      void this.onUpdated(mid, machine, decision);
      return;
    }
    if (event === "resolved" && did) {
      void this.onResolved(mid, decision);
    }
  }

  // ---- 通知の振り分け ------------------------------------------------------

  _scheduleNotifyReload() {
    if (!this.notifyConfig || this.stopped) return;
    this._notifyTimer = setTimeout(async () => {
      await this.reloadNotify();
      this._scheduleNotifyReload();
    }, NOTIFY_RELOAD_MS);
    this._notifyTimer.unref?.();
  }

  /** 設定を読み直す。読めないときは今の動きに戻し、理由をログに残す。変わったら待機中の判断待ちを計算し直す。 */
  async reloadNotify() {
    if (!this.notifyConfig) return;
    let next = null;
    try { next = await this.notifyConfig(); }
    catch (error) { if (this._notifyKey !== "error") this.log(`通知の設定を読めません（今の動きに戻します）: ${error.message}`); this._notifyKey = "error"; this.notify = null; return this.rerouteAll(); }
    const key = JSON.stringify(next);
    if (key === this._notifyKey) return;
    this._notifyKey = key;
    this.notify = next;
    for (const warning of next?.warnings || []) this.log(`通知の設定: ${warning}`);
    this.log(next?.enabled ? "通知の振り分けを有効にしました" : "通知の振り分けは無効（今の動き）");
    await this.rerouteAll();
  }

  async rerouteAll() {
    for (const entry of [...this.entries.values()]) {
      if (this.canRoute(entry)) await this.routeOrLegacy(entry);
    }
  }

  /** 振り分けの決まりがあればそれで、無くなっていて待機中だったなら今の動き（メガネの3分）に戻す。 */
  async routeOrLegacy(entry) {
    const wasRouting = !!entry.routeTimer;
    if (await this.routeEntry(entry)) return;
    if (wasRouting && this.canRoute(entry)) await this.armLegacy(entry);
  }

  /** 今の動き: メガネ接続中なら postDelayMs 後に、未接続ならすぐ投稿する。 */
  async armLegacy(entry) {
    if (entry.postTimer) return;
    const glasses = await this.glassesState();
    if (glasses === "connected") {
      this.log(
        `グラス接続中: ${entry.decision.decision_id} は ${Math.round(this.config.postDelayMs / 1000)}秒たっても未回答なら投稿`,
      );
      entry.postTimer = setTimeout(() => {
        entry.postTimer = null;
        void this.postDecision(entry);
      }, this.config.postDelayMs);
    } else {
      this.log(`グラス未接続: ${entry.decision.decision_id} をすぐ投稿します`);
      await this.postDecision(entry);
    }
  }

  canRoute(entry) {
    return !entry.resolved && !entry.superseded && !entry.post && !entry.posting && !this.stopped && !entry.machineDown &&
      !this.machinesDown.has(entry.machineId) && (!entry.decision.status || entry.decision.status === "pending");
  }

  /** 振り分けの決まりで投稿の時刻を決める。決まりが無ければ false（呼び出し側が今の動きをする）。 */
  async routeEntry(entry) {
    const plan = notifyPlan(this.notify, entry.decision, this.clock.now());
    if (!plan) {
      if (entry.routeTimer) { this.clock.clearTimeout(entry.routeTimer); entry.routeTimer = null; }
      return false;
    }
    if (!this.canRoute(entry)) return true;
    if (entry.routeTimer) { this.clock.clearTimeout(entry.routeTimer); entry.routeTimer = null; }
    // 振り分けの決まりがあるときは、メガネの3分の待ちで先に投稿しない。
    if (entry.postTimer) { clearTimeout(entry.postTimer); entry.postTimer = null; }
    const wait = plan.at - this.clock.now();
    if (wait <= 0) {
      this.log(`通知の振り分け: ${entry.decision.decision_id} を投稿します（${plan.reason}）`);
      await this.postDecision(entry);
      return true;
    }
    entry.routeTimer = this.clock.setTimeout(() => {
      entry.routeTimer = null;
      void this.routeEntry(entry);
    }, Math.min(wait, 2 ** 31 - 1)); // setTimeout の上限。発火のたびに計算し直す
    entry.routeTimer.unref?.();
    return true;
  }

  async onCreated(mid, machine, decision) {
    const key = decisionKey(mid, decisionIdOf(decision));
    const existing = this.entries.get(key);
    if (existing) {
      if (existing.resolved || (decision.status && decision.status !== "pending")) return;
      existing.decision = decision;
      existing.machine = machine;
      // Reconnect replay. If it was marked machine-down, re-arm it now.
      // Its post was deleted on machine_down, so a still-pending one is
      // posted again.
      if (existing.machineDown) {
        existing.machineDown = false;
        existing.decision = decision;
        if (existing.post) {
          await this.renderPending(existing);
        } else if (!(await this.routeEntry(existing))) {
          await this.postDecision(existing);
        }
        if (existing.reactionDraft) this.armReaction(existing);
      } else if (existing.post) await this.renderPending(existing);
      return;
    }
    if (decision.status && decision.status !== "pending") return;

    const entry = {
      key,
      machineId: mid,
      machine,
      decision,
      post: this.posts.get(key) && !this.posts.get(key).superseded
        ? { channel: this.posts.get(key).channel, ts: this.posts.get(key).ts }
        : null,
      machineDown: false,
      answerPending: false,
      resolved: false,
      postTimer: null,
      seenReplies: new Set(),
      seenEvents: new Set(),
      answerAfter: this.posts.get(key)?.answerAfter || 0,
      answerReady: this.posts.get(key)?.answerReady !== false,
      seenReactions: new Set(this.posts.get(key)?.seenReactions || []),
      repeatCount: this.posts.get(key)?.repeatCount || 1,
      superseded: this.posts.get(key)?.superseded === true,
      continuations: [...(this.posts.get(key)?.continuations || [])],
      waitingGuardRefresh: this.posts.get(key)?.waitingGuardRefresh === true,
      // Option ids picked via number reactions on a multi_select decision;
      // submitted once the grace period after the last number change ends.
      selection: new Set(),
    };
    if (decision.kind === "command_guard" && decision.origin?.pane_id) {
      const scope = JSON.stringify([mid, decision.origin.pane_id]);
      const last = this.lastGuardByPane.get(scope);
      const order = [Number(decision.created_unix_ms) || 0, decisionIdOf(decision)];
      if (!last || order[0] > last.order[0] || (order[0] === last.order[0] && !this.posts.has(key) && key !== last.key)) {
        entry.previousGuardKey = last?.key || "";
        this.lastGuardByPane.set(scope, {key, order});
        this.savePostsFile();
      }
    }
    this.entries.set(key, entry);
    if (entry.superseded) return;
    if (entry.post) {
      this.log(`再起動後に追跡を再開: ${decision.decision_id}`);
      await this.renderPending(entry);
      return;
    }
    if (this.machinesDown.has(mid)) {
      this.log(`${mid} は切断中: ${decision.decision_id} は投稿しません`);
      return;
    }

    if (await this.routeEntry(entry)) return;

    await this.armLegacy(entry);
  }

  async onUpdated(mid, machine, decision) {
    const entry = this.entries.get(decisionKey(mid, decisionIdOf(decision)));
    if (entry?.resolved && decision.delivery) {
      if (entry.deliveryWork) await entry.deliveryWork;
      entry.decision = decision;
      entry.machine = machine;
      if (decision.delivery.status === "delivered") {
        entry.resolutionWork = null;
        await this.finishResolvedPost(entry);
        this.entries.delete(entry.key);
      } else if (decision.delivery.status === "failed") {
        if (await this.updatePostStatus(entry, "answered", decision)) {
          this.posts.delete(entry.key);
          this.savePostsFile();
          this.entries.delete(entry.key);
        }
      } else if (decision.delivery.status === "pending") {
        await this.updatePostStatus(entry, "answered", decision);
      }
      return;
    }
    if (!entry || entry.resolved || (decision.status && decision.status !== "pending")) return;
    entry.decision = decision;
    entry.machine = machine;
    if (entry.post) await this.renderPending(entry);
    else if (this.canRoute(entry)) await this.routeOrLegacy(entry);
  }

  refreshVisibleDecisions() {
    this.visibilityDone = (this.visibilityDone ?? Promise.resolve()).then(async () => {
      if (this.stopped) return;
      for (const entry of this.entries.values()) {
        if (entry.waitingForView) await this.postDecision(entry);
      }
    }).catch(error => this.log(`表示待ちの確認に失敗: ${error.message}`));
    return this.visibilityDone;
  }

  async postDecision(entry) {
    if (entry.resolved || entry.superseded || entry.post || entry.posting || this.stopped) return;
    entry.posting = true;
    try {
      if (this.clientViews) {
        let views;
        try { views = await this.clientViews.list(); } catch { views = []; }
        entry.waitingForView = displayedByFocusedClient(entry, this.clientViews, views);
        if (entry.waitingForView) return;
      }
      if (entry.resolved || this.stopped || this.machinesDown.has(entry.machineId)) return;
      const guardKey = guardRequestKey(entry.machineId, entry.decision);
      if (!guardKey) { await this.postUnseenDecision(entry); return; }
      const previous = this.guardPostTails.get(guardKey) || Promise.resolve();
      const work = previous.catch(() => {}).then(() => this.postUnseenDecision(entry));
      this.guardPostTails.set(guardKey, work);
      try { await work; } finally { if (this.guardPostTails.get(guardKey) === work) this.guardPostTails.delete(guardKey); }
    } finally { entry.posting = false; }
  }

  // Attach the local pages and videos the body names to the decision's thread, once.
  // The bot's own thread replies are not read as answers, and are removed
  // with the post (deletePostByTs), which also deletes the uploaded files.
  async attachPages(entry) {
    if (entry.pagesAttached || entry.machineId !== "local" || !entry.post) return;
    entry.pagesAttached = true;
    const post = entry.post;
    for (const file of attachableMedia(entry.decision.body)) {
      if (entry.resolved || this.stopped || entry.post !== post) return;
      try {
        await this.slack.uploadFile({ filePath: file, threadTs: post.ts });
        this.log(`Slack のスレッドにファイルを添付: ${path.basename(file)} (${post.ts})`);
      } catch (error) {
        this.log(`ファイルの添付に失敗 (${path.basename(file)}): ${error.message}`);
      }
    }
  }

  async postUnseenDecision(entry) {
    if (entry.resolved || entry.superseded || this.stopped || this.machinesDown.has(entry.machineId) || (entry.decision.status && entry.decision.status !== "pending")) return;
    const { decision, machine } = entry;
    const guardKey = guardRequestKey(entry.machineId, decision);
    const prior = guardKey && this.entries.get(entry.previousGuardKey);
    if (prior && !prior.resolved && !prior.superseded && prior.post && this.ownsPost(prior.key, prior.post) && guardRequestKey(prior.machineId, prior.decision) === guardKey) {
      if (prior.renderWork) await prior.renderWork;
      if (entry.resolved || prior.resolved || !this.ownsPost(prior.key, prior.post)) return this.postUnseenDecision(entry);
      const post = prior.post;
      prior.superseded = true;
      prior.post = null;
      this.clearReaction(prior);
      entry.post = post;
      entry.continuations = prior.continuations;
      entry.repeatCount = prior.repeatCount + 1;
      entry.answerReady = false;
      entry.waitingGuardRefresh = true;
      entry.answerAfter = 0;
      this.posts.set(prior.key, {channel: post.channel, ts: post.ts, machineId: prior.machineId, decisionId: prior.decision.decision_id, superseded: true});
      this.posts.set(entry.key, {channel: post.channel, ts: post.ts, machineId: entry.machineId, decisionId: decision.decision_id, repeatCount: entry.repeatCount, answerAfter: entry.answerAfter, answerReady: false, waitingGuardRefresh: true, continuations: entry.continuations});
      this.savePostsFile();
      await this.renderPending(entry);
      if (entry.resolved) await this.finishResolvedPost(entry);
      return;
    }
    // The same question recreated right after a cancel — the
    // screen-prompt churn this guards against — reuses the cancelled
    // decision's post instead of stacking a new one.
    const reuse = await this.takeReusablePost(entry);
    if (reuse) {
      entry.answerReady = false;
      entry.answerAfter = Math.max(Date.now(), Number(decision.created_unix_ms) || 0) / 1000;
      entry.post = { channel: reuse.channel, ts: reuse.ts };
      entry.continuations = [...(this.posts.get(reuse.mapKey)?.continuations || [])];
      if (reuse.mapKey) this.posts.delete(reuse.mapKey);
      this.posts.set(entry.key, {
        channel: reuse.channel,
        ts: reuse.ts,
        machineId: entry.machineId,
        decisionId: decision.decision_id,
        continuations: entry.continuations,
      });
      this.savePostsFile();
      Object.assign(this.posts.get(entry.key), { answerAfter: entry.answerAfter, answerReady: false });
      this.savePostsFile();
      await this.establishAnswerBaseline(entry);
      if (entry.resolved) {
        await this.finishResolvedPost(entry);
        return;
      }
      await this.renderPending(entry);
      if (entry.resolved) {
        await this.finishResolvedPost(entry);
        return;
      }
      if (entry.decision !== decision) await this.renderPending(entry);
      const emojis = NUMBER_EMOJIS.slice(0, (decision.options || []).length);
      if (emojis.length > 0 && this.ownsPost(entry.key, entry.post)) {
        await this.slack.addReactions(reuse.ts, emojis);
      }
      this.log(`Slack 投稿を使い回し: ${decision.decision_id} (${reuse.ts})`);
      return;
    }
    const blocks = buildDecisionBlocks({
      decision,
      machine,
      status: "pending",
      mention: this.slack.mention || "",
    });
    const pages = blockPages(blocks);
    entry.posting = true;
    try {
      const posted = await this.slack.postMessage({
        text: pages.length > 1 ? pageFallback(pages[0]) : fallbackText({ decision, machine }),
        blocks: pages[0],
      });
      entry.post = { channel: this.slack.channel, ts: posted.ts };
      entry.continuations = [];
      this.posts.set(entry.key, {
        channel: this.slack.channel,
        ts: posted.ts,
        machineId: entry.machineId,
        decisionId: decision.decision_id,
        continuations: [],
      });
      this.savePostsFile();
      if (entry.resolved) {
        await this.finishResolvedPost(entry);
        return;
      }
      if (entry.decision !== decision || pages.length > 1) await this.renderPending(entry);
      const emojis = NUMBER_EMOJIS.slice(0, (decision.options || []).length);
      if (emojis.length > 0) {
        await this.slack.addReactions(posted.ts, emojis);
      }
      this.log(`Slack へ投稿: ${decision.decision_id} (${posted.ts})`);
      void this.attachPages(entry);
    } catch (error) {
      this.log(`Slack 投稿に失敗 (${decision.decision_id}): ${error.message}`);
      if (!entry.resolved && !this.stopped) {
        entry.postTimer = setTimeout(() => {
          entry.postTimer = null;
          void this.postDecision(entry);
        }, POST_RETRY_MS);
      }
    } finally {
      entry.posting = false;
    }
  }

  async establishAnswerBaseline(entry) {
    if (entry.waitingGuardRefresh) return false;
    if (entry.answerReady) return true;
    if (entry.baselineRead) return entry.baselineRead;
    entry.baselineRead = (async () => {
      try {
        const [message, replies] = await Promise.all([
          this.slack.message(entry.post.ts), this.slack.replies(entry.post.ts),
        ]);
        if (entry.resolved || !this.ownsPost(entry.key, entry.post)) return false;
        for (const reaction of message?.reactions || []) {
          for (const user of reaction.users || []) {
            if (user !== this.botUserId) entry.seenReactions.add(`${reaction.name}:${user}`);
          }
        }
        for (const reply of replies || []) {
          if (reply.ts) entry.seenReplies.add(reply.ts);
        }
        entry.answerReady = true;
        Object.assign(this.posts.get(entry.key), {
          answerAfter: entry.answerAfter, answerReady: true,
          seenReactions: [...entry.seenReactions],
        });
        this.savePostsFile();
        return true;
      } catch (error) {
        this.log(`使い回す投稿の既読化に失敗: ${error.message}`);
        return false;
      }
    })();
    try { return await entry.baselineRead; }
    finally { entry.baselineRead = null; }
  }

  eventIsCurrent(entry, timestamp) {
    return entry.answerReady && (!entry.answerAfter || Number(timestamp) > entry.answerAfter);
  }

  async renderPending(entry) {
    if (!entry.post || entry.resolved) return;
    const previous = entry.renderWork || Promise.resolve();
    const work = previous.then(() => this.renderPendingNow(entry));
    entry.renderWork = work;
    try {
      const rendered = await work;
      if (rendered && entry.waitingGuardRefresh && !entry.resolved && this.ownsPost(entry.key, entry.post)) {
        entry.answerAfter = Date.now() / 1000;
        entry.waitingGuardRefresh = false;
        Object.assign(this.posts.get(entry.key), {answerAfter: entry.answerAfter, waitingGuardRefresh: false});
        this.savePostsFile();
        await this.establishAnswerBaseline(entry);
      }
    } finally { if (entry.renderWork === work) entry.renderWork = null; }
  }

  async renderPendingNow(entry) {
    if (!entry.post || entry.resolved) return;
    const post = entry.post;
    try {
      const blocks = buildDecisionBlocks({decision: entry.decision, machine: entry.machine, status: "pending", mention: this.slack.mention || "", repeatCount: entry.repeatCount});
      const pages = blockPages(blocks);
      await this.retryPostMutation(() => {
        if (entry.resolved || !this.ownsPost(entry.key, post)) return;
        return this.slack.updateMessage(post.ts, {
          text: pages.length > 1 ? pageFallback(pages[0]) : fallbackText(entry),
          blocks: pages[0],
        });
      }, () => !entry.resolved && this.ownsPost(entry.key, post));
      await this.renderContinuations(entry, post, pages.slice(1));
      return true;
    } catch (error) {
      this.log(`投稿の再表示に失敗 (${entry.decision.decision_id}): ${error.message}`);
      if (!entry.resolved && !this.stopped && !entry.postTimer) {
        entry.postTimer = setTimeout(() => { entry.postTimer = null; void this.renderPending(entry); }, POST_RETRY_MS);
      }
    }
  }

  async renderContinuations(entry, post, chunks) {
    const owned = () => !entry.resolved && this.ownsPost(entry.key, post);
    for (let i = 0; i < chunks.length && owned(); i++) {
      if (entry.continuations[i]) {
        await this.retryPostMutation(() => this.slack.updateMessage(entry.continuations[i], {text: pageFallback(chunks[i]), blocks: chunks[i]}), owned);
      } else {
        const result = await this.retryPostMutation(() => this.slack.postThreadBlocks(post.ts, pageFallback(chunks[i]), chunks[i]), owned);
        if (!result?.ts) return;
        entry.continuations.push(result.ts);
        const record = this.posts.get(entry.key);
        if (record) { record.continuations = [...entry.continuations]; this.savePostsFile(); }
      }
    }
    while (entry.continuations.length > chunks.length && owned()) {
      const ts = entry.continuations.at(-1);
      await this.retryPostMutation(() => this.slack.deleteMessage(ts), owned);
      entry.continuations.pop();
      const record = this.posts.get(entry.key);
      if (record) { record.continuations = [...entry.continuations]; this.savePostsFile(); }
    }
  }

  async updatePostStatus(entry, status, decision) {
    const post = entry.post;
    if (!this.ownsPost(entry.key, post)) return false;
    try {
      await this.retryPostMutation(() => this.slack.updateMessage(post.ts, {
        text: decision.delivery?.status === "pending"
          ? `配達待ち：Codex が入力を待つ状態になったら、会話で届けます\n${decision.delivery.text || ""}`
          : decision.delivery?.status === "failed"
            ? `届けられなかった：${decision.delivery.reason || "理由不明"}\n${decision.delivery.text || ""}`
            : `${(STATUS_TEXT[status] || status).replace(/:[a-z_0-9]+:/g, "").trim()}: ${decision.title || decision.decision_id}`,
        blocks: buildDecisionBlocks({
          decision,
          machine: entry.machine,
          status,
          mention: this.slack.mention || "",
        }),
      }), () => this.ownsPost(entry.key, post));
      return true;
    } catch (error) {
      this.log(`投稿の更新に失敗 (${decision.decision_id}): ${error.message}`);
      return false;
    }
  }

  async onResolved(mid, decision) {
    const key = decisionKey(mid, decisionIdOf(decision));
    const entry =
      this.entries.get(key) || {
        key,
        machineId: mid,
        machine: { id: mid, label: mid },
        decision,
        post: this.posts.get(key) || null,
        resolved: false,
        postTimer: null,
      };
    entry.resolved = true;
    this.clearReaction(entry);
    entry.decision = decision;
    clearTimeout(entry.answerRetryTimer);
    if (entry.postTimer) clearTimeout(entry.postTimer);
    if (entry.routeTimer) { this.clock.clearTimeout(entry.routeTimer); entry.routeTimer = null; }
    if (entry.superseded) { this.posts.delete(key); this.savePostsFile(); }
    entry.deliveryWork = (async () => {
      if (entry.renderWork) await entry.renderWork;
      return this.finishResolvedPost(entry);
    })();
    const finished = await entry.deliveryWork;
    if (decision.delivery?.status === "pending") return;
    if (decision.delivery?.status === "failed") {
      if (!finished) return;
      this.posts.delete(entry.key);
      this.savePostsFile();
    }
    this.entries.delete(key);
    this.log(`決定済み: ${decision.decision_id} (${decision.status})`);
  }

  ownsPost(key, post) {
    const owner = this.posts.get(key);
    return !!post && !owner?.superseded && owner?.ts === post.ts && owner.channel === post.channel;
  }

  finishResolvedPost(entry) {
    if (!this.ownsPost(entry.key, entry.post)) return;
    if (entry.decision.delivery?.status === "pending" || entry.decision.delivery?.status === "failed") {
      return this.updatePostStatus(entry, "answered", entry.decision);
    }
    if (entry.resolutionWork) return entry.resolutionWork;
    entry.resolutionWork = (async () => {
      const decision = entry.decision;
      const post = entry.post;
      const status = decision.status || "answered";
      if (status === "cancelled") {
        const record = this.rememberReusablePost(entry.machineId, decision, post, entry.key);
        if (record) {
          record.cleanup = Promise.resolve().then(async () => {
            // Adoption before chat.delete starts keeps the existing post. Once
            // deletion is in flight, the new decision waits and posts anew.
            const canDelete = () => this.ownsPost(entry.key, post) &&
              (!record.claimed || record.deletionStarted);
            const deleted = await this.deletePostByTs(post, canDelete, () => {
              record.deletionStarted = true;
            });
            if (deleted && this.ownsPost(entry.key, post)) {
              this.posts.delete(entry.key);
              this.savePostsFile();
              const qkey = questionKey(entry.machineId, decision);
              if (this.reusablePosts.get(qkey) === record) {
                clearTimeout(record.timer);
                this.reusablePosts.delete(qkey);
              }
            }
          });
          await record.cleanup;
        }
      } else {
        await this.deletePost(entry);
      }
    })();
    return entry.resolutionWork;
  }

  async retryPostMutation(operation, stillOwned = () => true) {
    const attempts = this.config.postMutationAttempts ?? POST_MUTATION_ATTEMPTS;
    for (let attempt = 1; ; attempt += 1) {
      try {
        if (!stillOwned()) return;
        return await operation();
      } catch (error) {
        const communicationFailure = error instanceof TypeError ||
          ["AbortError", "TimeoutError"].includes(error.name) ||
          /^(ECONN|ENET|EHOST|ETIMEDOUT|EAI_)/.test(error.code || "");
        if (!communicationFailure || attempt >= attempts || this.stopped) throw error;
        await sleep(this.config.postMutationRetryMs ?? POST_MUTATION_RETRY_MS);
      }
    }
  }

  // Deletes the post and the bot's own thread replies. A human's replies
  // cannot be deleted with a bot token, but they leave the channel view
  // together with the parent post.
  async deletePost(entry) {
    const post = entry.post;
    const stillOwned = () => this.ownsPost(entry.key, post);
    if (!stillOwned()) return;
    if (await this.deletePostByTs(post, stillOwned) && stillOwned()) {
      entry.post = null;
      this.posts.delete(entry.key);
      this.savePostsFile();
    }
  }

  async deletePostByTs(post, stillOwned, onDeleteStart = () => {}) {
    if (!stillOwned()) return false;
    let replies = [];
    try {
      replies = await this.slack.replies(post.ts);
    } catch (error) {
      this.log(`スレッド返信の取得に失敗 (${post.ts}): ${error.message}`);
    }
    for (const reply of replies) {
      if (reply.ts === post.ts) continue;
      if (!reply.bot_id && reply.user !== this.botUserId) continue;
      for (const file of reply.files || []) {
        try { await this.slack.api("files.delete", { file: file.id }, { form: true }); }
        catch (error) { this.log(`添付ファイルの削除に失敗 (${file.id}): ${error.message}`); }
      }
      try {
        await this.retryPostMutation(() => this.slack.deleteMessage(reply.ts), stillOwned);
      } catch (error) {
        this.log(`スレッド返信の削除に失敗 (${reply.ts}): ${error.message}`);
      }
    }
    try {
      await this.retryPostMutation(() => {
        onDeleteStart();
        return this.slack.deleteMessage(post.ts);
      }, stillOwned);
      if (!stillOwned()) return false;
      this.log(`Slack 投稿を削除: ${post.ts}`);
      return true;
    } catch (error) {
      // Retrying an already-deleted message is successful cleanup.
      if (error.payload?.error === "message_not_found") return true;
      this.log(`Slack 投稿の削除に失敗 (${post.ts}): ${error.message}`);
      return false;
    }
  }

  rememberReusablePost(machineId, decision, post, mapKey) {
    if (!this.ownsPost(mapKey, post)) return;
    const now = Date.now();
    for (const [key, record] of this.reusablePosts) {
      if (now - record.at > this.recreateReuseMs) {
        this.reusablePosts.delete(key);
      }
    }
    const qkey = questionKey(machineId, decision);
    const previous = this.reusablePosts.get(qkey);
    if (previous?.timer) clearTimeout(previous.timer);
    const record = { channel: post.channel, ts: post.ts, at: now, mapKey };
    record.timer = setTimeout(async () => {
      if (this.reusablePosts.get(qkey) !== record) return;
      this.reusablePosts.delete(qkey);
      const stillOwned = () => this.ownsPost(mapKey, record);
      if (await this.deletePostByTs(record, stillOwned) && stillOwned()) {
        this.posts.delete(mapKey);
        this.savePostsFile();
      }
    }, this.recreateReuseMs);
    record.timer.unref?.();
    this.reusablePosts.set(qkey, record);
    return record;
  }

  async takeReusablePost(entry) {
    const qkey = questionKey(entry.machineId, entry.decision);
    const record = this.reusablePosts.get(qkey);
    if (!record) return null;
    this.reusablePosts.delete(qkey);
    record.claimed = true;
    if (record.timer) clearTimeout(record.timer);
    await record.cleanup;
    if (Date.now() - record.at > this.recreateReuseMs ||
        !this.ownsPost(record.mapKey, record)) return null;
    return record;
  }

  async onMachineDown(mid, reason) {
    const logDown = !this.machinesDown.has(mid) || this.machineDownReasons.get(mid) !== reason;
    this.machinesDown.add(mid);
    this.machineDownReasons.set(mid, reason);
    const handled = new Set();
    for (const entry of [...this.entries.values()]) {
      if (entry.machineId !== mid) continue;
      if (!entry.post) {
        if (entry.postTimer) clearTimeout(entry.postTimer);
        this.entries.delete(entry.key);
        continue; // unposted items of a down machine are never posted
      }
      entry.machineDown = true;
      this.clock.clearTimeout(entry.reactionTimer);
      handled.add(entry.key);
      if (entry.decision.delivery?.status === "pending") continue;
      // Deleted, not marked: a down machine's question cannot be answered.
      // A still-pending decision is re-posted on machine_up.
      await this.deletePost(entry);
    }
    // Posts restored from the posts file with no live entry get the same
    // treatment — their status cannot be verified while the machine is
    // down, and a pending one is re-posted on machine_up.
    let removedOrphans = false;
    for (const [key, post] of [...this.posts]) {
      if (post.machineId !== mid || handled.has(key)) continue;
      const stillOwned = () => this.ownsPost(key, post);
      if (await this.deletePostByTs(post, stillOwned) && stillOwned()) {
        this.posts.delete(key);
        removedOrphans = true;
      }
    }
    if (removedOrphans) this.savePostsFile();
    if (logDown) this.log(`マシン切断: ${mid} (${reason})`);
  }

  async onMachineUp(mid) {
    const wasDown = this.machinesDown.delete(mid);
    this.machineDownReasons.delete(mid);
    if (wasDown) this.log(`マシン復帰: ${mid}`);
    // Decisions resolved while the machine was down (or while this daemon was
    // down) are reconciled once the created replay has had a moment to arrive.
    setTimeout(() => void this.reconcileMachine(mid), RECONCILE_DELAY_MS);
  }

  async reconcileMachine(mid) {
    const stale = [...this.entries.values()].filter(
      (entry) =>
        entry.machineId === mid &&
        (entry.machineDown ||
          (!entry.post && !entry.postTimer && !entry.resolved)),
    );
    for (const [key, post] of this.posts) {
      if (post.machineId === mid && !this.entries.has(key)) {
        stale.push({
          key,
          machineId: mid,
          machine: { id: mid, label: mid },
          decision: { decision_id: post.decisionId },
          post: { channel: post.channel, ts: post.ts },
          superseded: post.superseded === true,
          resolved: false,
          postTimer: null,
        });
      }
    }
    for (const entry of stale) {
      const did = entry.decision?.decision_id || entry.post?.decisionId;
      if (!did) continue;
      try {
        const current = await this.getDecision(mid, did);
        if (entry.decision?.delivery?.status === "pending") {
          const delivery = current?.delivery && ["pending", "delivered", "failed"].includes(current.delivery.status)
            ? current.delivery
            : { ...entry.decision.delivery, status: "failed", reason: "サーバーの再起動" };
          entry.machineDown = false;
          await this.onUpdated(mid, entry.machine, { ...(current || entry.decision), delivery });
          continue;
        }
        if (!current || current.status !== "pending") {
          await this.onResolved(
            mid,
            current || {
              decision_id: did,
              title: entry.decision?.title || did,
              options: entry.decision?.options || [],
              status: "cancelled",
            },
          );
        } else {
          entry.machineDown = false;
          entry.decision = current;
          if (!this.entries.has(entry.key)) this.entries.set(entry.key, entry);
          if (entry.post) {
            await this.renderPending(entry);
          } else {
            // Its post was deleted while the machine was down.
            await this.postDecision(entry);
          }
          if (entry.reactionDraft) this.armReaction(entry);
        }
      } catch (error) {
        this.log(`decision get に失敗 (${mid}/${did}): ${error.message}`);
      }
    }
  }

  // ---- answering ------------------------------------------------------------

  pendingEntryByTs(ts) {
    for (const entry of this.entries.values()) {
      if (entry.post && entry.post.ts === ts && !entry.resolved && entry.answerReady) return entry;
    }
    return null;
  }

  async submitAnswer(entry, { optionId = null, optionIds = null, text = null, via }) {
    if (entry.resolved || entry.answerPending || !entry.answerReady) return;
    this.clearReaction(entry);
    entry.answerPending = true;
    const did = entry.decision.decision_id;
    const ids = Array.isArray(optionIds) && optionIds.length
      ? optionIds
      : optionId ? [optionId] : [];
    const args = [
      "decision",
      "answer",
      did,
      ...ids,
      "--responder",
      "slack",
      "--machine",
      entry.machineId,
    ];
    if (text) args.push("--text", text);
    this.log(`回答を送信: ${did} option=${ids.join(",") || "-"} via=${via}`);
    const result = await this.runAnswer(args);
    if (result.code === 0) return; // the resolved event updates the post
    entry.answerPending = false;
    const combined = `${result.stdout}\n${result.stderr}`;
    if (combined.includes("decision_already_resolved")) {
      await this.postThreadNote(entry, "ほかの窓口で決定済みでした。");
      return;
    }
    const approvalUrl = combined.match(/https:\/\/login\.tailscale\.com\/\S+/)?.[0];
    if (approvalUrl && !entry.resolved) {
      // The saved machine wants a Tailscale SSH re-approval for a new
      // connection. Keep the answer and resend it until it goes through or
      // the decision resolves, and tell the user where to approve.
      entry.answerRetries = (entry.answerRetries || 0) + 1;
      this.log(`回答を送れません (${did}): Tailscale の承認待ち ${approvalUrl}（${entry.answerRetries}回目）`);
      if (entry.lastApprovalUrl !== approvalUrl) {
        entry.lastApprovalUrl = approvalUrl;
        const machine = entry.machine?.label || entry.machineId;
        await this.postThreadNote(
          entry,
          `回答はまだ ${machine} に届いていません。${machine} への接続に Tailscale の承認が必要です: ${approvalUrl}\n承認すると、この回答を自動で送り直します。`,
        );
      }
      if (entry.answerRetries < ANSWER_RETRY_LIMIT) {
        clearTimeout(entry.answerRetryTimer);
        entry.answerRetryTimer = setTimeout(() => {
          if (!entry.resolved) {
            void this.submitAnswer(entry, { optionId, optionIds, text, via: `${via} (resend)` });
          }
        }, this.config.answerRetryMs ?? ANSWER_RETRY_MS);
        entry.answerRetryTimer.unref?.();
      }
      return;
    }
    const detail =
      combined.trim().split("\n").pop()?.slice(0, 300) || "unknown";
    this.log(`回答の送信に失敗 (${did}): ${detail}`);
    await this.postThreadNote(entry, `回答を送れませんでした: ${detail}`);
  }

  async postThreadNote(entry, text) {
    if (!entry.post) return;
    try {
      await this.slack.postThreadReply(entry.post.ts, text);
    } catch (error) {
      this.log(`スレッドへの書き込みに失敗: ${error.message}`);
    }
  }

  clearReaction(entry) {
    this.clock.clearTimeout(entry.reactionTimer);
    entry.reactionTimer = null;
    entry.reactionDraft = null;
  }

  armReaction(entry) {
    this.clock.clearTimeout(entry.reactionTimer);
    const draft = entry.reactionDraft;
    if (!draft || entry.resolved || entry.machineDown || this.stopped) return;
    entry.reactionTimer = this.clock.setTimeout(() => this.finishReaction(entry, draft).catch(error => this.log(`番号の確定に失敗: ${error.message}`)), Math.max(0, draft.deadline - this.clock.now()));
    entry.reactionTimer?.unref?.();
  }

  stageReaction(entry, {optionIds, text = entry.reactionDraft?.text || "", via, deadline, after = 0, confirmed = true}) {
    if (entry.resolved || entry.answerPending || entry.reactionDraft?.closing) return;
    entry.reactionDraft = {optionIds, text, via, deadline, after, confirmed};
    this.armReaction(entry);
  }

  async readEntryHistory(entry) {
    const [message, replies] = await Promise.all([
      this.slack.message(entry.post.ts), this.slack.replies(entry.post.ts),
    ]);
    if (message?.ts !== entry.post.ts || !Array.isArray(replies)) throw Error("Slack の最新の番号・返信を確認できません");
    return {message, replies};
  }

  async applyEntryHistory(entry, history, before = Infinity) {
    await this.pollEntryReactions(entry, history.message);
    if (!entry.resolved && !entry.answerPending) await this.pollEntryReplies(entry, entry.reactionDraft?.after || 0, before, history.replies);
  }

  async finishReaction(entry, draft, history = null) {
    if (entry.reactionDraft !== draft || draft.checking || entry.resolved || entry.answerPending || entry.machineDown || this.stopped) return;
    draft.checking = true;
    try {
      const latest = history || await this.readEntryHistory(entry);
      if (entry.reactionDraft !== draft || entry.resolved || entry.answerPending || entry.machineDown || this.stopped) return;
      // Apply cancellation, reselection, and replies before locking the draft.
      // A changed draft/deadline must receive its own full grace period.
      await this.applyEntryHistory(entry, latest, draft.deadline);
      if (entry.reactionDraft !== draft || draft.deadline > this.clock.now() || entry.resolved || entry.answerPending || entry.machineDown || this.stopped) return;
      draft.closing = true;
      this.clearReaction(entry);
      if (draft.optionIds.length || draft.text) await this.submitAnswer(entry, {optionId:draft.optionIds[0],optionIds:draft.optionIds,text:draft.text,via:draft.via});
    } catch (error) {
      // Leave the decision pending. The normal history poll retries once the
      // API recovers; an error is never evidence that the selection is intact.
      this.log(`番号の確定を保留（最新履歴を確認できません）: ${error.message}`);
    } finally {
      draft.checking = false;
    }
  }

  removeNumberReaction(entry, reactionName, user) {
    entry.seenReactions.delete(`${reactionName}:${user}`);
    // The numbers carry a multi-select answer; removing an optional
    // :white_check_mark: changes nothing.
    if (reactionName === "white_check_mark" && entry.decision.multi_select) return;
    const index = NUMBER_EMOJIS.indexOf(reactionName);
    const id = entry.decision.options?.[index]?.id;
    if (!id || entry.reactionDraft?.closing || entry.answerPending || entry.resolved) return;
    entry.selection.delete(index);
    entry.lastNumberAt = this.clock.now();
    const draft = entry.reactionDraft;
    if (!draft) return;
    const optionIds = draft.optionIds.filter(value => value !== id);
    if (!optionIds.length && !draft.text) { this.clearReaction(entry); return; }
    this.stageReaction(entry, {...draft,optionIds,deadline:entry.lastNumberAt+REACTION_GRACE_MS});
  }

  // A human reply in the decision thread: a bare number picks that option;
  // anything else is free text (only valid for allow_text decisions).
  async handleThreadReply(entry, text, user = "", timestamp = this.clock.now()) {
    const trimmed = (text || "").normalize("NFKC").trim();
    if (!trimmed) return;
    const options = entry.decision.options || [];
    const numbers = trimmed.match(/^\d[\d\s,、]*$/)
      ? trimmed.split(/[\s,、]+/).filter(Boolean).map(Number)
      : null;
    if (numbers && numbers.length > 0) {
      const picked = [
        ...new Set(
          numbers
            .map((n) => n - 1)
            .filter((index) => index >= 0 && index < options.length)
            .map((index) => options[index].id),
        ),
      ];
      const acceptsMany = entry.decision.multi_select === true;
      const ids = acceptsMany ? picked : picked.slice(0, 1);
      if (ids.length > 0) {
        // A numbered reply replaces the picks, so a later number reaction
        // adds to these instead of starting over.
        if (acceptsMany) {
          entry.selection.clear();
          for (const id of ids) entry.selection.add(options.findIndex((option) => option.id === id));
        }
        if (entry.reactionDraft) {
          this.stageReaction(entry,{optionIds:ids,via:`slack reply by ${user || "?"}`,deadline:this.clock.now()+REACTION_GRACE_MS});
          return;
        }
        await this.submitAnswer(entry, {
          optionId: ids[0],
          optionIds: ids,
          via: `slack reply by ${user || "?"}`,
        });
        return;
      }
    }
    if (entry.decision.allow_text) {
      const draft = entry.reactionDraft;
      const deadline = draft?.deadline ?? (entry.lastNumberAt === undefined ? 0 : entry.lastNumberAt + REACTION_GRACE_MS);
      if (draft || this.clock.now() < deadline) {
        if (timestamp > deadline) return;
        entry.selection.clear();
        if (draft?.closing) {draft.optionIds=[];draft.text=trimmed;draft.via=`slack reply by ${user || "?"}`;draft.confirmed=false;}
        else this.stageReaction(entry,{optionIds:[],text:trimmed,via:`slack reply by ${user || "?"}`,deadline,after:draft?.after||0,confirmed:false});
        return;
      }
      await this.submitAnswer(entry, {
        text: trimmed,
        via: `slack reply by ${user || "?"}`,
      });
      return;
    }
    await this.postThreadNote(
      entry,
      "この判断待ちは自由記述を受け付けていません。数字のリアクションか、番号の返信で選んでください。",
    );
  }

  async handleReaction(entry, reactionName, user = "", timestamp = 0) {
    if (entry.resolved || entry.answerPending || entry.reactionDraft?.closing) return;
    const options = entry.decision.options || [];
    const multiSelect = entry.decision.multi_select === true;
    // The numbers alone carry a multi-select answer; an optional
    // :white_check_mark: changes nothing.
    if (multiSelect && reactionName === "white_check_mark") return;
    const index = NUMBER_EMOJIS.indexOf(reactionName);
    if (index === -1) return;
    if (index >= options.length) return;
    entry.lastNumberAt = this.clock.now();
    entry.lastNumberEventTs = timestamp;
    if (multiSelect) {
      // Every number counts; the whole selection is sent once the grace
      // period after the last number change ends, as for a single choice.
      entry.selection.add(index);
      const sorted = [...entry.selection].sort((a, b) => a - b);
      const draft = entry.reactionDraft;
      this.stageReaction(entry,{optionIds:sorted.map(index=>options[index].id),via:`slack reaction :${reactionName}: by ${user || "?"}`,deadline:entry.lastNumberAt+REACTION_GRACE_MS,after:draft?.after||timestamp});
      const picked = sorted
        .map((pickedIndex) => `:${NUMBER_EMOJIS[pickedIndex]}:`)
        .join(" ");
      await this.postThreadNote(
        entry,
        `選択中: ${picked} — 最後の番号操作から${REACTION_GRACE_MS/1000}秒たつと、まとめて送ります。`,
      );
      return;
    }
    this.stageReaction(entry,{optionIds:[options[index].id],via:`slack reaction :${reactionName}: by ${user || "?"}`,deadline:entry.lastNumberAt+REACTION_GRACE_MS,after:timestamp});
  }

  // ---- Socket Mode ------------------------------------------------------------

  async socketLoop() {
    while (!this.stopped) {
      let url;
      try {
        url = await this.slack.openSocketUrl();
      } catch (error) {
        this.log(`Socket Mode URL の取得に失敗: ${error.message}`);
        await sleep(SOCKET_RECONNECT_MS);
        continue;
      }
      await this.runSocket(url);
      if (!this.stopped) await sleep(SOCKET_RECONNECT_MS);
    }
  }

  runSocket(url) {
    return new Promise((resolve) => {
      let settled = false;
      const finish = () => {
        if (settled) return;
        settled = true;
        this.socketAbort.signal.removeEventListener("abort", onAbort);
        resolve();
      };
      const onAbort = () => {
        try {
          ws.close();
        } catch {}
        finish();
      };
      const ws = new WebSocket(url);
      this.socketAbort.signal.addEventListener("abort", onAbort, { once: true });
      ws.addEventListener("message", (event) => {
        let envelope;
        try {
          envelope = JSON.parse(String(event.data));
        } catch {
          return;
        }
        if (envelope?.envelope_id) {
          try {
            ws.send(JSON.stringify({ envelope_id: envelope.envelope_id }));
          } catch {}
        }
        if (envelope?.type === "disconnect") {
          try {
            ws.close();
          } catch {}
          finish();
          return;
        }
        if (envelope?.payload) void this.handleSocketPayload(envelope.payload);
      });
      ws.addEventListener("close", finish);
      ws.addEventListener("error", () => {
        try {
          ws.close();
        } catch {}
        finish();
      });
    });
  }

  async handleSocketPayload(payload) {
    const event = payload?.type === "event_callback" ? payload.event : payload;
    if (event?.type === "reaction_removed") {
      const entry=this.pendingEntryByTs(event.item?.ts);
      if (entry && this.eventIsCurrent(entry,event.event_ts)) this.removeNumberReaction(entry,event.reaction,event.user||"");
      return;
    }
    if (event?.type === "reaction_added") {
      if (this.botUserId && event.user === this.botUserId) return;
      if (event.item?.type !== "message" || !event.item?.ts) return;
      const entry = this.pendingEntryByTs(event.item.ts);
      if (!entry) return;
      if (!this.eventIsCurrent(entry, event.event_ts)) return;
      const marker = `${event.reaction}:${event.user || ""}`;
      const eventKey = `${marker}:${event.event_ts || ""}`;
      if (entry.seenEvents.has(eventKey)) return;
      if (!entry.answerAfter && entry.seenReactions.has(marker)) return;
      entry.seenEvents.add(eventKey);
      entry.seenReactions.add(marker);
      // A reply already present after the reaction wins even when Socket
      // Mode delivered the reaction first. Saved decisions stay first-answer-wins.
      await this.handleReaction(entry,event.reaction,event.user||"",Number(event.event_ts)||0);
      if (!entry.resolved && !entry.answerPending) await this.pollEntryReplies(entry, Number(event.event_ts)||0);
      return;
    }
    if (event?.type === "message") {
      if (event.subtype && event.subtype !== "file_share") return;
      if (event.bot_id || (this.botUserId && event.user === this.botUserId)) {
        return;
      }
      const threadTs = event.thread_ts;
      if (!threadTs) return;
      const entry = this.pendingEntryByTs(threadTs);
      if (!entry) return;
      if (event.ts && event.ts === entry.post?.ts) return;
      if (!this.eventIsCurrent(entry, event.ts) || entry.seenReplies.has(event.ts)) return;
      if (event.ts) entry.seenReplies.add(event.ts);
      await this.handleThreadReply(entry, event.text || "", event.user || "", Number(event.ts)*1000);
    }
  }

  // ---- history polling fallback ----------------------------------------------
  // Socket Mode events can land on another consumer's connection (ai_guard
  // opens its own). Missed answers are recovered by reading channel history.

  _schedulePoll() {
    if (this.stopped) return;
    this.pollTimer = setTimeout(async () => {
      try {
        await this.pollOnce();
      } catch (error) {
        this.log(`履歴ポーリングに失敗: ${error.message}`);
      }
      this._schedulePoll();
    }, this.config.pollIntervalMs);
  }

  async pollOnce() {
    for (const entry of this.entries.values()) {
      if (!entry.post || entry.resolved || entry.answerPending || entry.machineDown) {
        continue;
      }
      if (!entry.answerReady && !(await this.establishAnswerBaseline(entry))) continue;
      try {
        const draft = entry.reactionDraft;
        const history = await this.readEntryHistory(entry);
        if (entry.reactionDraft !== draft || entry.resolved || entry.answerPending || entry.machineDown || this.stopped) continue;
        await this.applyEntryHistory(entry, history);
        const pending = entry.reactionDraft;
        if (pending && pending.deadline <= this.clock.now()) await this.finishReaction(entry, pending, history);
      } catch (error) {
        this.log(`履歴の確認を保留: ${error.message}`);
      }
    }
  }

  async pollEntryReactions(entry, message) {
    if (!entry.answerReady) return;
    if (message === undefined) {
      try { message = await this.slack.message(entry.post.ts); }
      catch { return false; }
    }
    const present=new Set((message?.reactions||[]).flatMap(reaction=>(reaction.users||[]).filter(user=>user!==this.botUserId).map(user=>`${reaction.name}:${user}`)));
    for (const marker of [...entry.seenReactions]) if (!present.has(marker)) {
      const split=marker.indexOf(":");this.removeNumberReaction(entry,marker.slice(0,split),marker.slice(split+1));
    }
    const multiSelect = entry.decision.multi_select === true;
    const options = entry.decision.options || [];
    for (const reaction of message?.reactions || []) {
      const users = (reaction.users || []).filter((u) => u !== this.botUserId);
      if (users.length === 0) continue;
      const marker = `${reaction.name}:${users[0]}`;
      if (entry.seenReactions.has(marker)) continue;
      if (multiSelect && reaction.name === "white_check_mark") {
        // Optional; numbers alone carry the answer.
        entry.seenReactions.add(marker);
        continue;
      }
      const index = NUMBER_EMOJIS.indexOf(reaction.name);
      if (index === -1 || index >= options.length) continue;
      entry.seenReactions.add(marker);
      await this.handleReaction(entry,reaction.name,users[0]);
      if (!multiSelect) return;
    }
  }

  async pollEntryReplies(entry, after = 0, before = Infinity, messages) {
    if (!entry.answerReady) return;
    if (messages === undefined) {
      try { messages = await this.slack.replies(entry.post.ts); }
      catch { return false; }
    }
    const postTs = entry.post.ts;
    const editing = !!entry.reactionDraft || (entry.lastNumberAt !== undefined && this.clock.now() < entry.lastNumberAt + REACTION_GRACE_MS);
    const fresh = messages
      .filter((message) => message.ts && Number(message.ts) > Math.max(Number(postTs), after) && Number(message.ts)*1000 <= before)
      .filter((message) => this.eventIsCurrent(entry, message.ts) && !entry.seenReplies.has(message.ts))
      .filter(
        (message) =>
          message.user !== this.botUserId &&
          !message.bot_id &&
          message.subtype !== "bot_message" &&
          (!message.subtype || message.subtype === "file_share"),
      )
      .sort((a, b) => (Number(a.ts) - Number(b.ts)) * (editing ? 1 : -1));
    for (const message of fresh) {
      entry.seenReplies.add(message.ts);
      await this.handleThreadReply(entry, message.text || "", message.user || "", Number(message.ts)*1000);
      if (entry.answerPending || entry.resolved) return;
    }
  }
}

// --- process plumbing -----------------------------------------------------------

function spawnDecisionWatch(config, logFn) {
  const bin = resolveIkesuBin(config, logFn);
  if (!bin) {
    return {
      lines: (async function* () {
        throw new Error(
          `ikesu 実行ファイルが見つかりません (IKESU_BIN_PATH=${config.ikesuBin})。` +
            "PATH・/opt/homebrew/bin・~/.local/bin を確認してください",
        );
      })(),
      close() {},
    };
  }
  const child = spawn(
    bin,
    ["decision", "watch", "--all-machines"],
    { stdio: ["ignore", "pipe", "pipe"] },
  );
  child.stderr.on("data", (chunk) => {
    for (const line of String(chunk).split("\n")) {
      if (line.trim()) logFn(`watch stderr: ${line.trim()}`);
    }
  });
  const rl = readline.createInterface({ input: child.stdout });
  let resolveExit;
  const exited = new Promise((resolve) => {
    resolveExit = resolve;
    child.on("exit", resolve);
  });
  return {
    lines: (async function* () {
      try {
        for await (const raw of rl) {
          if (!raw.trim()) continue;
          try {
            yield JSON.parse(raw);
          } catch {
            logFn(`watch の JSON でない行を捨てました: ${raw.slice(0, 120)}`);
          }
        }
        const code = await exited;
        throw new Error(`decision watch exited (code ${code})`);
      } finally {
        rl.close();
        try {
          child.kill();
        } catch {}
      }
    })(),
    close() {
      rl.close();
      try {
        child.kill();
      } catch {}
      resolveExit?.(0);
    },
  };
}

function createRunAnswer(config, logFn = () => {}) {
  return (args) => {
    const bin = resolveIkesuBin(config, logFn);
    if (!bin) {
      return Promise.resolve({
        code: 127,
        stdout: "",
        stderr:
          `ikesu 実行ファイルが見つかりません (IKESU_BIN_PATH=${config.ikesuBin})。` +
          "PATH・/opt/homebrew/bin・~/.local/bin を確認してください",
      });
    }
    return execFileText(bin, args, { timeoutMs: 60_000 });
  };
}

function createGetDecision(config, logFn = () => {}) {
  return async (machineId, decisionId) => {
    const bin = resolveIkesuBin(config, logFn);
    if (!bin) {
      throw new Error(
        `ikesu 実行ファイルが見つかりません (IKESU_BIN_PATH=${config.ikesuBin})。` +
          "PATH・/opt/homebrew/bin・~/.local/bin を確認してください",
      );
    }
    const result = await execFileText(
      bin,
      ["decision", "get", decisionId, "--machine", machineId],
      { timeoutMs: 60_000 },
    );
    if (result.code !== 0) {
      throw new Error(result.stderr.trim() || `exit ${result.code}`);
    }
    const parsed = JSON.parse(result.stdout);
    return parsed?.result?.decision || null;
  };
}

// --- singleton ensure -----------------------------------------------------------

function pidAlive(pid) {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

function pidLooksOurs(pid) {
  const out = execFileTextSync("ps", ["-o", "command=", "-p", String(pid)]);
  return out.includes("slack-decisions.mjs");
}

function daemonPidPath(stateDir) {
  return path.join(stateDir, DAEMON_PID_FILE);
}

function readDaemonPid(stateDir) {
  try {
    const parsed = JSON.parse(fs.readFileSync(daemonPidPath(stateDir), "utf8"));
    return Number(parsed.pid) || 0;
  } catch {
    return 0;
  }
}

function daemonRunning(stateDir) {
  const pid = readDaemonPid(stateDir);
  return pid > 0 && pidAlive(pid) && pidLooksOurs(pid);
}

function writeDaemonPid(stateDir) {
  fs.mkdirSync(stateDir, { recursive: true });
  fs.writeFileSync(
    daemonPidPath(stateDir),
    JSON.stringify({ pid: process.pid, started: Date.now() }),
    { mode: 0o600 },
  );
}

function shellQuote(value) {
  return `'${String(value).replace(/'/g, "'\\''")}'`;
}

async function ensureDaemon(config, env) {
  fs.mkdirSync(config.stateDir, { recursive: true });
  const lockDir = path.join(config.stateDir, "ensure.lock");
  // mkdir is atomic: it serializes concurrent event-hook invocations.
  for (;;) {
    try {
      fs.mkdirSync(lockDir);
      break;
    } catch {
      let age = Number.MAX_SAFE_INTEGER;
      try {
        age = Date.now() - fs.statSync(lockDir).mtimeMs;
      } catch {}
      if (age > 60_000) {
        fs.rmSync(lockDir, { recursive: true, force: true });
        continue;
      }
      await sleep(200);
      if (age > 10_000) return; // another ensure is mid-flight
    }
  }
  try {
    if (daemonRunning(config.stateDir)) {
      log(`デーモンは起動済み (pid ${readDaemonPid(config.stateDir)})`);
      return;
    }
    let startedAt = 0;
    try {
      startedAt = JSON.parse(
        fs.readFileSync(path.join(config.stateDir, "starting.json"), "utf8"),
      ).started;
    } catch {}
    if (Date.now() - startedAt < 30_000) {
      log("起動中のデーモンがあるため何もしません");
      return;
    }

    const pluginRoot = path.dirname(fileURLToPath(import.meta.url));
    const exportsList = [
      ["IKESU_PLUGIN_CONFIG_DIR", config.configDir],
      ["IKESU_PLUGIN_STATE_DIR", config.stateDir],
      ["IKESU_SOCKET_PATH", env.IKESU_SOCKET_PATH || ""],
      ["IKESU_BIN_PATH", resolveIkesuBin(config, log) || config.ikesuBin],
      ["PATH", env.PATH || ""],
    ]
      .filter(([, value]) => value)
      .map(([key, value]) => `${key}=${shellQuote(value)}`)
      .join(" ");
    const inner = `export ${exportsList}; exec node ${shellQuote(path.join(pluginRoot, "slack-decisions.mjs"))} run`;
    const daemonBin = resolveIkesuBin(config, log);
    if (!daemonBin) {
      log(
        `ikesu 実行ファイルが見つかりません (IKESU_BIN_PATH=${config.ikesuBin})。` +
          "デーモンを起動できません",
      );
      return;
    }
    const result = await execFileText(
      daemonBin,
      [
        "run",
        "--label",
        RUN_LABEL,
        "--cwd",
        pluginRoot,
        "--completion",
        "none",
        "--",
        "sh",
        "-c",
        inner,
      ],
      { timeoutMs: 15_000 },
    );
    if (result.code !== 0) {
      log(`ikesu run に失敗: ${(result.stderr || result.stdout).trim()}`);
      return;
    }
    fs.writeFileSync(
      path.join(config.stateDir, "starting.json"),
      JSON.stringify({ started: Date.now() }),
      { mode: 0o600 },
    );
    log(`デーモンを ikesu run ジョブとして起動しました (label=${RUN_LABEL})`);
  } finally {
    fs.rmSync(lockDir, { recursive: true, force: true });
  }
}

// --- artifact delivery ----------------------------------------------------------

function usage() {
  process.stderr.write(
    [
      "usage:",
      "  slack-decisions.mjs [run|ensure|check-sabera]",
      "  slack-decisions.mjs deliver <file> [--title T] [--comment C]",
      "  slack-decisions.mjs deliver-context   (plugin action: path from",
      "                                       IKESU_PLUGIN_CONTEXT_JSON.selected_text)",
    ].join("\n") + "\n",
  );
}

// Uploads the file to the configured Slack channel, then notifies the Sabera
// hub ("「<題名>」を Slack に送りました"). The notify is skipped silently when
// the hub socket is absent.
async function deliverFile(
  config,
  creds,
  { filePath, title = "", comment = "" },
) {
  const slack = new SlackClient({
    token: creds.token,
    channel: creds.channel,
    apiBase: config.apiBase,
  });
  const result = await slack.uploadFile({ filePath, title, comment });
  const display = title || path.basename(result.path);
  const notified = await saberaNotify(config.saberaSocket, {
    text: `「${display}」を Slack に送りました`,
    from: "slack-decisions",
  });
  return { ...result, notified };
}

async function deliverMain(config, args) {
  let filePath = "";
  let title = "";
  let comment = "";
  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i];
    if (arg === "--title") {
      title = args[i + 1] ?? "";
      i += 1;
    } else if (arg.startsWith("--title=")) {
      title = arg.slice("--title=".length);
    } else if (arg === "--comment") {
      comment = args[i + 1] ?? "";
      i += 1;
    } else if (arg.startsWith("--comment=")) {
      comment = arg.slice("--comment=".length);
    } else if (arg.startsWith("--")) {
      process.stderr.write(`unknown option: ${arg}\n`);
      return 2;
    } else if (!filePath) {
      filePath = arg;
    } else {
      process.stderr.write(`unexpected argument: ${arg}\n`);
      return 2;
    }
  }
  if (!filePath) {
    usage();
    return 2;
  }
  const creds = loadCredentials(config);
  if (!creds.token || !creds.channel) {
    process.stderr.write(
      "Slack 資格情報が読めません（トークンまたはチャンネルなし）。\n",
    );
    return 1;
  }
  try {
    const result = await deliverFile(config, creds, {
      filePath,
      title,
      comment,
    });
    process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
    return 0;
  } catch (error) {
    process.stderr.write(`deliver に失敗: ${error?.message || error}\n`);
    return 1;
  }
}

// Plugin actions run a fixed argv, so the file path travels in
// IKESU_PLUGIN_CONTEXT_JSON.selected_text — the selection the user invoked the
// "deliver" action on. Relative paths resolve against the pane's cwd.
async function deliverContextMain(config) {
  let context = {};
  try {
    context = JSON.parse(process.env.IKESU_PLUGIN_CONTEXT_JSON || "{}");
  } catch {
    context = {};
  }
  const selected = String(context.selected_text || "")
    .split("\n")
    .map((line) => line.trim())
    .find(Boolean);
  if (!selected) {
    process.stderr.write(
      "deliver: ペインでファイルパスを選択してから呼んでください " +
        "(IKESU_PLUGIN_CONTEXT_JSON.selected_text が空です)\n",
    );
    return 1;
  }
  const base = context.focused_pane_cwd || context.workspace_cwd;
  const filePath =
    path.isAbsolute(selected) || !base ? selected : path.resolve(base, selected);
  return deliverMain(config, [filePath]);
}

// --- entry point -----------------------------------------------------------------

export async function gateCheck(config, userInfo = os.userInfo) {
  if (!config.enabled) {
    log("設定で無効化されています (enabled=false)");
    return false;
  }
  const allowed =
    typeof config.allowedUser === "string" ? config.allowedUser.trim() : "";
  if (allowed) {
    const user = userInfo().username;
    if (user !== allowed) {
      log(
        `このマシンでは Slack 送信をしません (whoami=${user}; 許可: ${allowed})`,
      );
      return false;
    }
  }
  return true;
}

export async function main({ argv = process.argv, userInfo = os.userInfo } = {}) {
  const mode = argv[2] || "run";
  const config = loadConfig(process.env);

  if (mode === "check-sabera") {
    const state = await saberaGlassesState(config.saberaSocket);
    process.stdout.write(
      `${JSON.stringify({ socket: config.saberaSocket, glasses: state })}\n`,
    );
    return;
  }

  if (!(await gateCheck(config, userInfo))) return;

  if (mode === "ensure") {
    await ensureDaemon(config, process.env);
    return;
  }

  if (mode === "deliver") {
    const code = await deliverMain(config, argv.slice(3));
    if (code) process.exit(code);
    return;
  }

  if (mode === "deliver-context") {
    const code = await deliverContextMain(config);
    if (code) process.exit(code);
    return;
  }

  if (mode !== "run") {
    usage();
    process.exit(2);
  }

  const creds = loadCredentials(config);
  if (!creds.token || !creds.channel) {
    log("Slack 資格情報が読めません（トークンまたはチャンネルなし）。停止します。");
    return;
  }
  if (daemonRunning(config.stateDir)) {
    log(
      `すでにデーモンが動いています (pid ${readDaemonPid(config.stateDir)})。終了します。`,
    );
    return;
  }

  const slack = new SlackClient({
    token: creds.token,
    appToken: creds.appToken,
    channel: creds.channel,
    apiBase: config.apiBase,
  });
  slack.mention = creds.mention;

  let botUserId = "";
  try {
    const auth = await slack.authTest();
    botUserId = auth.user_id || "";
    log(`Slack 接続OK (bot=${botUserId}, channel=${creds.channel})`);
  } catch (error) {
    log(`Slack auth.test に失敗: ${error.message}。停止します。`);
    return;
  }

  writeDaemonPid(config.stateDir);
  const daemon = new SlackDecisionsDaemon({
    config,
    slack,
    botUserId,
    clientViews: new ClientViews(),
    spawnWatch: () => Promise.resolve(spawnDecisionWatch(config, log)),
    runAnswer: createRunAnswer(config, log),
    getDecision: createGetDecision(config, log),
    glassesState: () => saberaGlassesState(config.saberaSocket),
    notifyConfig: async () => {
      const result = await createRunAnswer(config, log)(["config", "notify", "--json"]);
      if (result.code !== 0) throw new Error(`ikesu config notify --json が失敗 (code ${result.code}): ${String(result.stderr || "").trim().slice(0, 200)}`);
      return JSON.parse(result.stdout);
    },
    log,
    postsFilePath: path.join(config.stateDir, POSTS_FILE),
  });
  await daemon.start();
  log("watch 開始 (ikesu decision watch --all-machines)");

  const shutdown = () => {
    void daemon.stop().then(() => process.exit(0));
  };
  process.on("SIGINT", shutdown);
  process.on("SIGTERM", shutdown);
}

const invokedAsScript = (() => {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return fs.realpathSync(entry) === fs.realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
})();

if (invokedAsScript) {
  main().catch((error) => {
    log(`fatal: ${error?.stack || error}`);
    process.exit(1);
  });
}

export {
  localMediaPaths,
  localPagePaths,
  attachableMedia,
  attachablePages,
  buildDecisionBlocks,
  createRunAnswer,
  resolveIkesuBin,
  optionBlockChunks,
  decisionKey,
  deliverFile,
  fallbackText,
  fmtDeadline,
  loadConfig,
  loadCredentials,
  parseEnvFile,
  saberaGlassesState,
  saberaNotify,
  SlackClient,
  wsUnixRequest,
};
