import { discoverRichContent, displayBody } from "./rich.mjs";
import path from "node:path";
import { DEFAULT_LATER_MS } from "./common.mjs";

export function fmtDeadline(decision, now = Date.now()) {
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

export function optionDescription(option) {
  return typeof option?.description === "string" ? option.description : "";
}

export function optionPreview(option) {
  return typeof option?.preview === "string" ? option.preview.trimEnd() : "";
}

export function durationLabel(ms) {
  if (ms >= 60_000) return `${Math.round(ms / 60_000)}分`;
  return `${Math.max(1, Math.round(ms / 1000))}秒`;
}

export function sourceLabel(decision) {
  const origin = decision.origin || {};
  if (origin.agent) return `🤖 ${origin.agent}`;
  const kinds = {
    command_guard: "🛡 危険コマンドの承認",
    tool_permission: "🔐 ツールの許可",
    agent_prompt: "💬 エージェントの質問",
    ask: "❓ 確認",
  };
  return kinds[decision.kind] || "";
}

// All four fields are explicit, even when origin metadata is missing.
export function locationLabel(decision, machine) {
  const origin = decision.origin || {};
  const id = machine?.id || origin.machine;
  const host = id === "local" ? "ローカル" : machine?.label || id || "不明";
  const project = origin.cwd ? path.basename(origin.cwd) : "不明";
  const space = origin.workspace_label || "不明";
  const pane = origin.outside_pane ? "ペインの外" : [origin.pane_label || origin.pane_id, origin.agent].filter(Boolean).join(" / ") || "不明";
  return [host, project, space, pane].filter((part, index, parts) => index === 0 || part !== parts[index - 1]).join("｜");
}

export function approvalCommand(decision) {
  return decision.kind === "command_guard" || isClaudeCommandPermission(decision) ? String(decision.origin?.command || "") : "";
}

export function isClaudeCommandPermission(decision) {
  return decision.kind === "tool_permission" && decision.origin?.agent === "claude" && Boolean(decision.origin?.tool && decision.origin?.command);
}

export function approvalTargetRange(decision) {
  const command = approvalCommand(decision);
  const target = String(decision.origin?.target_command || "");
  if (!command) return null;
  if (!target || target === command) return {start: 0, length: command.length};
  if (command.includes("***") || /['"`$\\\n]/.test(target)) return null;
  if (!command.startsWith(target) || command.indexOf(target, 1) >= 0) return null;
  return /^(?:\s*&&|\s*\|\||\s*\|(?!\|)|\s*;|\n)/.test(command.slice(target.length))
    ? {start: 0, length: target.length} : null;
}

const UNIT_OPS = new Set(["", "&&", "||", "|", ";", "\n"]);
const UNIT_VERDICTS = new Set(["allow", "ask", "block", "unjudged"]);

// origin.command_units -> per-line rows for the panel. Any malformed element
// or unknown verdict drops the whole list so the old one-block view returns.
export function approvalUnits(decision) {
  if (decision.kind !== "command_guard") return null;
  const raw = decision.origin?.command_units;
  if (!Array.isArray(raw) || raw.length === 0) return null;
  const str = value => (typeof value === "string" ? value : undefined);
  const units = [];
  for (const item of raw) {
    if (!item || typeof item !== "object" || Array.isArray(item)) return null;
    if (typeof item.op !== "string" || !UNIT_OPS.has(item.op)) return null;
    if (typeof item.text !== "string" || typeof item.label !== "string" || !item.label) return null;
    if (typeof item.verdict !== "string" || !UNIT_VERDICTS.has(item.verdict)) return null;
    for (const key of ["rule", "reason", "target"]) {
      if (item[key] !== undefined && item[key] !== null && typeof item[key] !== "string") return null;
    }
    units.push({op: item.op, text: item.text, label: item.label, verdict: item.verdict,
      rule: str(item.rule) || "", reason: str(item.reason) || "", target: str(item.target) || ""});
  }
  return units;
}

export function approvalUnitsHeading(units, origin = {}) {
  if (!units) return "";
  const flagged = units.map((u, i) => (u.verdict === "ask" || u.verdict === "block" ? i + 1 : 0)).filter(Boolean);
  if (flagged.length === 0) {
    const rule = String(origin.guard_rule || "");
    const reason = String(origin.guard_reason || "");
    return `行を特定できない${rule ? `（規則 ${rule}）` : ""}${reason ? "\n" + reason : ""}`;
  }
  return `${units.length}行のうち ${flagged.join("・")}行目が確認対象`;
}

export function approvalFields(body) {
  const original = String(body || "");
  const inherited = original.match(/^申請文（(外側(?:から引き継ぎ|のコマンド [^\n]* から引き継ぎ))）\n/u);
  const text = inherited ? original.slice(inherited[0].length) : original;
  const labels = {"対象プロジェクト": "対象", "必要な理由": "理由", "実施内容": "内容", "確認済み": "確認済み", "戻し方": "戻し方"};
  const matches = [];
  const candidates = text.matchAll(/(対象プロジェクト|必要な理由|実施内容|確認済み|戻し方)[:：]/gu);
  const quotes = {"'":"'", '"':'"', '`':'`', '「':'」', '『':'』'};
  let cursor = 0, closing = "", escaped = false;
  for (const match of candidates) {
    for (; cursor < match.index; cursor++) {
      const char = text[cursor];
      if (escaped) { escaped = false; continue; }
      if (char === "\\") { escaped = true; continue; }
      if (closing && char === closing) closing = "";
      else if (!closing && quotes[char]) closing = quotes[char];
    }
    if (!closing) matches.push(match);
  }
  if (matches.length < 3 || text.slice(0, matches[0].index).trim()) return null;
  const order = Object.keys(labels);
  if (matches.some((match, i) => i > 0 && order.indexOf(match[1]) <= order.indexOf(matches[i - 1][1]))) return null;
  const fields = matches.map((match, i) => ({label: labels[match[1]], value: text.slice(match.index + match[0].length, matches[i + 1]?.index ?? text.length).trim()}));
  return inherited ? [{label: "申請文", value: inherited[1]}, ...fields] : fields;
}

// Screen prompts can store the whole question in title, with either a copy
// or the question-progress label in body. Keep that question once and use a
// separate, non-repeated header only when the source actually supplies one.
export function decisionText(decision) {
  const title = String(decision.title || "");
  const body = String(decision.body || "");
  const questionLabel = String(decision.question_label || "");
  if (isClaudeCommandPermission(decision)) {
    return {title, body: "", question_label: questionLabel};
  }
  if (decision.kind !== "agent_prompt") {
    return {
      title: title || String(decision.decision_id || ""),
      body: body.trim() !== questionLabel.trim() ? body : "",
      question_label: questionLabel,
    };
  }
  const normalize = text => text.replace(/\s+/gu, " ").trim();
  const separateBody = body.trim() && normalize(body) !== normalize(questionLabel);
  let question = separateBody ? body : title || body;
  // A question number is a heading, not the question itself. A separate
  // supplement (for example Codex's countdown) must follow the full question.
  if (questionLabel.trim() && title.trim() && separateBody && !normalize(body).includes(normalize(title))) {
    question = title + "\n\n" + body;
  }
  const heading = questionLabel.trim() ? questionLabel : title;
  const repeated = normalize(question).startsWith(normalize(heading));
  return {title: heading.trim() && !repeated ? heading : "", body: question, question_label: ""};
}

export function projectName(decision) {
  const origin = decision.origin || {};
  if (origin.workspace_label) return origin.workspace_label;
  if (origin.cwd) return path.basename(origin.cwd);
  return "";
}

export function buildDialogSpec(decision, machine, queueRemaining = 0, options = {}) {
  const origin = decision.origin || {};
  const details = [];
  if (origin.command && decision.kind !== "command_guard" && !approvalCommand(decision)) {
    details.push({ label: "コマンド", value: String(origin.command), monospace: true });
  }
  if (origin.target_command && origin.target_command !== origin.command && decision.kind !== "command_guard") {
    details.push({ label: "対象コマンド", value: String(origin.target_command), monospace: true });
  }
  if (origin.cwd) details.push({ label: "場所", value: String(origin.cwd), monospace: true });
  if (origin.branch) details.push({ label: "ブランチ", value: String(origin.branch), monospace: true });
  if (origin.reason && origin.reason !== "screen_prompt" && decision.kind !== "command_guard") {
    details.push({ label: "理由", value: String(origin.reason) });
  }
  if (origin.pane_id && origin.pane_label && origin.pane_label !== origin.pane_id) details.push({ label: "ペイン", value: String(origin.pane_id), monospace: true });

  const machineId = machine?.id || origin.machine || "local";
  const remote = machineId !== "local";
  const units = approvalUnits(decision);
  const project = projectName(decision);
  const media = discoverRichContent(decision);
  const text = decisionText(decision);
  // `body` stays as asked (media discovery and guard fields read it); the
  // panel shows `display_body`, which omits the lines naming a listed local file.
  const shownBody = decision.kind === "command_guard" ? text.body
    : displayBody(text.body, [...media.images, ...(media.videos || []), ...(media.pages || [])]);
  return {
    media_sources: [...new Set([...media.links, ...media.images, ...(media.videos || []), ...(media.pages || [])])],
    kind: decision.kind || "",
    machine_id: machineId,
    window_title: project ? `ikesu 判断待ち — ${project}` : "ikesu 判断待ち",
    source: sourceLabel(decision),
    location: locationLabel(decision, machine),
    approval_command: approvalCommand(decision),
    approval_units: units,
    approval_units_heading: approvalUnitsHeading(units, origin),
    permission_explanation: isClaudeCommandPermission(decision) ? String(origin.explanation || "") : "",
    permission_command_note: isClaudeCommandPermission(decision) ? "画面の表示どおり（折り返しを含む）" : "",
    permission_warning: isClaudeCommandPermission(decision) ? String(origin.warning || "") : "",
    approval_target_range: approvalTargetRange(decision),
    approval_fields: decision.kind === "command_guard" ? approvalFields(decision.body) : null,
    machine: remote ? String(machine?.label || machineId) : "",
    ...text,
    ...(shownBody !== text.body ? { display_body: shownBody } : {}),
    details,
    options: (Array.isArray(decision.options) ? decision.options : []).map(
      (option) => ({
        id: String(option.id),
        label: String(option.label || option.id),
        description: optionDescription(option),
        preview: optionPreview(option),
        preview_unavailable: option?.preview_unavailable === true,
      }),
    ),
    multi_select: decision.multi_select === true,
    allow_text: decision.allow_text === true,
    deadline: decision.expires_unix_ms ? `期限 ${fmtDeadline(decision)}` : "",
    queue_remaining: queueRemaining,
    later_label: durationLabel(options.laterMs ?? DEFAULT_LATER_MS),
    daemon_pid: options.daemonPid ?? process.pid,
    decision_id: String(decision.decision_id || ""),
  };
}

// --- daemon ---------------------------------------------------------------------

export function decisionKey(machineId, decisionId) {
  return `${machineId} ${decisionId}`;
}

export function decisionIdOf(decision) {
  return String(decision?.decision_id || "");
}
