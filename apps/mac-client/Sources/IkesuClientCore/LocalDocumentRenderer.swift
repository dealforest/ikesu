import Foundation

/// Renders local Markdown and plain-text files as explicit UTF-8 HTML so
/// WKWebView never falls back to Latin-1 / MacRoman mojibake on `file://` URLs.
public enum LocalDocumentRenderer {
    public static let maxReadableBytes = 10 * 1024 * 1024 // 10 MB

    private static let markdownExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "mkdn"
    ]

    private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "ogv", "ogg"
    ]

    private static let plainTextExtensions: Set<String> = [
        "txt", "text", "log", "json", "jsonl", "ndjson", "yaml", "yml",
        "toml", "csv", "tsv", "xml", "ini", "cfg", "conf", "env",
        "sh", "zsh", "bash", "fish", "py", "go", "rs", "ts", "tsx",
        "js", "jsx", "mjs", "cjs", "swift", "c", "cc", "cpp", "h", "hpp",
        "java", "kt", "kts", "rb", "sql", "css", "scss", "less",
        "diff", "patch", "dockerfile", "gitignore", "editorconfig",
        "graphql", "gql", "proto", "tf", "hcl", "nix", "lua", "r"
    ]

    private static let plainTextFilenames: Set<String> = [
        "makefile", "dockerfile", "readme", "license", "changelog",
        "agents", "claude", "gemfile", "procfile", "justfile"
    ]

    public static func isMarkdownFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return markdownExtensions.contains(url.pathExtension.lowercased())
    }

    public static func isVideoFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return videoExtensions.contains(url.pathExtension.lowercased())
    }

    public static func isPlainTextFile(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty {
            return plainTextExtensions.contains(ext)
        }
        return plainTextFilenames.contains(url.lastPathComponent.lowercased())
    }

    public static func shouldRender(_ url: URL) -> Bool {
        isMarkdownFile(url) || isPlainTextFile(url)
    }

    /// Decodes raw bytes preferring UTF-8 (with optional BOM), then UTF-16 and
    /// common Japanese encodings before falling back to lossy UTF-8.
    public static func decodeText(_ data: Data) -> String {
        if data.isEmpty { return "" }
        // Strip UTF-8 BOM if present.
        let payload: Data
        if data.count >= 3, data[0] == 0xEF, data[1] == 0xBB, data[2] == 0xBF {
            payload = data.dropFirst(3)
        } else {
            payload = data
        }
        if let utf8 = String(data: payload, encoding: .utf8) {
            return utf8
        }
        for enc: String.Encoding in [.utf16, .shiftJIS, .japaneseEUC, .iso2022JP, .isoLatin1] {
            if let decoded = String(data: payload, encoding: enc) {
                return decoded
            }
        }
        return String(decoding: payload, as: UTF8.self)
    }

    /// Reads and renders a local Markdown or plain-text file as UTF-8 HTML.
    /// Returns nil if the URL is not a supported local document or cannot be read.
    public static func renderFile(at url: URL) -> String? {
        guard shouldRender(url) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              size.intValue <= maxReadableBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text = decodeText(data)
        let title = url.lastPathComponent
        if isMarkdownFile(url) {
            return renderMarkdownHTML(text, title: title, baseURL: url.deletingLastPathComponent())
        }
        return renderPlainTextHTML(text, title: title)
    }

    public static func renderVideoViewerHTML(videoURL: URL, title: String) -> String {
        let escapedTitle = escapeHTML(title)
        let escapedSrc = escapeHTML(videoURL.absoluteString)
        return """
        <!doctype html>
        <html lang="ja">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escapedTitle)</title>
        <style>
        :root { color-scheme: light dark; }
        body {
          margin: 0;
          padding: 18px 20px 28px;
          font-family: -apple-system, BlinkMacSystemFont, "Hiragino Sans", sans-serif;
          background: #161821;
          color: #e6edf3;
        }
        @media (prefers-color-scheme: light) {
          body { background: #f8fafc; color: #1f2328; }
          .timeline-box { background: #ffffff; border-color: #d0d7de; }
          .thumb-time { color: #57606a; }
          .speed-group, .fs-btn { background: #ffffff; border-color: #d0d7de; color: #1f2328; }
          .speed-btn { color: #1f2328; }
          .speed-btn:hover, .fs-btn:hover { background: #eef2f7; }
          .viewer.is-full .speed-group, .viewer.is-full .fs-btn { background: #1e2230; border-color: #2e3440; color: #e6edf3; }
          .viewer.is-full .speed-btn { color: #e6edf3; }
        }
        .header {
          display: flex;
          align-items: center;
          justify-content: space-between;
          gap: 10px;
          margin-bottom: 10px;
          font-size: 13px;
          font-weight: 600;
        }
        .video-wrap {
          width: 100%;
          background: #000;
          border-radius: 10px;
          overflow: hidden;
          box-shadow: 0 6px 24px rgba(0,0,0,0.35);
        }
        video {
          display: block;
          width: 100%;
          max-height: 62vh;
          background: #000;
        }
        .header .title {
          min-width: 0;
          overflow: hidden;
          text-overflow: ellipsis;
          white-space: nowrap;
        }
        .video-tools {
          flex: 0 0 auto;
          display: flex;
          align-items: center;
          gap: 8px;
        }
        .speed-group {
          display: flex;
          align-items: center;
          gap: 2px;
          padding: 2px;
          border: 1px solid #2e3440;
          border-radius: 8px;
          background: #1e2230;
        }
        .speed-btn {
          min-width: 38px;
          height: 28px;
          padding: 0 6px;
          border: 0;
          border-radius: 6px;
          background: transparent;
          color: #e6edf3;
          font: 600 12px -apple-system, BlinkMacSystemFont, sans-serif;
          font-variant-numeric: tabular-nums;
          cursor: pointer;
        }
        .speed-btn:hover { background: rgba(255, 255, 255, 0.1); }
        .speed-btn.active { background: #3b82f6; color: #ffffff; }
        .fs-btn {
          width: 34px;
          height: 34px;
          display: flex;
          align-items: center;
          justify-content: center;
          padding: 0;
          border: 1px solid #2e3440;
          border-radius: 8px;
          background: #1e2230;
          color: #e6edf3;
          cursor: pointer;
        }
        .fs-btn:hover, .fs-btn:focus-visible { background: #2b3245; }
        .fs-btn svg { width: 18px; height: 18px; }
        .fs-btn .fs-exit { display: none; }
        .viewer.is-full .fs-btn .fs-enter { display: none; }
        .viewer.is-full .fs-btn .fs-exit { display: block; }
        /* Full screen keeps the scene strip under the video. */
        .viewer.is-full {
          position: fixed;
          inset: 0;
          z-index: 1000;
          display: flex;
          flex-direction: column;
          gap: 10px;
          box-sizing: border-box;
          padding: 12px 14px;
          background: #000;
        }
        .viewer.is-full .header { flex: 0 0 auto; margin-bottom: 0; color: #e6edf3; }
        .viewer.is-full .video-wrap {
          flex: 1 1 auto;
          min-height: 0;
          border-radius: 0;
          box-shadow: none;
        }
        .viewer.is-full video {
          width: 100%;
          height: 100%;
          max-height: none;
          object-fit: contain;
        }
        .viewer.is-full .timeline-box {
          flex: 0 0 auto;
          margin-top: 0;
          background: rgba(30, 34, 48, 0.92);
          border-color: #2e3440;
        }
        .viewer.is-full .thumb-time { color: #9aa5ce; }
        .timeline-box {
          margin-top: 12px;
          padding: 10px 12px;
          border-radius: 10px;
          background: #1e2230;
          border: 1px solid #2e3440;
        }
        .timeline-status {
          display: flex;
          align-items: center;
          gap: 8px;
          font-size: 12px;
          color: #9aa5ce;
          margin-bottom: 8px;
        }
        .spinner {
          width: 13px;
          height: 13px;
          border: 2px solid rgba(122, 162, 247, 0.25);
          border-top-color: #7aa2f7;
          border-radius: 50%;
          animation: spin 0.75s linear infinite;
          flex-shrink: 0;
        }
        @keyframes spin { to { transform: rotate(360deg); } }
        .strip {
          display: flex;
          gap: 8px;
          overflow-x: auto;
          padding: 2px 2px 6px;
        }
        .scene-comment-btn {
          flex-shrink: 0;
          margin-left: auto;
          padding: 3px 9px;
          border: 1px solid #3b4261;
          border-radius: 6px;
          background: transparent;
          color: #c0caf5;
          font: inherit;
          white-space: nowrap;
          cursor: pointer;
        }
        .scene-comment-btn:hover { border-color: #3b82f6; }
        .scene-comment-btn.has-comment { background: #3b82f6; border-color: #3b82f6; color: #ffffff; }
        .scene-comment-btn[hidden] { display: none; }
        .thumb-badge {
          position: absolute;
          top: 5px;
          right: 5px;
          min-width: 20px;
          height: 18px;
          border-radius: 9px;
          background: #3b82f6;
          color: #ffffff;
          font-size: 11px;
          line-height: 18px;
          text-align: center;
        }
        .thumb-badge.sent { background: #10b981; }
        .thumb-btn {
          position: relative;
          flex: 0 0 auto;
          background: transparent;
          border: 0;
          padding: 0;
          cursor: pointer;
          text-align: center;
        }
        .thumb-img {
          display: block;
          width: 120px;
          height: 68px;
          object-fit: cover;
          border-radius: 6px;
          border: 2px solid transparent;
          background: #0b0d13;
        }
        /* A portrait video gets portrait thumbnails instead of a crop. */
        .thumb-btn.tall .thumb-img {
          width: 68px;
          height: 120px;
        }
        .thumb-btn.active .thumb-img {
          border-color: #3b82f6;
          box-shadow: 0 0 0 2px rgba(59, 130, 246, 0.35);
        }
        .thumb-btn:hover .thumb-img {
          border-color: rgba(59, 130, 246, 0.65);
        }
        .thumb-time {
          margin-top: 4px;
          font-size: 11px;
          font-variant-numeric: tabular-nums;
          color: #9aa5ce;
        }
        .thumb-btn.active .thumb-time {
          color: #60a5fa;
          font-weight: 600;
        }
        </style>
        </head>
        <body>
          <div class="viewer" id="ikesu-viewer">
            <div class="header">
              <span class="title">\(escapedTitle)</span>
              <div class="video-tools">
                <div class="speed-group" id="ikesu-speed" role="group" aria-label="再生速度（&lt; / &gt;）"></div>
                <button type="button" class="fs-btn" id="ikesu-fullscreen" title="全画面（F）" aria-label="全画面">
                  <svg class="fs-enter" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5"/></svg>
                  <svg class="fs-exit" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9 4v5H4M15 4v5h5M9 20v-5H4M15 20v-5h5"/></svg>
                </button>
              </div>
            </div>
            <div class="video-wrap">
              <video id="ikesu-video" controls playsinline preload="metadata" src="\(escapedSrc)"></video>
            </div>
            <div class="timeline-box">
              <div class="timeline-status" id="timeline-status">
                <span class="spinner" id="timeline-spinner"></span>
                <span id="timeline-text">シーン変化を抽出中…</span>
                <button type="button" class="scene-comment-btn" id="ikesu-scene-comment" hidden></button>
              </div>
              <div class="strip" id="timeline-strip"></div>
            </div>
          </div>
          <script>
          (function() {
            var video = document.getElementById('ikesu-video');
            var strip = document.getElementById('timeline-strip');
            var statusText = document.getElementById('timeline-text');
            var spinner = document.getElementById('timeline-spinner');
            var commentButton = document.getElementById('ikesu-scene-comment');
            var items = [];
            var selected = -1;
            // The comments on this video, kept by the app: {id, time, comment, isSent}.
            var sceneComments = [];
            var pressed = -1;
            var moves = 0;

            var viewer = document.getElementById('ikesu-viewer');
            var fsButton = document.getElementById('ikesu-fullscreen');

            // Scroll only the strip, never the page or the full screen box.
            function revealThumb(btn, now) {
              var left = btn.offsetLeft - strip.offsetLeft;
              var target = left - (strip.clientWidth - btn.offsetWidth) / 2;
              var max = strip.scrollWidth - strip.clientWidth;
              strip.scrollTo({ left: Math.max(0, Math.min(max, target)), behavior: now ? 'instant' : 'smooth' });
            }

            function selectIndex(idx, seek) {
              if (idx < 0 || idx >= items.length) return;
              var changed = idx !== selected;
              selected = idx;
              var btns = strip.querySelectorAll('.thumb-btn');
              btns.forEach(function(b, i) {
                if (i === idx) {
                  b.classList.add('active');
                  if (changed || seek) revealThumb(b);
                } else {
                  b.classList.remove('active');
                }
              });
              if (seek) moves++;
              if (seek && video) {
                video.currentTime = items[idx].time;
              }
              refreshCommentButton();
            }

            function commentsAt(idx) {
              return sceneComments.filter(function(c) { return Math.abs(c.time - items[idx].time) < 0.001; });
            }
            function refreshCommentButton() {
              commentButton.hidden = !items[selected];
              if (commentButton.hidden) return;
              var editing = commentsAt(selected).some(function(c) { return !c.isSent; });
              commentButton.textContent = '💬 ' + items[selected].label + (editing ? ' を編集' : ' にコメント');
              commentButton.classList.toggle('has-comment', editing);
            }
            function postToApp(body) {
              var handlers = window.webkit && window.webkit.messageHandlers;
              if (handlers && handlers.ikesuSelection) handlers.ikesuSelection.postMessage(body);
            }
            // The app shows its comment box at the thumbnail. The video stops
            // on the scene first, so the picture sent along shows it.
            function openComment(idx) {
              var item = items[idx];
              if (!item) return;
              if (video) video.pause();
              selectIndex(idx, true);
              var done = false, move = moves;
              function post() {
                var btn = strip.querySelectorAll('.thumb-btn')[idx];
                // Another scene was chosen while this one was on its way.
                if (done || move !== moves || items[idx] !== item || !btn) return;
                done = true;
                btn.scrollIntoView({ block: 'nearest', behavior: 'instant' });
                revealThumb(btn, true);
                var r = btn.querySelector('.thumb-img').getBoundingClientRect();
                var rect = { x: r.left, y: r.top, width: r.width, height: r.height };
                postToApp({
                  type: 'scene_comment', sceneTime: item.time, heading: 'シーン ' + item.label, quote: '',
                  pageURL: window.location.href, pageTitle: document.title, rect: rect, elementRect: rect,
                  viewportPoint: { x: r.left + r.width / 2, y: r.top + r.height / 2 },
                  viewportSize: { width: window.innerWidth, height: window.innerHeight }
                });
              }
              if (!video || !video.seeking) { post(); return; }
              video.addEventListener('seeked', post, { once: true });
              setTimeout(post, 700);
            }
            commentButton.addEventListener('click', function() { openComment(selected); });
            // The first click may scroll the strip under the pointer, so the
            // second one counts for the thumbnail that took the first.
            strip.addEventListener('click', function(ev) { if (ev.detail === 2) openComment(pressed); });

            function refreshSceneComments() {
              if (!items.length) return;
              var count = sceneComments.length ? ' · コメント ' + sceneComments.length + ' 件' : '';
              statusText.textContent = 'シーン変化 ' + items.length + ' 件' + count + '（クリックまたは ←/→ で移動・ダブルクリックでコメント・Space で再生・< > で速度・F で全画面・⌥クリックで動画にコメント）';
              strip.querySelectorAll('.thumb-btn').forEach(function(btn, idx) {
                var old = btn.querySelector('.thumb-badge');
                if (old) old.remove();
                var here = commentsAt(idx);
                btn.title = items[idx].label + ' へ移動（ダブルクリックでコメント）';
                if (!here.length) return;
                var sent = here.every(function(c) { return c.isSent; });
                var text = here.map(function(c) { return c.comment; }).join('\\n');
                var badge = document.createElement('span');
                badge.className = 'thumb-badge' + (sent ? ' sent' : '');
                badge.textContent = sent ? '✔' : '💬';
                badge.title = text + (sent ? '\\n（送信済み・クリックで完了にする）' : '\\n（クリックで編集）');
                badge.setAttribute('role', 'button');
                badge.setAttribute('aria-label', badge.title);
                badge.addEventListener('click', function(ev) {
                  ev.stopPropagation();
                  if (ev.detail > 1) return;
                  if (!sent) { openComment(idx); return; }
                  here.forEach(function(c) { postToApp({ type: 'delete_pin', commentId: c.id }); });
                });
                btn.title = items[idx].label + ' — ' + text;
                btn.appendChild(badge);
              });
              refreshCommentButton();
            }
            window.__ikesuSetSceneComments = function(list) {
              sceneComments = Array.isArray(list) ? list : [];
              refreshSceneComments();
            };
            window.__ikesuShowScene = function(time) {
              for (var i = 0; i < items.length; i++) {
                if (Math.abs(items[i].time - time) < 0.001) { selectIndex(i, true); return true; }
              }
              return false;
            };

            // The scene playing now: the last one that starts at or before
            // the playback position.
            function sceneAt(time) {
              var idx = -1;
              for (var i = 0; i < items.length; i++) {
                if (items[i].time <= time + 0.05) idx = i; else break;
              }
              return idx < 0 ? 0 : idx;
            }
            window.__ikesuSceneAt = sceneAt;

            function followPlayback() {
              if (!items.length || !video) return;
              var idx = sceneAt(video.currentTime);
              if (idx !== selected) selectIndex(idx, false);
            }
            if (video) {
              video.addEventListener('timeupdate', followPlayback);
              video.addEventListener('seeked', followPlayback);
            }

            // Playback speed buttons; < and > step through the same list.
            var speeds = [0.5, 1, 1.25, 1.5, 2, 3];
            var speedGroup = document.getElementById('ikesu-speed');
            speeds.forEach(function(rate) {
              var b = document.createElement('button');
              b.type = 'button';
              b.className = 'speed-btn';
              b.dataset.rate = String(rate);
              b.textContent = rate + '×';
              b.title = rate + ' 倍速';
              b.addEventListener('click', function() { setRate(rate); });
              speedGroup.appendChild(b);
            });
            function syncRate() {
              var current = video ? video.playbackRate : 1;
              speedGroup.querySelectorAll('.speed-btn').forEach(function(b) {
                var on = Math.abs(parseFloat(b.dataset.rate) - current) < 0.001;
                b.classList.toggle('active', on);
                b.setAttribute('aria-pressed', on ? 'true' : 'false');
              });
            }
            function setRate(rate) {
              if (!video) return;
              video.defaultPlaybackRate = rate;
              video.playbackRate = rate;
              followRate();
            }
            // The rate also changes from the video's own controls.
            function followRate() {
              syncRate();
              video.defaultPlaybackRate = video.playbackRate;
              if (video.playbackRate > 2) enterFast(); else leaveFast();
            }

            // Above 2x the system draws only key frames of a file: a still
            // picture under fast speech. There the app hands over the same
            // file in pieces, and MediaSource draws every frame. A video that
            // cannot be played so keeps playing the ordinary way.
            var fast = null, fastRefused = false;
            var fileSrc = video ? video.getAttribute('src') : '';
            function ask(body) { body.video = fileSrc; return window.webkit.messageHandlers.ikesuFastVideo.postMessage(body); }
            function once(target, name) {
              return new Promise(function(done) { target.addEventListener(name, done, { once: true }); });
            }
            function bytes(text) {
              if (Uint8Array.fromBase64) return Uint8Array.fromBase64(text);
              return Uint8Array.from(atob(text), function(c) { return c.charCodeAt(0); });
            }
            function bufferedTo(time) {
              for (var i = 0; i < video.buffered.length; i++)
                if (video.buffered.start(i) <= time + 0.25 && video.buffered.end(i) > time) return video.buffered.end(i);
              return -1;
            }
            // Puts another source under the video at the same place. Until the
            // new source has its metadata, `place` is where the video is.
            var place = null;
            function here() { return place === null ? video.currentTime : place; }
            function swap(setSource) {
              var at = here(), playing = !video.paused && !video.ended;
              place = wanted = at;
              fresh = true;
              tries = 0;
              setSource();
              video.addEventListener('loadedmetadata', function() {
                if (place !== at) return;
                place = null;
                video.currentTime = at;
              }, { once: true });
              if (playing) video.play().catch(function() {});
            }
            function leaveFast(refused) {
              if (refused) { fastRefused = true; video.dataset.fastRefused = String(refused); }
              if (!fast) return;
              var shown = fast.shown;
              fast = null;
              ask({ stop: true }).catch(function() {});
              if (shown) swap(function() { video.srcObject = null; video.src = fileSrc; });
            }
            async function enterFast() {
              if (fast || fastRefused || !window.MediaSource || !window.webkit || !video.readyState) return;
              var mine = fast = { shown: false, session: '', buffer: null, waiting: null, ended: false, busy: false, seek: null, stale: false };
              try {
                var from = here(), info = await ask({ start: from });
                if (fast !== mine) return;
                if (!MediaSource.isTypeSupported(info.type)) throw new Error('type');
                mine.session = info.session;
                mine.waiting = await ask({ next: info.session });
                if (fast !== mine) return;
                var media = mine.media = new MediaSource(), opened = once(media, 'sourceopen');
                mine.shown = true;
                swap(function() { video.removeAttribute('src'); video.srcObject = media; });
                await opened;
                if (fast !== mine) return;
                media.duration = info.duration;
                mine.buffer = media.addSourceBuffer(info.type);
                // Moved while the pieces were made ready.
                if (here() < from || here() > from + 10) mine.seek = here();
                feed(mine);
              } catch (e) {
                if (fast === mine) leaveFast(e);
              }
            }
            async function append(mine, data) {
              var done = once(mine.buffer, 'updateend');
              mine.buffer.appendBuffer(data);
              await done;
            }
            async function drop(mine, from, to) {
              if (to <= from) return;
              var done = once(mine.buffer, 'updateend');
              mine.buffer.remove(from, to);
              await done;
            }
            // Brings a source that begins at 0 to the place wanted. On some
            // systems the place set with the metadata is lost, and the first
            // picture is a tenth of a second in, so playback from the very
            // start would wait for one before it.
            // `fresh` until a new source has come to its place. A move made
            // before a file shows its first picture is lost the same way.
            var wanted = null, fresh = false, tries = 0;
            function settle() {
              if (wanted === null || place !== null) return;
              if (!fast || !fast.shown) {
                if (!fresh || video.seeking) return;
                if (video.currentTime < Math.min(wanted, 0.25) - 0.002 && tries++ < 5) video.currentTime = wanted;
                else fresh = false;
                return;
              }
              if (!video.buffered.length) return;
              var goal = wanted, first = video.buffered.start(0);
              // A move to before the first picture never ends by itself.
              if (video.seeking && video.currentTime >= first) return;
              if (goal < first && first - goal <= 0.25) goal = first + 0.01;
              // The player rounds the time it is given.
              if (video.currentTime >= Math.min(goal, 0.25) - 0.002) { wanted = null; fresh = false; return; }
              if (bufferedTo(goal) >= 0) video.currentTime = goal;
            }
            // Keeps half a minute ready ahead of the place being played.
            async function feed(mine) {
              if (mine.busy || !mine.buffer) return;
              mine.busy = true;
              try {
                while (fast === mine) {
                  if (mine.seek !== null) {
                    var to = mine.seek;
                    mine.seek = null;
                    if (mine.stale || bufferedTo(to) < 0) {
                      // Until the buffer starts over, any newer seek wins.
                      mine.stale = true;
                      var info = await ask({ start: to });
                      if (fast !== mine) return;
                      mine.session = info.session;
                      if (mine.seek !== null) continue;
                      await drop(mine, 0, Infinity);
                      mine.waiting = null;
                      mine.ended = false;
                      mine.stale = false;
                    }
                    continue;
                  }
                  settle();
                  if (mine.ended || bufferedTo(here()) - here() > 30) return;
                  if (mine.waiting === null) mine.waiting = await ask({ next: mine.session });
                  if (fast !== mine) return;
                  if (mine.seek !== null) continue;
                  if (mine.waiting === '') {
                    mine.ended = true;
                    if (mine.media.readyState === 'open') mine.media.endOfStream();
                    return;
                  }
                  try {
                    await append(mine, bytes(mine.waiting));
                    mine.waiting = null;
                  } catch (e) {
                    if (e.name !== 'QuotaExceededError') throw e;
                    // Full: make room behind, or try again as it plays on.
                    await drop(mine, 0, video.currentTime - 2);
                    try { await append(mine, bytes(mine.waiting)); mine.waiting = null; } catch (again) {
                      if (again.name !== 'QuotaExceededError' || bufferedTo(here()) - here() < 1) throw again;
                      return;
                    }
                  }
                }
              } catch (e) {
                if (fast === mine) leaveFast(e);
              } finally { mine.busy = false; }
            }
            if (video) {
              video.addEventListener('timeupdate', function() { if (fast) feed(fast); });
              ['loadeddata', 'canplay', 'seeked', 'timeupdate'].forEach(function(name) {
                video.addEventListener(name, function() { if (!fast || !fast.shown) settle(); });
              });
              video.addEventListener('seeking', function() {
                if (place !== null) return;
                // Not the start a new source shows before it is brought to its place.
                if (!fresh || wanted === null || video.currentTime >= 0.25) wanted = video.currentTime;
                if (!fresh && video.readyState < 2 && (!fast || !fast.shown)) { fresh = true; tries = 0; }
                if (!fast || !fast.buffer) return;
                // Every seek, also into what is ready: it replaces an earlier
                // one still waiting its turn.
                fast.seek = video.currentTime;
                feed(fast);
              });
              // A move that overtakes another one is now and then never ended by
              // the player, though all of it is ready: moving once more ends it.
              // Longer each time, so that a slow machine can finish by itself;
              // a move to anywhere else starts over.
              var stuck = null, patience = 1000, again = null;
              var unstick = function() {
                if (!fast || !fast.shown || !video.seeking) return;
                var at = video.currentTime, end = bufferedTo(at);
                if (place === null && video.readyState >= 3 && end >= 0) {
                  patience *= 2;
                  video.currentTime = again = end - at > 0.02 ? at + 0.01 : at - 0.01;
                }
                stuck = setTimeout(unstick, patience);
              };
              video.addEventListener('seeking', function() {
                if (again === null || Math.abs(video.currentTime - again) > 0.005) patience = 1000;
                again = null;
                clearTimeout(stuck);
                stuck = setTimeout(unstick, patience);
              });
              video.addEventListener('seeked', function() { clearTimeout(stuck); patience = 1000; });
              video.addEventListener('error', function() { if (fast && fast.shown) leaveFast(video.error ? video.error.message : 'error'); });
            }
            function stepRate(dir) {
              if (!video) return;
              var current = video.playbackRate, idx = 0;
              for (var i = 0; i < speeds.length; i++) if (speeds[i] <= current + 0.001) idx = i;
              if (dir < 0 && speeds[idx] >= current - 0.001) idx -= 1;
              else if (dir > 0) idx += 1;
              setRate(speeds[Math.max(0, Math.min(speeds.length - 1, idx))]);
            }
            if (video) {
              video.addEventListener('ratechange', followRate);
              // A speed chosen before the file was ready.
              video.addEventListener('loadedmetadata', followRate);
            }
            syncRate();

            function nativeFullscreenElement() {
              return document.fullscreenElement || document.webkitFullscreenElement || null;
            }
            function syncFullState() {
              var full = nativeFullscreenElement() === viewer || viewer.classList.contains('in-window');
              viewer.classList.toggle('is-full', full);
              fsButton.setAttribute('aria-label', full ? '全画面を終了' : '全画面');
              fsButton.title = full ? '全画面を終了（F / Esc）' : '全画面（F）';
              var active = strip.querySelector('.thumb-btn.active');
              if (active) revealThumb(active);
            }
            // Full screen covers the video and the scene strip together. When
            // the page cannot enter native full screen, the box fills the
            // window instead.
            function enterFull() {
              var request = viewer.requestFullscreen || viewer.webkitRequestFullscreen;
              var fallback = function() { viewer.classList.add('in-window'); syncFullState(); };
              if (!request) { fallback(); return; }
              try {
                var result = request.call(viewer);
                if (result && typeof result.catch === 'function') result.catch(fallback);
              } catch (e) {
                fallback();
              }
            }
            function exitFull() {
              if (viewer.classList.contains('in-window')) {
                viewer.classList.remove('in-window');
                syncFullState();
                return;
              }
              var exit = document.exitFullscreen || document.webkitExitFullscreen;
              if (exit && nativeFullscreenElement()) exit.call(document);
            }
            function toggleFull() {
              if (viewer.classList.contains('is-full')) exitFull(); else enterFull();
            }
            fsButton.addEventListener('click', toggleFull);
            document.addEventListener('fullscreenchange', syncFullState);
            document.addEventListener('webkitfullscreenchange', syncFullState);
            if (video) video.addEventListener('dblclick', function(ev) { ev.preventDefault(); toggleFull(); });

            var posterCleared = false;
            function clearPoster() {
              posterCleared = true;
              if (video && video.hasAttribute('poster')) video.removeAttribute('poster');
            }
            if (video) {
              video.addEventListener('playing', clearPoster);
              video.addEventListener('seeking', clearPoster);
            }
            window.__ikesuSetVideoPoster = function(dataUrl) {
              if (!video || posterCleared || typeof dataUrl !== 'string' || !dataUrl) return;
              if (!video.paused || video.seeking || video.currentTime > 0 || (fast && fast.shown)) return;
              video.setAttribute('poster', dataUrl);
            };

            window.__ikesuSetVideoScenes = function(scenes) {
              if (spinner) spinner.style.display = 'none';
              items = Array.isArray(scenes) ? scenes : [];
              strip.innerHTML = '';
              if (!items.length) {
                commentButton.hidden = true;
                statusText.textContent = 'シーン変化サムネイルを取得できませんでした';
                return;
              }
              items.forEach(function(item, idx) {
                var btn = document.createElement('button');
                btn.type = 'button';
                btn.className = 'thumb-btn';
                var img = document.createElement('img');
                img.className = 'thumb-img';
                img.addEventListener('load', function() {
                  if (img.naturalHeight <= img.naturalWidth) return;
                  btn.classList.add('tall');
                  if (btn.classList.contains('active')) revealThumb(btn);
                });
                img.src = item.dataUrl;
                var label = document.createElement('div');
                label.className = 'thumb-time';
                label.textContent = item.label;
                btn.appendChild(img);
                btn.appendChild(label);
                btn.addEventListener('click', function(ev) {
                  if (ev.detail > 1) return;
                  pressed = idx;
                  selectIndex(idx, true);
                });
                strip.appendChild(btn);
              });
              selected = -1;
              selectIndex(video ? sceneAt(video.currentTime) : 0, false);
              refreshSceneComments();
            };

            document.addEventListener('keydown', function(ev) {
              var tag = ev.target && ev.target.tagName;
              if (tag === 'INPUT' || tag === 'TEXTAREA' || (ev.target && ev.target.isContentEditable)) return;
              if (ev.metaKey || ev.ctrlKey || ev.altKey) return;
              if (ev.key === 'ArrowLeft' && items.length) {
                ev.preventDefault();
                selectIndex(Math.max(0, (selected < 0 ? 0 : selected) - 1), true);
              } else if (ev.key === 'ArrowRight' && items.length) {
                ev.preventDefault();
                selectIndex(Math.min(items.length - 1, (selected < 0 ? 0 : selected) + 1), true);
              } else if (ev.key === ' ' && video) {
                ev.preventDefault();
                if (video.paused) { video.play(); } else { video.pause(); }
              } else if (ev.key === '<' || ev.key === '>') {
                ev.preventDefault();
                stepRate(ev.key === '>' ? 1 : -1);
              } else if (ev.key === 'f' || ev.key === 'F') {
                ev.preventDefault();
                toggleFull();
              } else if (ev.key === 'Escape' && viewer.classList.contains('in-window')) {
                ev.preventDefault();
                exitFull();
              }
            });
          })();
          </script>
        </body>
        </html>
        """
    }

    public static func renderPlainTextHTML(_ text: String, title: String) -> String {
        let escapedTitle = escapeHTML(title)
        let escapedBody = escapeHTML(text)
        return """
        <!doctype html>
        <html lang="ja">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(escapedTitle)</title>
        <style>
        :root { color-scheme: light dark; }
        body {
          margin: 0;
          padding: 20px 24px;
          font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Hiragino Kaku Gothic ProN", monospace;
          font-size: 13px;
          line-height: 1.6;
          background: #ffffff;
          color: #1f2328;
        }
        pre {
          margin: 0;
          white-space: pre-wrap;
          word-break: break-word;
        }
        @media (prefers-color-scheme: dark) {
          body { background: #161821; color: #d8dee9; }
        }
        </style>
        </head>
        <body><pre>\(escapedBody)</pre></body>
        </html>
        """
    }

    public static func renderMarkdownHTML(_ markdown: String, title: String, baseURL: URL? = nil) -> String {
        let escapedTitle = escapeHTML(title)
        let baseTag: String
        if let baseURL {
            let dirURL = baseURL.isFileURL && !baseURL.hasDirectoryPath
                ? baseURL.appendingPathComponent("", isDirectory: true)
                : baseURL
            baseTag = "\n        <base href=\"\(escapeHTML(dirURL.absoluteString))\">"
        } else {
            baseTag = ""
        }
        let bodyHTML = markdownToHTMLBody(markdown, baseURL: baseURL)
        return """
        <!doctype html>
        <html lang="ja">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">\(baseTag)
        <title>\(escapedTitle)</title>
        <style>
        :root { color-scheme: light dark; }
        body {
          margin: 0 auto;
          max-width: 980px;
          padding: 28px 32px 64px;
          font-family: -apple-system, BlinkMacSystemFont, "Hiragino Sans", "Hiragino Kaku Gothic ProN", "Yu Gothic", sans-serif;
          font-size: 15px;
          line-height: 1.72;
          background: #ffffff;
          color: #1f2328;
          word-wrap: break-word;
        }
        h1, h2, h3, h4, h5, h6 {
          margin-top: 1.4em;
          margin-bottom: 0.6em;
          font-weight: 650;
          line-height: 1.3;
        }
        h1 { font-size: 1.85em; padding-bottom: 0.3em; border-bottom: 1px solid #d0d7de; margin-top: 0.2em; }
        h2 { font-size: 1.4em; padding-bottom: 0.25em; border-bottom: 1px solid #e5e9ef; }
        h3 { font-size: 1.15em; }
        p { margin: 0.7em 0; }
        a { color: #0969da; text-decoration: none; }
        a:hover { text-decoration: underline; }
        blockquote {
          margin: 0.9em 0;
          padding: 0.5em 1em;
          border-left: 4px solid #d0d7de;
          background: #f6f8fa;
          color: #57606a;
          border-radius: 0 6px 6px 0;
        }
        code {
          font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace;
          font-size: 0.9em;
          padding: 0.15em 0.4em;
          border-radius: 5px;
          background: rgba(175, 184, 193, 0.22);
        }
        pre {
          margin: 1em 0;
          padding: 14px 16px;
          overflow-x: auto;
          border-radius: 8px;
          background: #f6f8fa;
          border: 1px solid #e5e9ef;
          line-height: 1.5;
        }
        pre code {
          padding: 0;
          background: transparent;
          font-size: 13px;
        }
        ul, ol { margin: 0.6em 0; padding-left: 1.6em; }
        li { margin: 0.28em 0; }
        hr { border: 0; border-top: 1px solid #d0d7de; margin: 1.5em 0; }
        .table-wrap { overflow-x: auto; margin: 1em 0; }
        table {
          border-collapse: collapse;
          width: 100%;
          font-size: 13.5px;
        }
        th, td {
          border: 1px solid #d0d7de;
          padding: 7px 11px;
          text-align: left;
          vertical-align: top;
        }
        th { background: #f6f8fa; font-weight: 600; white-space: nowrap; }
        tr:nth-child(even) td { background: rgba(175, 184, 193, 0.08); }
        img {
          max-width: 100%;
          height: auto;
          border-radius: 6px;
          vertical-align: middle;
        }
        td img, th img {
          max-width: 280px;
          max-height: 280px;
          width: auto;
          height: auto;
          display: block;
          margin: 4px 0;
        }
        @media (prefers-color-scheme: dark) {
          body { background: #161821; color: #d8dee9; }
          h1 { border-bottom-color: #2e3440; }
          h2 { border-bottom-color: #262b38; }
          a { color: #7aa2f7; }
          blockquote { border-left-color: #414868; background: #1e2230; color: #a9b1d6; }
          code { background: rgba(122, 162, 247, 0.14); }
          pre { background: #1a1d29; border-color: #2a2f42; }
          hr { border-top-color: #2e3440; }
          th, td { border-color: #2e3440; }
          th { background: #1f2433; }
          tr:nth-child(even) td { background: rgba(255, 255, 255, 0.025); }
        }
        </style>
        </head>
        <body>
        \(bodyHTML)
        </body>
        </html>
        """
    }

    // MARK: - Lightweight GFM Markdown -> HTML

    private static func markdownToHTMLBody(_ raw: String, baseURL: URL?) -> String {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var out: [String] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fence = String(trimmed.prefix(3))
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                out.append("<pre><code>\(escapeHTML(codeLines.joined(separator: "\n")))</code></pre>")
                continue
            }

            // Horizontal rule
            if isHorizontalRule(trimmed) {
                out.append("<hr>")
                i += 1
                continue
            }

            // ATX Heading
            if let (level, text) = parseHeading(trimmed) {
                out.append("<h\(level)>\(renderInline(text, baseURL: baseURL))</h\(level)>")
                i += 1
                continue
            }

            // GFM Table (header row + separator row)
            if i + 1 < lines.count,
               line.contains("|"),
               isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(line)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowLine = lines[i]
                    if rowLine.trimmingCharacters(in: .whitespaces).isEmpty || !rowLine.contains("|") {
                        break
                    }
                    rows.append(splitTableRow(rowLine))
                    i += 1
                }
                var html = "<div class=\"table-wrap\"><table><thead><tr>"
                for h in headers {
                    html += "<th>\(renderInline(h, baseURL: baseURL))</th>"
                }
                html += "</tr></thead><tbody>"
                for row in rows {
                    html += "<tr>"
                    for idx in 0..<max(headers.count, row.count) {
                        let cell = idx < row.count ? row[idx] : ""
                        html += "<td>\(renderInline(cell, baseURL: baseURL))</td>"
                    }
                    html += "</tr>"
                }
                html += "</tbody></table></div>"
                out.append(html)
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let q = lines[i].trimmingCharacters(in: .whitespaces)
                    if !q.hasPrefix(">") { break }
                    var content = String(q.dropFirst())
                    if content.hasPrefix(" ") { content.removeFirst() }
                    quoteLines.append(content)
                    i += 1
                }
                out.append("<blockquote><p>\(quoteLines.map { renderInline($0, baseURL: baseURL) }.joined(separator: "<br>"))</p></blockquote>")
                continue
            }

            // Unordered list
            if let firstItem = parseUnorderedItem(trimmed) {
                var items = [firstItem]
                i += 1
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if let nextItem = parseUnorderedItem(t) {
                        items.append(nextItem)
                        i += 1
                    } else {
                        break
                    }
                }
                out.append("<ul>" + items.map { "<li>\(renderInline($0, baseURL: baseURL))</li>" }.joined() + "</ul>")
                continue
            }

            // Ordered list
            if let firstItem = parseOrderedItem(trimmed) {
                var items = [firstItem]
                i += 1
                while i < lines.count {
                    let t = lines[i].trimmingCharacters(in: .whitespaces)
                    if let nextItem = parseOrderedItem(t) {
                        items.append(nextItem)
                        i += 1
                    } else {
                        break
                    }
                }
                out.append("<ol>" + items.map { "<li>\(renderInline($0, baseURL: baseURL))</li>" }.joined() + "</ol>")
                continue
            }

            // Paragraph
            var paraLines: [String] = [trimmed]
            i += 1
            while i < lines.count {
                let next = lines[i]
                let nt = next.trimmingCharacters(in: .whitespaces)
                if nt.isEmpty || nt.hasPrefix("```") || nt.hasPrefix("~~~") || nt.hasPrefix(">")
                    || parseHeading(nt) != nil || parseUnorderedItem(nt) != nil || parseOrderedItem(nt) != nil
                    || isHorizontalRule(nt)
                    || (i + 1 < lines.count && next.contains("|") && isTableSeparator(lines[i + 1])) {
                    break
                }
                paraLines.append(nt)
                i += 1
            }
            out.append("<p>\(paraLines.map { renderInline($0, baseURL: baseURL) }.joined(separator: "<br>"))</p>")
        }

        return out.joined(separator: "\n")
    }

    private static func parseHeading(_ line: String) -> (Int, String)? {
        var hashes = 0
        for ch in line {
            if ch == "#" { hashes += 1 } else { break }
        }
        guard hashes >= 1 && hashes <= 6 else { return nil }
        let rest = line.dropFirst(hashes)
        guard rest.first == " " || rest.first == "\t" else { return nil }
        return (hashes, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func isHorizontalRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3 else { return false }
        return compact.allSatisfy({ $0 == "-" })
            || compact.allSatisfy({ $0 == "*" })
            || compact.allSatisfy({ $0 == "_" })
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let cells = splitTableRow(line)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let t = cell.trimmingCharacters(in: .whitespaces)
            guard t.count >= 3 else { return false }
            let core = t.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return core.count >= 1 && core.allSatisfy { $0 == "-" }
        }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseUnorderedItem(_ line: String) -> String? {
        for prefix in ["- ", "* ", "+ "] {
            if line.hasPrefix(prefix) {
                return String(line.dropFirst(prefix.count))
            }
        }
        return nil
    }

    private static func parseOrderedItem(_ line: String) -> String? {
        guard let dotIdx = line.firstIndex(of: ".") else { return nil }
        let digits = line[..<dotIdx]
        guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber }) else { return nil }
        let afterDot = line.index(after: dotIdx)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        return String(line[line.index(after: afterDot)...])
    }

    private static func renderInline(_ text: String, baseURL: URL? = nil) -> String {
        // Protect inline code spans first so markdown syntax inside backticks is untouched.
        var codePlaceholders: [String] = []
        var imagePlaceholders: [String] = []
        var working = ""
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "`" {
                let afterTick = text.index(after: idx)
                if let close = text[afterTick...].firstIndex(of: "`") {
                    let code = String(text[afterTick..<close])
                    let token = "\u{0000}CODE\(codePlaceholders.count)\u{0000}"
                    codePlaceholders.append("<code>\(escapeHTML(code))</code>")
                    working.append(token)
                    idx = text.index(after: close)
                    continue
                }
            }
            working.append(text[idx])
            idx = text.index(after: idx)
        }

        // Escape raw HTML in non-code text.
        var escaped = escapeHTML(working)

        // Markdown images: ![alt](src) — convert BEFORE [label](href) so "!" isn't left behind.
        if let imgRe = try? NSRegularExpression(pattern: #"\!\[([^\]]*)\]\(([^)\s]+)\)"#) {
            let ns = escaped as NSString
            let matches = imgRe.matches(in: escaped, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let alt = ns.substring(with: m.range(at: 1))
                let rawSrc = ns.substring(with: m.range(at: 2))
                let replacement: String
                if let safeSrc = resolveImageSrc(rawSrc, baseURL: baseURL) {
                    replacement = "<img src=\"\(safeSrc)\" alt=\"\(alt)\">"
                } else {
                    replacement = alt
                }
                let token = "\u{0000}IMG\(imagePlaceholders.count)\u{0000}"
                imagePlaceholders.append(replacement)
                escaped = (escaped as NSString).replacingCharacters(in: m.range, with: token)
            }
        }

        // Markdown links: [label](href)
        if let linkRe = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)\s]+)\)"#) {
            let ns = escaped as NSString
            let matches = linkRe.matches(in: escaped, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let label = ns.substring(with: m.range(at: 1))
                let rawHref = ns.substring(with: m.range(at: 2))
                let safeHref = sanitizeHref(rawHref)
                let replacement = "<a href=\"\(safeHref)\">\(label)</a>"
                escaped = (escaped as NSString).replacingCharacters(in: m.range, with: replacement)
            }
        }

        // Bold **text**
        if let boldRe = try? NSRegularExpression(pattern: #"\*\*([^*]+)\*\*"#) {
            escaped = boldRe.stringByReplacingMatches(
                in: escaped,
                range: NSRange(location: 0, length: (escaped as NSString).length),
                withTemplate: "<strong>$1</strong>"
            )
        }

        // Strikethrough ~~text~~
        if let strikeRe = try? NSRegularExpression(pattern: #"~~([^~]+)~~"#) {
            escaped = strikeRe.stringByReplacingMatches(
                in: escaped,
                range: NSRange(location: 0, length: (escaped as NSString).length),
                withTemplate: "<del>$1</del>"
            )
        }

        // Restore image tags and inline code spans.
        for (i, htmlImg) in imagePlaceholders.enumerated() {
            escaped = escaped.replacingOccurrences(of: "\u{0000}IMG\(i)\u{0000}", with: htmlImg)
        }
        for (i, htmlCode) in codePlaceholders.enumerated() {
            escaped = escaped.replacingOccurrences(of: "\u{0000}CODE\(i)\u{0000}", with: htmlCode)
        }
        return escaped
    }

    private static func resolveImageSrc(_ escapedSrc: String, baseURL: URL?) -> String? {
        let raw = escapedSrc
            .replacingOccurrences(of: "&amp;", with: "&")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("vbscript:") {
            return nil
        }
        if lower.hasPrefix("data:") {
            return lower.hasPrefix("data:image/") ? escapeHTML(raw) : nil
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://") {
            return escapeHTML(raw)
        }
        if raw.hasPrefix("/") {
            let fileURL = URL(fileURLWithPath: raw).standardizedFileURL
            return escapeHTML(fileURL.absoluteString)
        }
        if let baseURL, baseURL.isFileURL {
            let decoded = raw.removingPercentEncoding ?? raw
            let resolved = URL(fileURLWithPath: decoded, relativeTo: baseURL).standardizedFileURL
            return escapeHTML(resolved.absoluteString)
        }
        return escapeHTML(raw)
    }

    private static func sanitizeHref(_ href: String) -> String {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("javascript:") || lower.hasPrefix("data:") || lower.hasPrefix("vbscript:") {
            return "#"
        }
        return trimmed.replacingOccurrences(of: "\"", with: "%22")
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
