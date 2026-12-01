// 中継から届く接続を受け持つ。握手・ペアリング・通知・操作（PROTOCOL.md 3〜3.5・5）。
import path from 'node:path';
import { createHash, randomBytes } from 'node:crypto';
import { Assembler, encodeMessage, NoiseResponder } from './noise-channel.mjs';
import { addDevice, b64u, loadDevices, revokeDevice } from './devices.mjs';
import { constantEqual, Pairing, verifyOperate } from './pairing.mjs';
import { appTag } from './relay-client.mjs';
import { validateAnswer, validateShown } from './messages.mjs';
import { openLocalMedia } from './media-fetch.mjs';
import { MAX_FILE_BYTES, Screen, saveIncomingFile, serverAlive, shellQuote, validSize } from './screen.mjs';

const MAX_SCREEN_INPUT = 64 * 1024;
const MAX_ACTIVE_MEDIA_FETCHES = 2;
const MEDIA_CHUNK_BYTES = 32 * 1024;
const REQUEST_ID_RE = /^[A-Za-z0-9_-]{1,64}$/;

const ONLY = (object, keys) => object && typeof object === 'object' && !Array.isArray(object) && Object.keys(object).every(key => keys.includes(key));
const HANDSHAKE_WINDOW_MS = 60_000;
const HANDSHAKE_FAILURES_PER_WINDOW = 10;
const FAILURE_IDS_KEPT = 256;
const MAX_SESSIONS = 16;

class Session {
  constructor(hub, key, role, id) {
    Object.assign(this, { hub, key, role, id, closed: false, ready: false, operating: false, beatN: 0, device: null, activeMediaFetches: new Map(), assembler: new Assembler(), chunkBeats: new Map() });
    this.noise = new NoiseResponder({ staticKey: hub.noiseKey, room: hub.roomBytes, now: hub.now });
    this.handshakeTimer = setTimeout(() => this.close(), hub.handshakeMs); this.handshakeTimer.unref?.();
  }
  abortMediaFetches() {
    for (const controller of this.activeMediaFetches.values()) controller.abort();
    this.activeMediaFetches.clear();
  }
  close(failedHandshake = false, notifyRelay = true) {
    if (this.closed) return;
    this.closed = true;
    if (failedHandshake) this.hub.noteHandshakeFailure(this.id);
    this.abortMediaFetches();
    clearTimeout(this.handshakeTimer); this.stopOperating(false); this.closeScreen(false);
    if (this.slot) this.hub.pairing?.release(this.slot);
    if (this.candidate) this.hub.pairing?.dropCandidate(this.candidate);
    // A newer connection under the same id (see onOpen) stays registered.
    if (this.hub.sessions.get(this.key) === this) this.hub.sessions.delete(this.key);
    if (notifyRelay) this.hub.transport.closeConn(this.key);
  }
  send(value) {
    if (this.closed || !this.ready) return false;
    if (this.noise.needsRenewal) { this.close(); return false; }
    try {
      for (const part of encodeMessage(value, () => (this.messageId = ((this.messageId ?? 0) + 1) >>> 0))) {
        if (this.hub.transport.sendData(this.key, this.noise.encrypt(part)) === false) throw Error('中継につながっていません');
      }
      return true;
    } catch (error) {
      this.hub.log(`送信に失敗: ${error.message}`);
      this.close();
      return false;
    }
  }
  async onData(buffer) {
    if (this.closed) return;
    if (!this.ready) { this.handshake(buffer); return; }
    let message;
    try {
      const plain = this.noise.decrypt(buffer);
      // 分割したメッセージは、顔・指紋で開いた後の回答（画像つき）だけが使う。開く前は溜めさせない。
      if (plain[0] === 0x01 && !(this.role === 'app' && this.operating)) { this.close(); return; }
      // 分割したメッセージごとに、最初の1通が届いたときの心拍を覚える。ファイルと回答の画像は届き終えるまでに心拍が進むので、
      // それだけは送り始めの時点で比べる（キー入力は届き終えた時点で比べる。中継が途中で止めた古い入力を打たないため）。
      const chunkId = plain[0] === 0x01 && plain.length >= 6 ? plain.readUInt32BE(1) : null;
      if (chunkId !== null && !this.chunkBeats.has(chunkId)) this.chunkBeats.set(chunkId, this.beatN);
      message = this.assembler.push(plain);
      this.messageBeat = this.beatN;
      this.startBeat = this.beatN;
      if (chunkId !== null && message !== undefined) { this.startBeat = this.chunkBeats.get(chunkId); this.chunkBeats.delete(chunkId); }
    } catch { this.close(); return; }
    if (message === undefined) return;
    try { await (this.role === 'pair' ? this.onPair(message) : this.onApp(message)); }
    catch (error) { this.hub.log(`処理に失敗: ${error.message}`); this.close(); }
  }
  handshake(buffer) {
    try {
      const remote = this.noise.receiveFirst(buffer);
      if (this.role === 'app') {
        this.device = this.hub.devices.find(device => device.device === b64u(this.id));
        if (!this.device || !constantEqual(this.device.noise_pub, b64u(remote))) { this.close(true); return; }
      } else {
        this.slot = this.hub.pairing?.matches(this.id) ? this.hub.pairing.reserve() : null;
        if (!this.slot) { this.close(true); return; }
      }
      const reply = this.noise.reply();
      this.hub.transport.sendData(this.key, reply);
      this.ready = true; clearTimeout(this.handshakeTimer);
      this.remote = remote;
      if (this.role === 'app') { this.hub.log(`${this.device.name} が接続しました`); this.sendNotice(); }
    } catch { this.close(true); }
  }
  async onPair(message) {
    if (this.paired || this.candidate || !ONLY(message, ['type', 'proof', 'name', 'operate']) || message.type !== 'pair') { this.close(); return; }
    const pairing = this.hub.pairing;
    const result = pairing?.submitProof(this.slot, { h: this.noise.hash, proof: message.proof, name: message.name, operate: message.operate, noisePublic: this.remote });
    if (!result || result.error) {
      if (result?.error === 'proof') this.hub.log('ペアリングの proof が合いません');
      if (result?.error === 'proof' && !pairing.active) this.hub.log('外れが続いたため、この QR を無効にしました');
      this.close(); return;
    }
    this.candidate = result.candidate; this.candidate.session = this;
    this.hub.log(`ペアリング候補が来ました（${this.candidate.name}）。PC の端末に 6 桁を入力してください`);
    this.hub.onCandidate?.(this.candidate);
  }
  // ---- ふだんの接続 ----
  can(permission) { return this.device.permissions.includes(permission); }
  async sendNotice() {
    if (!this.ready || this.closed || !this.can('notify')) return;
    try {
      const decisions = (await this.hub.snapshot()).map(item => ({ id: item.id, title: item.raw_title ?? item.title ?? '', origin: item.location ?? '',
        created_unix_ms: this.hub.createdOf?.(item.id) ?? item.created_unix_ms ?? 0, notify: item.notify !== false }));
      this.send({ type: 'notice', decisions });
    } catch (error) { this.hub.log(`通知の作成に失敗: ${error.message}`); }
  }
  async sendSnapshot() {
    if (!this.operating) return;
    const decisions = await this.hub.snapshot();
    if (!this.operating) return;
    this.send({ type: 'snapshot', decisions });
  }
  startOperating() {
    this.stopOperating(false);
    this.operating = true; this.touch();
    if (this.send({ type: 'operate_ok', until: this.until }) === false) return;
    this.beatTimer = setInterval(() => this.send({ type: 'beat', n: ++this.beatN }), this.hub.beatMs);
    this.beatTimer.unref?.();
    void this.sendSnapshot().catch(() => this.close());
  }
  touch() {
    clearTimeout(this.idleTimer);
    this.until = this.hub.now() + this.hub.idleMs;
    this.idleTimer = setTimeout(() => this.stopOperating(true), this.hub.idleMs); this.idleTimer.unref?.();
  }
  stopOperating(notify) {
    clearTimeout(this.idleTimer); clearInterval(this.beatTimer);
    this.abortMediaFetches();
    const was = this.operating;
    this.operating = false;
    this.closeScreen(true);
    // 終わった接続は閉じる。同じ握手ハッシュへの古い署名を送り直して開き直すことをさせない。
    // アプリはつなぎ直し、新しい握手ハッシュに顔・指紋で署名し直す。
    if (was && notify) { this.send({ type: 'operate_expired' }); this.close(); }
  }
  fresh(message, fromStart = false) {
    if (message.beat === undefined) return true;
    // まだ送っていない番号の心拍は受けない。
    const at = (fromStart ? this.startBeat : this.messageBeat) ?? this.beatN;
    return Number.isInteger(message.beat) && message.beat <= this.beatN && at - message.beat < 2;
  }
  // ---- 画面（PROTOCOL.md 4章）。見るには screen、打つには input の権限と新しい心拍が要る ----
  closeScreen(notify) {
    const screen = this.screen; if (!screen) return;
    this.screen = null; screen.close();
    if (notify) this.send({ type: 'screen_closed', screen: screen.id });
  }
  async onScreen(message) {
    const type = message.type;
    const deny = text => { this.hub.log(`${this.device.name}: 画面の要求（${type}）を断りました: ${text}`); this.send({ type: 'error', message: text }); };
    if (!this.operating) { deny('operate required'); return; }
    if (type === 'screen_open') {
      if (!ONLY(message, ['type', 'cols', 'rows']) || !validSize(message.cols, message.rows)) { this.close(); return; }
      if (!this.can('screen')) { deny('permission denied'); return; }
      this.closeScreen(true);
      // サーバーの確認は1本ずつ。待っている間に届いた screen_open は、最後の大きさだけを覚えて、確認の後に使う
      // （要求の数だけ確認のプロセスを起こさない。PTY も2つ作らない）。
      if (this.screenChecking) { this.screenWanted = message; return; }
      this.screenChecking = true;
      let alive;
      try { alive = await this.hub.checkServer(); } finally { this.screenChecking = false; }
      if (this.screenWanted) { message = this.screenWanted; this.screenWanted = null; }
      if (!alive) { deny('ikesu のサーバーにつながりません'); return; }
      if (!this.operating || this.closed || !this.can('screen')) return;
      this.closeScreen(true);
      const id = this.hub.nextScreenId++;
      try {
        // スマホごとに、最後に見ていたスペースとタブを覚えるファイル。アプリを離れて戻ったとき、新しい画面がそこから始まる。
        const selectionFile = this.hub.configDir && /^[A-Za-z0-9_-]+$/.test(this.device.device) ? path.join(this.hub.configDir, 'screens', `${this.device.device}.json`) : undefined;
        this.screen = this.hub.openScreen({ id, cols: message.cols, rows: message.rows, selectionFile,
          onData: (seq, bytes) => this.send({ type: 'screen_data', screen: id, seq, data: bytes.toString('base64') }),
          onExit: info => {
            if (!info?.closedByUs) this.hub.log(`${this.device.name}: 画面の ikesu が終わりました（終了コード ${info?.exitCode}、シグナル ${info?.signal}）: ${JSON.stringify(info?.head?.toString('utf8').replace(/\x1b\[[0-9;?]*[A-Za-z]/g, '').slice(0, 200))}`);
            if (this.screen?.id === id) { this.screen = null; this.send({ type: 'screen_closed', screen: id }); }
          } });
      } catch (error) { this.hub.log(`画面を開けません: ${error.message}`); deny('画面を開けません'); return; }
      this.touch();
      this.hub.log(`${this.device.name}: 画面を開きました（${message.cols}×${message.rows}）`);
      this.send({ type: 'screen_opened', screen: id, cols: message.cols, rows: message.rows });
      return;
    }
    const screen = this.screen;
    if (type === 'screen_input') {
      if (!ONLY(message, ['type', 'screen', 'beat', 'data']) || typeof message.data !== 'string' || message.data.length > MAX_SCREEN_INPUT * 2) { this.close(); return; }
      if (!this.can('input')) { deny('permission denied'); return; }
      // 打つときは心拍が必須。古い心拍のキー入力は、遅れて届いたものとして捨てる（PROTOCOL.md 3.5）。
      if (!Number.isInteger(message.beat) || !this.fresh(message)) { deny('stale beat'); return; }
      if (!screen || screen.id !== message.screen) {
        this.hub.log(`${this.device.name}: 閉じている画面（${message.screen}）への入力を受け取ったため画面終了を通知します`);
        if (Number.isInteger(message.screen) && message.screen >= 0) this.send({ type: 'screen_closed', screen: message.screen });
        return;
      }
      const bytes = Buffer.from(message.data, 'base64');
      if (bytes.length > MAX_SCREEN_INPUT) { this.close(); return; }
      this.touch(); screen.write(bytes); return;
    }
    if (type === 'screen_file') {
      // スマホのファイルを PC に保存し、そのパスを画面に打つ（ドラッグ＆ドロップと同じ形。Enter は押さない）。
      if (!ONLY(message, ['type', 'screen', 'beat', 'name', 'data']) || typeof message.name !== 'string' || typeof message.data !== 'string' ||
          message.data.length > Math.ceil(MAX_FILE_BYTES / 3) * 4 + 4) { this.close(); return; }
      if (!this.can('input')) { deny('permission denied'); return; }
      if (!Number.isInteger(message.beat) || !this.fresh(message, true)) { deny('stale beat'); return; }
      if (!screen || screen.id !== message.screen) return;
      const bytes = Buffer.from(message.data, 'base64');
      if (bytes.length > MAX_FILE_BYTES) { deny('ファイルが大きすぎます'); return; }
      let file;
      try { file = this.hub.saveFile(message.name, bytes); } catch (error) { deny(`保存できませんでした: ${error.message}`); return; }
      this.hub.log(`${this.device.name}: スマホのファイルを保存しました: ${file}`);
      // 貼り付けの形で打つ。ikesu が prefix やメニューの待ちでも、パスの文字が操作として読まれない。
      this.touch(); screen.write(Buffer.from(`\x1b[200~${shellQuote(file)} \x1b[201~`));
      this.send({ type: 'screen_file_saved', screen: screen.id, path: file });
      return;
    }
    if (type === 'screen_resize') {
      if (!ONLY(message, ['type', 'screen', 'cols', 'rows']) || !validSize(message.cols, message.rows)) { this.close(); return; }
      if (!this.can('screen')) { deny('permission denied'); return; }
      if (screen && screen.id === message.screen) { this.touch(); screen.resize(message.cols, message.rows); }
      return;
    }
    if (type === 'screen_close') {
      if (!ONLY(message, ['type', 'screen'])) { this.close(); return; }
      if (screen && screen.id === message.screen) this.closeScreen(true);
      return;
    }
    this.close();
  }
  async onApp(message) {
    const type = message?.type;
    if (type === 'operate') {
      if (!ONLY(message, ['type', 'hashes', 'sig']) || (!this.can('answer') && !this.can('screen') && !this.can('input')) ||
          !verifyOperate(this.device.operate_pub, this.noise.hash, message.hashes, message.sig)) {
        this.send({ type: 'error', message: 'operate rejected' }); this.close(); return;
      }
      // 操作中に届いた operate では期限を延ばさない（延ばすのは本当の操作だけ）。
      if (this.operating) { this.send({ type: 'operate_ok', until: this.until }); return; }
      this.startOperating(); return;
    }
    if (type === 'shown') {
      await this.hub.shown(validateShown(message).ids); return;
    }
    if (type === 'operate_end') { this.stopOperating(true); return; }
    if (type === 'media_fetch') { void this.handleMediaFetch(message); return; }
    if (type === 'media_cancel') { this.handleMediaCancel(message); return; }
    if (typeof type === 'string' && type.startsWith('screen_')) { await this.onScreen(message); return; }
    if (type !== 'answer' && type !== 'later') { this.close(); return; }
    if (!this.operating) { this.send({ type: 'error', sequence: message?.sequence, message: 'operate required' }); return; }
    if (!this.can('answer')) { this.send({ type: 'error', sequence: message?.sequence, message: 'permission denied' }); return; }
    if (!this.fresh(message, true)) { this.send({ type: 'error', sequence: message.sequence, message: 'stale beat' }); return; }
    const { beat, ...body } = message;
    this.touch();
    try {
      if (type === 'answer') {
        const response = await this.hub.answer(validateAnswer(body));
        this.send({ type: 'answer_result', sequence: body.sequence, ...response });
      } else if (ONLY(body, ['type', 'id']) && typeof body.id === 'string') await this.hub.later(body.id);
      else this.close();
    } catch (error) { this.send({ type: 'error', sequence: body?.sequence, message: error.message }); }
  }
  handleMediaCancel(message) {
    if (!ONLY(message, ['type', 'request_id']) || typeof message.request_id !== 'string' || !REQUEST_ID_RE.test(message.request_id)) {
      this.close(); return;
    }
    this.activeMediaFetches.get(message.request_id)?.abort();
  }
  async handleMediaFetch(message) {
    if (!ONLY(message, ['type', 'request_id', 'decision_id', 'key', 'path']) || typeof message.request_id !== 'string' || !REQUEST_ID_RE.test(message.request_id)) {
      this.close(); return;
    }
    const reqId = message.request_id;
    const fail = text => this.send({ type: 'media_error', request_id: reqId, message: text });
    if (!this.operating) { fail('operate required'); return; }
    if (this.activeMediaFetches.has(reqId) || this.activeMediaFetches.size >= MAX_ACTIVE_MEDIA_FETCHES) {
      fail('同時取得の上限に達しました'); return;
    }
    const byDecision = typeof message.decision_id === 'string' && typeof message.key === 'string' && message.path === undefined;
    const byPath = typeof message.path === 'string' && message.decision_id === undefined && message.key === undefined;
    if (!byDecision && !byPath) { fail('取得対象が不正です'); return; }
    if (byDecision && !this.can('answer')) { fail('permission denied'); return; }
    if (byPath && !this.can('screen') && !this.can('answer')) { fail('permission denied'); return; }

    const controller = new AbortController();
    this.activeMediaFetches.set(reqId, controller);
    let resource = null;
    try {
      this.touch();
      resource = byDecision
        ? await this.hub.fetchDecisionMedia(message.decision_id, message.key, controller.signal)
        : await this.hub.fetchLocalMedia(message.path, controller.signal);
      if (controller.signal.aborted || !this.operating || this.closed) return;
      const totalSize = resource.size ?? resource.buffer?.length ?? 0;
      if (!this.send({ type: 'media_meta', request_id: reqId, name: resource.name, mime: resource.mime, kind: resource.kind, size: totalSize })) return;

      const hash = createHash('sha256');
      const ok = resource.buffer
        ? await this.streamMediaPieces(reqId, [Buffer.isBuffer(resource.buffer) ? resource.buffer : Buffer.from(resource.buffer)], hash, controller)
        : typeof resource.stream === 'function'
          ? await this.streamMediaReadable(reqId, resource.stream(), hash, controller)
          : (() => { throw Error('メディアを読み込めませんでした'); })();
      if (ok && !controller.signal.aborted && this.operating && !this.closed) {
        this.send({ type: 'media_end', request_id: reqId, sha256: hash.digest('hex') });
      }
    } catch (error) {
      if (!controller.signal.aborted && this.operating && !this.closed) {
        fail(error?.message || '取得できませんでした');
      }
    } finally {
      this.activeMediaFetches.delete(reqId);
      if (typeof resource?.cleanup === 'function') {
        try { await resource.cleanup(); } catch { /* ignore cleanup failures */ }
      }
    }
  }
  async streamMediaReadable(reqId, readable, hash, controller) {
    const onAbort = () => readable.destroy();
    controller.signal.addEventListener('abort', onAbort, { once: true });
    try {
      return await this.streamMediaPieces(reqId, readable, hash, controller);
    } finally {
      controller.signal.removeEventListener('abort', onAbort);
    }
  }
  async streamMediaPieces(reqId, iterable, hash, controller) {
    let index = 0;
    for await (const rawChunk of iterable) {
      if (controller.signal.aborted || !this.operating || this.closed) return false;
      const buf = Buffer.isBuffer(rawChunk) ? rawChunk : Buffer.from(rawChunk);
      for (let offset = 0; offset < buf.length; offset += MEDIA_CHUNK_BYTES) {
        if (controller.signal.aborted || !this.operating || this.closed) return false;
        const slice = buf.subarray(offset, offset + MEDIA_CHUNK_BYTES);
        hash.update(slice);
        this.touch();
        if (!this.send({ type: 'media_chunk', request_id: reqId, index: index++, data: slice.toString('base64') })) return false;
        await this.hub.transport.drain?.();
      }
    }
    return true;
  }
}

export class MobileHub {
  constructor({ configDir, noiseKey, relay, transport, snapshot, answer, later, shown = async () => {}, videoPath = () => null,
    fetchDecisionMedia, fetchLocalMedia, createdOf,
    now = Date.now, log = () => {}, beatMs = 5000, idleMs = 600_000, handshakeMs = 10_000,
    ikesuBin = 'ikesu', serverAlive: alive, openScreen, saveFile, loadDevices: readDevices = loadDevices }) {
    Object.assign(this, { configDir, noiseKey, relay, room: relay.room, transport, snapshot, answer, later, shown, videoPath, createdOf, now, log, beatMs, idleMs, handshakeMs, readDevices });
    this.fetchDecisionMedia = fetchDecisionMedia ?? (async () => { throw Error('メディア取得に対応していません'); });
    this.fetchLocalMedia = fetchLocalMedia ?? ((filePath, _signal) => openLocalMedia(filePath));
    this.nextScreenId = 1;
    this.serverAlive = alive ?? (() => serverAlive(ikesuBin));
    this.openScreen = openScreen ?? (options => new Screen({ ...options, ikesuBin }));
    this.saveFile = saveFile ?? ((name, bytes) => saveIncomingFile(name, bytes));
    this.roomBytes = Buffer.from(relay.room, 'base64url');
    this.sessions = new Map(); this.devices = []; this.pairing = null; this.failures = new Map();
  }
  reloadDevices() {
    this.reloadWanted = true;
    this.reloadRun ??= (async () => {
      try {
        while (this.reloadWanted) {
          this.reloadWanted = false;
          await this.applyDevicesOnce();
        }
      } finally {
        this.reloadRun = null;
      }
    })();
    return this.reloadRun;
  }
  async applyDevicesOnce() {
    let readFailed = false;
    try {
      this.devices = await this.readDevices(this.configDir);
    } catch (error) {
      this.log(`devices.json を読めません。すべての接続を切ります: ${error.message}`);
      this.devices = [];
      readFailed = true;
    }
    this.onDevices?.(this.devices);
    if (readFailed) return this.onReset();
    for (const session of [...this.sessions.values()]) {
      if (session.role !== 'app') continue;
      const current = this.devices.find(device => device.device === session.device?.device);
      // A changed key or a changed set of permissions ends the connection: the app connects and signs again under the new
      // permissions, and a screen opened under the old ones does not stay open.
      const samePermissions = current && JSON.stringify([...current.permissions].sort()) === JSON.stringify([...session.device.permissions].sort());
      if (!current || current.noise_pub !== session.device.noise_pub || current.operate_pub !== session.device.operate_pub || !samePermissions) session.close();
      else session.device = current;
    }
  }
  // 握手の失敗は端末（またはペアリング）の ID ごとに数える。外した端末が繰り返しつないでも、ほかの端末は入れる。
  noteHandshakeFailure(id) {
    const key = b64u(id ?? Buffer.alloc(0));
    const list = this.failures.get(key) ?? [];
    list.push(this.now());
    this.failures.delete(key); this.failures.set(key, list);
    while (this.failures.size > FAILURE_IDS_KEPT) this.failures.delete(this.failures.keys().next().value);
  }
  tooManyFailures(id) {
    const key = b64u(id ?? Buffer.alloc(0));
    const limit = this.now() - HANDSHAKE_WINDOW_MS;
    const list = (this.failures.get(key) ?? []).filter(time => time > limit);
    if (list.length) this.failures.set(key, list); else this.failures.delete(key);
    return list.length > HANDSHAKE_FAILURES_PER_WINDOW;
  }
  /** One check of the ikesu server at a time for the whole bridge: connections made again and again share it, so a
   *  device cannot start a check process per connection. Each connection still looks at its own state afterwards. */
  checkServer() {
    if (!this.serverCheck) this.serverCheck = Promise.resolve().then(() => this.serverAlive()).finally(() => { this.serverCheck = null; });
    return this.serverCheck;
  }
  onOpen(key, role, id) {
    if (this.tooManyFailures(id)) { this.transport.closeConn(key); return; }
    // The same id opened again: end the old connection first, so its screen and timers do not live on unseen
    // (a revoke or a reset only reaches the sessions in this map).
    this.sessions.get(key)?.close(false, false);
    // The relay allows 4 connections; a relay that sends more is not honoured past this many at once.
    if (this.sessions.size >= MAX_SESSIONS) { this.log('同時の接続が多すぎるため断りました'); this.transport.closeConn(key); return; }
    this.sessions.set(key, new Session(this, key, role, id));
  }
  onData(key, buffer) { void this.sessions.get(key)?.onData(buffer); }
  onClose(key) { this.sessions.get(key)?.close(false, false); }
  onReset() { for (const session of [...this.sessions.values()]) session.close(); }
  publish() { for (const session of this.sessions.values()) if (session.role === 'app' && session.ready) { void session.sendNotice(); if (session.operating) void session.sendSnapshot().catch(() => session.close()); } }
  clientCount() { let count = 0; for (const session of this.sessions.values()) if (session.role === 'app' && session.ready) count++; return count; }
  startPairing({ name, permissions, ttl }) {
    this.pairing?.close();
    this.pairing = new Pairing({ relay: this.relay, bridgePublic: this.noiseKey.publicKey, name, permissions, now: this.now, ...(ttl === undefined ? {} : { ttl }) });
    clearTimeout(this.pairingTimer);
    const pairing = this.pairing;
    // At expiry, stop taking new candidates but keep the one whose code was
    // already accepted: confirmPairing owns that connection until it has sent
    // paired or rolled the device back.
    this.pairingTimer = setTimeout(() => { if (this.pairing === pairing) this.closePairing(this.confirmingSession ?? undefined); }, Math.max(0, pairing.exp * 1000 - this.now()) + 50);
    this.pairingTimer.unref?.();
    return pairing;
  }
  appTag(device16) { return appTag(this.relay, device16); }
  // PC の端末で打たれた6桁を確かめ、合えば許可リストに入れる。
  async confirmPairing(code) {
    const pairing = this.pairing;
    const candidate = pairing?.confirm(code);
    if (!candidate) { if (pairing && !pairing.active) { this.closePairing(); } return null; }
    const session = candidate.session;
    this.confirmingSession = session;
    try {
      const device = { device: b64u(randomBytes(16)), noise_pub: b64u(candidate.noisePublic), operate_pub: candidate.operate, name: candidate.name,
        permissions: pairing.permissions, created: new Date(this.now()).toISOString() };
      await addDevice(this.configDir, device);
      await this.reloadDevices();
      if (session.closed || !this.devices.some(current => current.device === device.device)) {
        session.close();
        return this.rollback(device, '登録を反映できませんでした');
      }
      const sent = session.send({ type: 'paired', device: device.device, tag: this.appTag(Buffer.from(device.device, 'base64url')), name: pairing.name, permissions: pairing.permissions });
      if (sent === false) {
        session.close();
        return this.rollback(device, '登録の知らせをスマホへ送れませんでした');
      }
      session.paired = true;
      if (this.pairing === pairing) this.closePairing(session);
      const linger = setTimeout(() => session.close(), 10_000); linger.unref?.();
      return device;
    } finally {
      if (this.confirmingSession === session) this.confirmingSession = null;
      // Expiry leaves this connection to us; close it on every path that did
      // not send paired, including a save that threw.
      if (!session.paired) session.close();
    }
  }
  async rollback(device, reason) {
    const id = device.device;
    try {
      await revokeDevice(this.configDir, id);
      await this.reloadDevices();
    } catch (error) {
      const message = `${reason}。取り消しにも失敗したため、端末 ID ${id} が devices.json に残っているかもしれません。devices.json を読めるように直してから「main.mjs revoke ${id}」で外してください（${error.message}）`;
      this.log(message);
      throw Error(message);
    }
    throw Error(reason);
  }
  closePairing(except) {
    const pairing = this.pairing; this.pairing = null; clearTimeout(this.pairingTimer);
    if (!pairing) return;
    for (const session of [...this.sessions.values()]) if (session.role === 'pair' && session !== except) session.close();
    pairing.close();
  }
  stop() { for (const session of [...this.sessions.values()]) session.close(); }
}
