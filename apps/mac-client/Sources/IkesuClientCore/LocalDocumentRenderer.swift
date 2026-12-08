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
        .thumb-btn {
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
          <div class="header"><span>\(escapedTitle)</span></div>
          <div class="video-wrap">
            <video id="ikesu-video" controls playsinline preload="metadata" src="\(escapedSrc)"></video>
          </div>
          <div class="timeline-box">
            <div class="timeline-status" id="timeline-status">
              <span class="spinner" id="timeline-spinner"></span>
              <span id="timeline-text">シーン変化を抽出中…</span>
            </div>
            <div class="strip" id="timeline-strip"></div>
          </div>
          <script>
          (function() {
            var video = document.getElementById('ikesu-video');
            var strip = document.getElementById('timeline-strip');
            var statusText = document.getElementById('timeline-text');
            var spinner = document.getElementById('timeline-spinner');
            var items = [];
            var selected = -1;

            function selectIndex(idx, seek) {
              if (idx < 0 || idx >= items.length) return;
              selected = idx;
              var btns = strip.querySelectorAll('.thumb-btn');
              btns.forEach(function(b, i) {
                if (i === idx) {
                  b.classList.add('active');
                  b.scrollIntoView({ behavior: 'smooth', block: 'nearest', inline: 'nearest' });
                } else {
                  b.classList.remove('active');
                }
              });
              if (seek && video) {
                video.currentTime = items[idx].time;
              }
            }

            window.__ikesuSetVideoScenes = function(scenes) {
              if (spinner) spinner.style.display = 'none';
              items = Array.isArray(scenes) ? scenes : [];
              strip.innerHTML = '';
              if (!items.length) {
                statusText.textContent = 'シーン変化サムネイルを取得できませんでした';
                return;
              }
              statusText.textContent = 'シーン変化 ' + items.length + ' 件（クリックまたは ←/→ で移動・Space で再生）';
              items.forEach(function(item, idx) {
                var btn = document.createElement('button');
                btn.type = 'button';
                btn.className = 'thumb-btn';
                var img = document.createElement('img');
                img.className = 'thumb-img';
                img.src = item.dataUrl;
                var label = document.createElement('div');
                label.className = 'thumb-time';
                label.textContent = item.label;
                btn.appendChild(img);
                btn.appendChild(label);
                btn.addEventListener('click', function() { selectIndex(idx, true); });
                strip.appendChild(btn);
              });
              selectIndex(0, false);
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
