import { randomUUID, createHash } from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { MacDialogDecisionsDaemon } from '../../mac-dialog-decisions/daemon.mjs';
import { buildDialogSpec } from '../../mac-dialog-decisions/spec.mjs';
import { displayedByFocusedClient } from '../../mac-dialog-decisions/client-views.mjs';
import { RICH_LIMITS, discoverRichContent, fetchPublic } from '../../mac-dialog-decisions/rich.mjs';
import { MEDIA_LIMITS, mediaKindAndMime, openLocalMedia, sanitizeMediaName } from './media-fetch.mjs';

/** Reuse the Mac daemon's watch and machine reconciliation, without opening windows. */
export class DecisionRegistry extends MacDialogDecisionsDaemon {
  constructor(options) {
    super(options);
    this.publicIds = new Map();
    this.submissions = new Map();
    this.onSnapshot = () => {};
    // 認証済みのスマホの接続があるか。main.mjs が socket につなぐ。
    this.hasClients = () => true;
    this.snapshotRevision = 0;
    this.onStateChange = () => {
      const revision = ++this.snapshotRevision;
      void this.snapshot().then(value => { if (revision === this.snapshotRevision) this.onSnapshot(value); }).catch(error => this.log(error.message));
    };
  }
  schedulePump() {
    for (const key of this.queue.splice(0)) {
      const entry = this.entries.get(key);
      if (entry) entry.queued = false;
    }
  }
  refreshBackgroundWindows() { this.notify(); }
  onCreated(machineId, machine, decision) {
    super.onCreated(machineId, machine, decision);
    const entry = [...this.entries.values()].find(item => item.machineId === machineId && item.decision.decision_id === decision.decision_id);
    if (entry && !this.publicIds.has(entry.key)) {
      this.publicIds.set(entry.key, createHash('sha256').update(entry.key).digest('base64url'));
      entry.media = { images: [], cards: [], videos: [], errors: [] };
      entry.mediaAbort = new AbortController();
      const spec = buildDialogSpec(decision, machine);
      entry.mediaCatalog = this.buildMediaCatalog(spec);
      void this.populateLocalMediaSizes(entry);
    }
    this.notify();
    if (entry && !this.hasClients()) void this.reach(entry, 'no_client');
  }
  buildMediaCatalog(spec) {
    const found = discoverRichContent(spec);
    const entries = [];
    const append = (sources, fallbackKind) => {
      for (const source of sources || []) {
        const key = `m${entries.length}`;
        const detected = mediaKindAndMime(source.startsWith('/') ? source : (() => { try { return new URL(source).pathname; } catch { return source; } })());
        const kind = detected?.kind || fallbackKind;
        const mime = detected?.mime || (kind === 'html' ? 'text/html' : kind === 'video' ? 'video/mp4' : 'image/png');
        const name = sanitizeMediaName(detected?.name || source, `${key}.${kind === 'html' ? 'html' : kind === 'video' ? 'mp4' : 'png'}`);
        entries.push({ key, kind, mime, name, source, size: null });
      }
    };
    append(found.images, 'image');
    append(found.videos, 'video');
    append(found.pages, 'html');
    return entries;
  }
  async populateLocalMediaSizes(entry) {
    if (entry.machineId !== 'local' || !entry.mediaCatalog?.length) return;
    let updated = false;
    await Promise.all(entry.mediaCatalog.map(async item => {
      if (!item.source.startsWith('/')) return;
      try {
        const stat = await fs.stat(item.source);
        if (stat.isFile()) { item.size = stat.size; updated = true; }
      } catch { /* 取得時に改めて検証・エラー通知する */ }
    }));
    if (updated && !entry.mediaAbort?.signal.aborted) this.notify();
  }
  /** 「届いた」をその判断待ちのあるマシンのサーバーに記録する（回答と同じ ikesu decision の経路）。 */
  async reach(entry, state) {
    if (entry.reached === 'shown' || entry.reached === state || entry.reaching === state) return;
    entry.reaching = state;
    try {
      const result = await this.runAnswer(['decision', 'reach', entry.decision.decision_id, '--channel', 'android', '--state', state, '--machine', entry.machineId]);
      if (result.code === 0) { if (state === 'shown' || !entry.reached) entry.reached = state; }
      else this.log(`届いた記録(${state})に失敗: ${String(result.stderr || result.stdout || '').trim().slice(0, 200)}`);
    } catch (error) { this.log(`届いた記録(${state})に失敗: ${error.message}`); }
    finally { entry.reaching = null; }
  }
  /** アプリが通知を出した判断待ち（アプリ用の id）を受け取る。 */
  async shown(ids) {
    await Promise.all([...new Set(ids)].map(id => { const entry = this.find(id); return entry && this.reach(entry, 'shown'); }));
  }
  async recordMedia(entry, event) {
    if (entry.mediaAbort.signal.aborted) return;
    if (event.status === 'rich_image') entry.media.images[event.index] = (await fs.readFile(event.path)).toString('base64');
    if (event.status === 'rich_card') entry.media.cards[event.index] = { title: event.title, url: event.url, site: event.site,
      image: event.path ? (await fs.readFile(event.path)).toString('base64') : '' };
    if (event.status === 'rich_video') entry.media.videos[event.index] = { key: randomUUID(), path: event.path };
    // The Mac panel shows why a picture or video is missing; the phone shows the same text.
    // At most four distinct reasons, so a repeating failure does not grow every snapshot.
    if (event.status === 'rich_error' && event.message && entry.media.errors.length < 4 && !entry.media.errors.includes(String(event.message)))
      entry.media.errors.push(String(event.message));
    if (!entry.mediaAbort.signal.aborted) this.notify();
  }
  onResolved(machineId, decision) {
    const entry = [...this.entries.values()].find(item => item.machineId === machineId && item.decision.decision_id === decision.decision_id);
    entry?.mediaAbort?.abort();
    super.onResolved(machineId, decision);
    for (const [key] of this.publicIds) if (!this.entries.has(key)) this.publicIds.delete(key);
    this.notify();
  }
  async snapshot() {
    let views = [];
    try { if (this.clientViews) views = await this.clientViews.list(); } catch { /* Notify if lookup fails. */ }
    const entries = [...this.entries.values()];
    return entries.map(entry => ({
      ...buildDialogSpec(entry.decision, entry.machine, entries.length - 1, { laterMs: this.config.laterMs }),
      raw_title: String(entry.decision.title || ''),
      raw_body: String(entry.decision.body || ''),
      question_label: String(entry.decision.question_label || ''),
      id: this.publicIds.get(entry.key),
      machine_down: entry.machineDown,
      reauth_url: entry.retry?.url || '',
      retry_error: entry.retryError || '',
      notify: !entry.dismissed && !displayedByFocusedClient(entry, this.clientViews, views),
      images: [],
      cards: entry.media?.cards || [],
      videos: [],
      media_items: (entry.mediaCatalog || []).map(({ key, kind, name, size }) => ({ key, kind, name, ...(size != null ? { size } : {}) })),
      media_errors: entry.media?.errors || [],
    })).filter(entry => entry.id);
  }
  async resolveMedia(id, key, signal) {
    const entry = this.find(id);
    if (!entry) throw Error('判断待ちが見つかりません');
    const item = entry.mediaCatalog?.find(candidate => candidate.key === key);
    if (!item) throw Error('指定されたメディアが見つかりません');
    const maxBytes = MEDIA_LIMITS[item.kind] ?? MEDIA_LIMITS.image;
    if (/^https?:\/\//i.test(item.source)) {
      const response = await fetchPublic(item.source, { ...(this.rich?.network || {}), signal, maxBytes });
      const contentType = String(response.type || '').split(';')[0].trim().toLowerCase();
      if (/html/i.test(contentType)) {
        return { name: item.name.replace(/\.[^.]+$/, '') + '.html', kind: 'html', mime: 'text/html', size: response.data.length, buffer: response.data };
      }
      return { name: item.name, kind: item.kind, mime: contentType || item.mime, size: response.data.length, buffer: response.data };
    }
    if (entry.machineId === 'local') {
      return await openLocalMedia(item.source);
    }
    if (!this.rich) throw Error('リモートメディアを取得できません');
    if (item.kind === 'video') {
      const cachedFile = await this.rich.cacheVideo(entry.machineId, item.source, signal);
      const stat = await fs.stat(cachedFile);
      if (stat.size > maxBytes) {
        await fs.rm(cachedFile, { force: true });
        throw Error('動画サイズが上限を超えています');
      }
      const opened = await openLocalMedia(cachedFile);
      return { ...opened, name: item.name, mime: item.mime, cleanup: () => fs.rm(cachedFile, { force: true }) };
    }
    const data = await this.rich.readImage(entry.machineId, item.source, signal, maxBytes);
    return { name: item.name, kind: item.kind, mime: item.mime, size: data.length, buffer: data };
  }
  videoPath(id, key) { return this.find(id)?.media?.videos.find(video => video?.key === key)?.path; }
  find(id) {
    const found = [...this.publicIds].find(([, publicId]) => publicId === id);
    return found && this.entries.get(found[0]);
  }
  async later(id) {
    const entry = this.find(id);
    if (!entry) throw Error('判断待ちが見つかりません');
    this.snooze(entry);
  }
  async answer(message) {
    const fingerprint = createHash('sha256').update(JSON.stringify(message)).digest('hex');
    const previous = this.submissions.get(message.sequence);
    if (previous) {
      if (previous.fingerprint !== fingerprint) throw Error('送信番号が別の回答に使われています');
      const prior = await previous.result;
      if (prior.status === 'unknown' && previous.output) {
        previous.result = this.checkSubmission(previous);
      }
      return previous.result;
    }
    const entry = this.find(message.id);
    if (!entry) throw Error('判断待ちが見つかりません');
    if (entry.machineDown) throw Error('出どころのマシンに接続できません');
    if (entry.retry) throw Error('SSH の再承認待ちです');
    entry.retryError = '';
    if (entry.answerPending) throw Error('回答を送信中です');
    const allowed = new Set((entry.decision.options || []).map(option => String(option.id)));
    if (new Set(message.options).size !== message.options.length || message.options.some(option => !allowed.has(option))) throw Error('選択肢が不正です');
    if (!entry.decision.multi_select && message.options.length > 1) throw Error('複数選択できません');
    if (!entry.decision.allow_text && (message.text || message.images.length)) throw Error('文と画像を添付できません');
    if (!message.options.length && !message.text && !message.images.length) throw Error('回答が空です');
    entry.answerPending = true;
    const submission = { fingerprint, machineId: entry.machineId, decisionId: entry.decision.decision_id, output: null };
    const work = { message, hasImages: message.images.length > 0, savedText: null };
    submission.result = this.submit(entry, work, submission).finally(() => { entry.answerPending = false; this.notify(); });
    this.submissions.set(message.sequence, submission);
    return submission.result;
  }
  async submit(entry, work, submission) {
    try { return await this.submitSteps(entry, work, submission); }
    catch (error) {
      const authorization = String(error.message).match(/https:\/\/login\.tailscale\.com\/[^\s]+/);
      if (!authorization) throw error;
      const firstRetry = !entry.retry;
      entry.retry ??= { submission, work, url: authorization[0], attempts: 0, deadline: Date.now() + 15_000 * 120 };
      entry.retry.url = authorization[0];
      if (firstRetry) this.scheduleSSHRetry(entry);
      this.notify();
      return { status: 'reauth', message: 'SSH の再承認が必要です', url: authorization[0] };
    }
  }
  async submitSteps(entry, work, submission) {
    const message = work.message;
    const id = entry.decision.decision_id;
    const args = ['decision', 'answer', id, ...message.options, '--machine', entry.machineId, '--responder', 'android'];
    let text = work.savedText ?? message.text;
    if (work.hasImages && work.savedText === null) {
      if (!this.rich) throw Error('画像の保存先を利用できません');
      const draft = await this.rich.store.draftDirectory(entry.machineId, id);
      const files = [];
      try {
        for (const encoded of message.images) {
          const bytes = Buffer.from(encoded, 'base64');
          if (bytes.length > RICH_LIMITS.attachmentBytes) throw Error('添付は1枚20MBまでです');
          const extension = bytes.subarray(0, 8).equals(Buffer.from('89504e470d0a1a0a', 'hex')) ? '.png' :
            bytes.subarray(0, 3).equals(Buffer.from('ffd8ff', 'hex')) ? '.jpg' :
            ['GIF87a', 'GIF89a'].includes(bytes.subarray(0, 6).toString('ascii')) ? '.gif' :
            bytes.subarray(0, 4).toString('ascii') === 'RIFF' && bytes.subarray(8, 12).toString('ascii') === 'WEBP' ? '.webp' : null;
          if (!extension) throw Error('画像形式を確認できません');
          const file = path.join(draft, randomUUID() + extension);
          await fs.writeFile(file, bytes, { flag: 'wx', mode: 0o600 });
          files.push({ path: file });
        }
        const saved = await this.rich.save(entry.machineId, id, files, new AbortController().signal);
        text = [text, ...saved.map(file => `添付画像: ${file}`)].filter(Boolean).join('\n');
        work.savedText = text;
        work.message = { ...message, images: [] };
      } finally { await Promise.allSettled(files.map(file => fs.rm(file.path, { force: true }))); }
    }
    if (text) args.push('--text', text);
    const before = await this.getDecision(entry.machineId, id);
    if (before.status !== 'pending') {
      if (work.hasImages && ['answered', 'cancelled', 'expired'].includes(before.status))
        await this.rich.resolve(entry.machineId, id, before.status);
      if (before.status === 'answered') return { status: 'answered_elsewhere' };
      return { status: before.status, message: '判断待ちは既に終了しています' };
    }
    let output;
    try { output = await this.runAnswer(args); } catch (error) { output = { code: 1, stderr: error.message }; }
    const authorization = `${output.stderr || ''}\n${output.stdout || ''}`.match(/https:\/\/login\.tailscale\.com\/[^\s]+/);
    if (output.code !== 0 && authorization) {
      throw Error(authorization[0]);
    }
    const detail = `${output.stderr || ''}\n${output.stdout || ''}`;
    submission.output = { code: output.code, alreadyResolved: /decision_already_resolved/.test(detail),
      failure: output.code === 0 ? '' : String(output.stderr || output.stdout || '回答を保存できませんでした') };
    return this.checkSubmission(submission);
  }
  async checkSubmission(submission) {
    const result = await this.checkOutcome(submission.machineId, submission.decisionId, submission.output);
    if (result.status !== 'unknown') delete submission.output;
    return result;
  }
  async checkOutcome(machineId, decisionId, output) {
    let saved;
    try { saved = await this.getDecision(machineId, decisionId); }
    catch (error) { return { status: 'unknown', message: `保存結果を確認できません: ${error.message}` }; }
    if (saved.status === 'answered') {
      if (output.code === 0) return { status: 'answered' };
      if (saved.answer?.responder !== 'android' || output.alreadyResolved) return { status: 'answered_elsewhere' };
      return { status: 'unknown', message: '保存済みの回答は確認できましたが、今回の送信かを特定できません' };
    }
    if (saved.status === 'cancelled' || saved.status === 'expired') return { status: saved.status };
    return { status: 'failed', message: output.failure || '回答を保存できませんでした' };
  }
  scheduleSSHRetry(entry) {
    const retry = entry.retry;
    if (!retry || this.stopped || entry.resolved) return;
    if (retry.attempts >= 120 || Date.now() >= retry.deadline) {
      entry.retry = null;
      entry.retryError = 'SSH の再承認が時間内に完了しませんでした。もう一度回答できます。';
      this.notify();
      return;
    }
    entry.answerRetryTimer = setTimeout(async () => {
      entry.answerRetryTimer = null;
      if (this.stopped || entry.resolved || this.entries.get(entry.key) !== entry) return;
      retry.attempts++;
      if (!entry.machineDown) {
        try {
          const submission = retry.submission;
          const result = await (submission.result = this.submit(entry, retry.work, submission));
          if (result.status !== 'reauth') {
            entry.retry = null;
            if (result.status === 'failed' || result.status === 'unknown') entry.retryError = result.message;
            this.notify();
            return;
          }
        } catch (error) {
          entry.retry = null;
          entry.retryError = `回答を送信できませんでした: ${error.message}`;
          this.notify();
          return;
        }
      }
      this.scheduleSSHRetry(entry);
    }, 15_000);
    entry.answerRetryTimer.unref?.();
  }
}
