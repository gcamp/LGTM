"use strict";

// The Conversation view (GitHub's timeline) and the header above both views; discussion.js acts on the timeline.

// MARK: - Conversation view (GitHub timeline)

function setView(view) {
  if (view === state.view) return;
  const main = document.getElementById("main");
  state.scrolls[state.view] = main.scrollTop;
  state.view = view;
  document.body.classList.toggle("view-conversation", view === "conversation");
  main.scrollTop = state.scrolls[view] || 0;
  trackCurrentFile();
}

// A thread's file opens the Changes view there; Swift records the switch as the user's pick.
function showPath(path) {
  const index = state.files.findIndex((file) => file.path === path);
  if (index < 0 || state.diffless) return;
  setView("changes");
  post({ type: "view", view: "changes" });
  jumpToFile(index);
}

function toggleTimelineOpen(id) {
  if (state.timelineOpen.has(id)) state.timelineOpen.delete(id); else state.timelineOpen.add(id);
  if (id.startsWith("desc-")) { if (!state.editingHeader) renderHeader(); } else renderTimeline();
}

const RELATIVE_TIME = new Intl.RelativeTimeFormat(undefined, { numeric: "auto" });
const ABSOLUTE_TIME = new Intl.DateTimeFormat(undefined, { dateStyle: "full", timeStyle: "short" });
const TIME_UNITS = [["year", 31536000], ["month", 2592000], ["week", 604800], ["day", 86400], ["hour", 3600], ["minute", 60]];

function relativeTime(ms) {
  const seconds = (ms - Date.now()) / 1000;
  for (const [unit, size] of TIME_UNITS) {
    if (Math.abs(seconds) >= size) return RELATIVE_TIME.format(Math.trunc(seconds / size), unit);
  }
  return RELATIVE_TIME.format(0, "second");
}

function timeHTML(ms) {
  return `<time data-t="${ms}" title="${escapeHTML(ABSOLUTE_TIME.format(new Date(ms)))}">${escapeHTML(relativeTime(ms))}</time>`;
}

function refreshTimes() {
  for (const element of document.querySelectorAll("#timeline time[data-t]")) {
    element.textContent = relativeTime(Number(element.dataset.t));
  }
}

function linkHTML(url, label) {
  return url && safeURL(url) ? `<a class="gh" href="${escapeHTML(url)}" title="Open on GitHub">${label}</a>` : "";
}

function avatarHTML(actor, small) {
  const login = actor ? actor.login : "?";
  const classes = `avatar${small ? " small" : ""}${actor && actor.isBot ? " bot" : ""}`;
  const image = actor && actor.avatarURL && safeURL(actor.avatarURL) ? `<img src="${escapeHTML(actor.avatarURL)}" alt="">` : "";
  return `<span class="${classes}">${escapeHTML(login.slice(0, 1).toUpperCase())}${image}</span>`;
}

function actorHTML(actor) {
  if (!actor) return "";
  return `<b>${escapeHTML(actor.login)}</b>${actor.isBot ? ` <span class="bot-tag">bot</span>` : ""}`;
}

// GitHub bodies mix in HTML (bots fold their reviews in <details>); the renderer escapes it, so drop the common tags.
const GITHUB_TAGS = /<\/?(details|summary|sub|sup|br|img|p|div|span|picture|source|kbd|b|i|strong|em|hr|a)\b[^>]*>/gi;

function githubMarkdown(source) {
  let fenced = false;
  return source.replace(/\r\n?/g, "\n").split("\n").map((line) => {
    if (FENCE.test(line)) fenced = !fenced;
    if (fenced || FENCE.test(line)) return line;
    return line.replace(/<summary>([\s\S]*?)<\/summary>/gi, "**$1**").replace(GITHUB_TAGS, "");
  }).join("\n");
}

function bodyHTML(id, body, bot) {
  const open = state.timelineOpen.has(id);
  return `<div class="md clamp" data-clamp="${escapeHTML(id)}" style="--clamp: ${bot ? 180 : 400}px"${open ? ` data-open="1"` : ""}>` +
    `${renderMarkdown(githubMarkdown(body))}</div>`;
}

// Long bodies fold behind "Show more", measured once they are laid out.
function clampBodies(root) {
  for (const element of root.querySelectorAll(".clamp")) {
    const id = element.dataset.clamp;
    const limit = parseInt(element.style.getPropertyValue("--clamp"), 10);
    if (element.scrollHeight <= limit + 60) continue;
    const open = element.dataset.open === "1";
    element.classList.toggle("clamped", !open);
    element.insertAdjacentHTML("afterend",
      `<button class="link more" data-action="timeline-toggle" data-id="${escapeHTML(id)}">${open ? "Show less" : "Show more"}</button>`);
  }
}

function isUnseen(ms, actor) {
  const doc = state.timeline;
  return doc.seenBefore != null && ms > doc.seenBefore && !(actor && actor.login === doc.conversation.viewer);
}

function unseenHTML(ms, actor) {
  return isUnseen(ms, actor) ? `<span class="unseen" title="New since you last looked"></span>` : "";
}

function renderTimeline() {
  const element = document.getElementById("timeline");
  const doc = state.timeline;
  if (!state.key || !doc) { element.innerHTML = ""; return; }
  if (!doc.conversation) {
    const message = doc.error ? `Couldn't load the conversation: ${escapeHTML(doc.error)}` : doc.loading ? "Loading the conversation…" : "";
    element.innerHTML = message ? `<div class="tl-status">${message}</div>` : "";
    return;
  }
  const focus = focusedField(element);
  const items = doc.conversation.items;
  const list = items.length ? items.map(timelineItemHTML).join("") : `<div class="tl-status">No activity yet.</div>`;
  element.innerHTML = `<div class="tl-list tl-actions">${discussionHTML(doc.conversation)}</div>` +
    `<div class="tl-title">Activity<span class="muted">newest first</span></div><div class="tl-list">${list}</div>`;
  clampBodies(element);
  restoreFocus(focus);
}

// Re-rendering replaces the text boxes; the one being typed in keeps its focus and caret.
function focusedField(root) {
  const active = document.activeElement;
  if (!active || !active.id || !root.contains(active) || active.tagName !== "TEXTAREA") return null;
  return { id: active.id, start: active.selectionStart, end: active.selectionEnd };
}

function restoreFocus(focus) {
  const element = focus && document.getElementById(focus.id);
  if (!element) return;
  element.focus();
  element.setSelectionRange(focus.start, focus.end);
}

function timelineItemHTML(item) {
  switch (item.kind) {
    case "review": case "comment": case "threadComments": return cardHTML(item);
    case "commits": return commitsHTML(item);
    default: return eventHTML(item);
  }
}

const VERDICTS = { APPROVED: "Approved", CHANGES_REQUESTED: "Changes requested", COMMENTED: "Commented", DISMISSED: "Dismissed" };

function cardHTML(item) {
  const bot = item.actor && item.actor.isBot;
  let action = "commented";
  if (item.kind === "review") {
    action = `<span class="verdict ${escapeHTML(item.verdict || "")}">${escapeHTML(VERDICTS[item.verdict] || "Reviewed")}</span>`;
  } else if (item.kind === "threadComments") {
    const replied = item.threads.some((thread) => thread.replyTo);
    const count = item.threads.length;
    action = `${replied ? "replied" : "commented"} on ${count === 1 ? "a thread" : `${count} threads`}`;
  }
  const editable = item.kind !== "threadComments";
  const tools = editable ? commentToolsHTML(item.id, commentKind(item.kind), item.can, item.pending) : "";
  const head = `<div class="tl-head">${unseenHTML(item.at, item.actor)}${actorHTML(item.actor)} ${action}` +
    `<span>·</span>${timeHTML(item.at)}<span class="spacer"></span>${item.pending ? "" : linkHTML(item.url, "Open on GitHub")}` +
    `${tools ? `<span class="tools">${tools}</span>` : ""}</div>`;
  const reactions = editable ? reactionsHTML(item.id, item.reactions, (item.can || {}).react) : "";
  let body = item.body ? `<div class="tl-body">${bodyHTML(item.id, item.body, bot)}${reactions}</div>` : "";
  if (editable && isEditing(item.id)) body = `<div class="tl-body">${editFormHTML()}</div>`;
  else if (!item.body && reactions) body = `<div class="tl-body">${reactions}</div>`;
  const threads = item.threads.map(timelineThreadHTML).join("");
  return `<div class="tl-item">${avatarHTML(item.actor)}` +
    `<div class="tl-card${bot ? " bot" : ""}${item.pending ? " pending" : ""}">${head}${body}${threads}</div></div>`;
}

function timelineThreadHTML(thread) {
  const location = thread.line != null ? `${thread.path}:${thread.line}` : thread.path;
  const tags = (thread.isResolved ? `<span class="tag resolved">resolved</span>` : "") +
    (thread.isOutdated ? `<span class="tag outdated">outdated</span>` : "");
  const open = !thread.isResolved || state.timelineOpen.has(thread.id);
  const toggle = thread.isResolved
    ? `<button class="link" data-action="timeline-toggle" data-id="${escapeHTML(thread.id)}">${open ? "Hide" : "Show"}</button>` : "";
  const head = `<div class="th-head"><a class="th-loc" data-action="show-path" data-path="${escapeHTML(thread.path)}" ` +
    `${state.diffless ? "" : `title="Show in Changes"`}>${escapeHTML(location)}</a>${tags}<span class="spacer"></span>${toggle}</div>`;
  const first = thread.comments[0];
  if (!open) {
    const summary = first ? `<b>${escapeHTML(first.author.login)}</b>: ${escapeHTML(firstLine(first.body))}` : "";
    const count = thread.comments.length;
    const more = count > 1 ? `<span class="th-count">${count} comments</span>` : "";
    return `<div class="thread resolved collapsed">${head}<div class="th-summary">${summary}</div>${more}</div>`;
  }
  const replyTo = thread.replyTo
    ? `<div class="th-replyto">In reply to <b>${escapeHTML(thread.replyTo.author.login)}</b>: ${escapeHTML(firstLine(thread.replyTo.body))}</div>` : "";
  const lang = languageFor(thread.path);
  const hunk = thread.hunk.length ? `<div class="hunk">${thread.hunk.map((line) => hunkLineHTML(line, lang)).join("")}</div>` : "";
  const comments = thread.comments.map(threadCommentHTML).join("");
  return `<div class="thread${thread.isResolved ? " resolved" : ""}">${head}${replyTo}${hunk}${comments}${threadFooterHTML(thread)}</div>`;
}

function hunkLineHTML(line, lang) {
  const kind = line[0] === "+" ? "add" : line[0] === "-" ? "del" : "ctx";
  return `<div class="${kind}"><span class="sign">${escapeHTML(line[0] || " ")}</span>${highlight(line.slice(1), lang)}</div>`;
}

function threadCommentHTML(comment) {
  const pending = comment.id.startsWith("pending-");
  const tools = commentToolsHTML(comment.id, "PullRequestReviewComment", comment.can, pending);
  const meta = `<div class="tc-meta">${avatarHTML(comment.author, true)}${unseenHTML(comment.at, comment.author)}` +
    `${actorHTML(comment.author)}<span>·</span>${timeHTML(comment.at)}<span class="spacer"></span>${pending ? "" : linkHTML(comment.url, "↗")}` +
    `${tools ? `<span class="tools">${tools}</span>` : ""}</div>`;
  const body = isEditing(comment.id) ? `<div class="tc-edit">${editFormHTML()}</div>`
    : bodyHTML(comment.id, comment.body, comment.author.isBot) + reactionsHTML(comment.id, comment.reactions, (comment.can || {}).react);
  return `<div class="tc${pending ? " pending" : ""}">${meta}${body}</div>`;
}

function firstLine(text) {
  const line = githubMarkdown(text).split("\n").find((l) => l.trim()) || "";
  return line.replace(/^[#>*\-\s]+/, "").slice(0, 200);
}

const COMMITS_SHOWN = 5;

function commitsHTML(item) {
  const count = item.commits.length;
  const open = state.timelineOpen.has(item.id);
  const shown = open ? item.commits : item.commits.slice(0, COMMITS_SHOWN);
  const rows = shown.map((commit) => `<li>${commit.url && safeURL(commit.url)
    ? `<a href="${escapeHTML(commit.url)}" title="Open on GitHub"><code>${escapeHTML(commit.oid)}</code></a>`
    : `<code>${escapeHTML(commit.oid)}</code> `}${escapeHTML(commit.headline)}</li>`).join("");
  const more = count > COMMITS_SHOWN
    ? `<li><button class="link" data-action="timeline-toggle" data-id="${escapeHTML(item.id)}">${open ? "Show fewer" : `Show ${count - COMMITS_SHOWN} more`}</button></li>` : "";
  const who = item.actor ? `${actorHTML(item.actor)} ` : "";
  return `<div class="tl-event"><span class="ev-dot commits"></span>${unseenHTML(item.at, item.actor)}` +
    `<span>${who}${item.actor ? "pushed" : "Pushed"} ${count === 1 ? "a commit" : `${count} commits`}</span><span>·</span>${timeHTML(item.at)}` +
    `<ul class="commit-list">${rows}${more}</ul></div>`;
}

function eventHTML(item) {
  const detail = escapeHTML(item.detail || "");
  let text = "", dot = "";
  switch (item.kind) {
    case "reviewRequested": text = `requested a review from <b>${detail}</b>`; break;
    case "readyForReview": text = "marked this ready for review"; dot = "ready"; break;
    case "convertedToDraft": text = "converted this to a draft"; break;
    case "merged": text = `merged this${detail ? ` as <code>${detail}</code>` : ""}`; dot = "merged"; break;
    case "closed":
      // An issue's closing carries its reason: done reads as completed, otherwise as not planned.
      if (item.detail === "COMPLETED") { text = "closed this as completed"; dot = "merged"; }
      else if (item.detail === "NOT_PLANNED") { text = "closed this as not planned"; dot = "not-planned"; }
      else { text = "closed this"; dot = "closed"; }
      break;
    case "reopened": text = "reopened this"; dot = "reopened"; break;
    case "forcePushed": text = `force-pushed <code>${detail}</code>`; break;
    case "labeled":
      text = `added the <span class="label-chip" style="--chip: #${escapeHTML((item.color || "888888").replace(/[^0-9a-f]/gi, ""))}">${detail}</span> label`;
      break;
    default: return "";
  }
  return `<div class="tl-event"><span class="ev-dot ${dot}"></span>${unseenHTML(item.at, item.actor)}` +
    `<span>${actorHTML(item.actor) || "Someone"} ${text}</span><span>·</span>${timeHTML(item.at)}${linkHTML(item.url, "↗")}</div>`;
}

// MARK: - Header

function renderHeader() {
  const element = document.getElementById("pr-header");
  const header = state.header;
  if (!header) { element.innerHTML = ""; return; }
  if (state.editingHeader) {
    element.innerHTML = `<input id="h-title-input" value="${escapeHTML(header.title)}" placeholder="Title">
      <textarea id="h-body-input" placeholder="Description (Markdown)">${escapeHTML(header.body)}</textarea>
      ${header.editNote ? `<div class="h-note">${escapeHTML(header.editNote)}</div>` : ""}
      <div class="actions"><button data-action="cancel-header">Cancel</button>
        <button class="primary" data-action="save-header">Save</button></div>`;
    return;
  }
  const items = header.meta.map((item, index) => metaItemHTML(item, index < header.meta.length - 1)).join("");
  const pill = header.state ? `<span class="pill ${escapeHTML(header.state)}">${escapeHTML(STATE_LABELS[header.state] || header.state)}</span>` : "";
  const number = header.number ? `<span class="h-number">${escapeHTML(header.number)}</span>` : "";
  const descId = "desc-" + header.key;
  const body = header.body.trim()
    ? `<div class="md clamp" data-clamp="${escapeHTML(descId)}" style="--clamp: 420px"${state.timelineOpen.has(descId) ? ` data-open="1"` : ""}>` +
      `${renderMarkdown(githubMarkdown(header.body))}</div>`
    : `<div class="h-empty">No description.</div>`;
  const edit = header.editable === false ? "" : `<button data-action="edit-header" title="Edit the title and description">Edit</button>`;
  element.innerHTML = `<div class="h-top"><h1 class="h-title">${escapeHTML(header.title)}${number}</h1>${edit}</div>
    <div class="h-meta">${pill}${items}</div><div class="h-desc">${body}${descriptionReactionsHTML()}</div>`;
  clampBodies(element);
  watchMetaWrapping(element.querySelector(".h-meta"));
}

// The PR's or issue's own reactions, under its description, once the conversation has loaded.
function descriptionReactionsHTML() {
  const conv = conversationDoc();
  if (!conv || !conv.id) return "";
  const can = (conv.can || {}).react;
  const groups = reactionsHTML(conv.id, conv.reactions, can);
  if (!groups && !can) return "";
  return `<div class="desc-reactions">${can ? reactionPickerHTML(conv.id) : ""}${groups}</div>`;
}

// The metadata wraps item by item; a separator left at the end of a line is hidden.
const metaWrapObserver = new ResizeObserver((entries) => entries.forEach((entry) => markLineEnds(entry.target)));

function watchMetaWrapping(meta) {
  metaWrapObserver.disconnect();
  if (!meta) return;
  markLineEnds(meta);
  metaWrapObserver.observe(meta);
}

function markLineEnds(meta) {
  const items = [...meta.querySelectorAll(":scope > .item")];
  items.forEach((item, index) => {
    const next = items[index + 1];
    item.querySelector(":scope > .sep")?.classList.toggle("eol", !!next && next.offsetTop > item.offsetTop + 2);
  });
}

const STATE_LABELS = {
  open: "Open", draft: "Draft", merged: "Merged", closed: "Closed", trial: "Local trial", completed: "Closed",
  "not-planned": "Not planned",
};

function middleTruncate(text, max) {
  if (text.length <= max) return text;
  const head = Math.ceil((max - 1) * 0.6);
  return text.slice(0, head) + "…" + text.slice(text.length - (max - 1 - head));
}

// "branch → base" shows as two chips; clicking the branch copies its full name.
function branchHTML(item) {
  const base = item.text.slice(item.copy.length).replace(/^\s*→\s*/, "");
  return `<span class="branch" data-action="copy" data-copy="${escapeHTML(item.copy)}" title="${escapeHTML(item.copy)} — click to copy">` +
    `${escapeHTML(middleTruncate(item.copy, 48))}</span><span class="arrow">→</span><span class="branch base">${escapeHTML(base)}</span>`;
}

function metaItemHTML(item, hasNext) {
  const sep = hasNext ? `<span class="sep">·</span>` : "";
  if (item.copy && item.text.startsWith(item.copy)) return `<span class="item">${branchHTML(item)}${sep}</span>`;
  const classes = ["item", item.minor ? "shrink" : "", item.tone].filter(Boolean).join(" ");
  const avatar = item.avatar && safeURL(item.avatar) ? `<img class="h-avatar" src="${escapeHTML(item.avatar)}" alt="">` : "";
  const text = escapeHTML(item.text);
  const link = item.linkTitle && item.linkAction
    ? `<button class="link" data-action="${escapeHTML(item.linkAction)}">${escapeHTML(item.linkTitle)}</button>` : "";
  const content = item.url && safeURL(item.url) ? `<a class="text" href="${escapeHTML(item.url)}">${text}</a>` : `<span class="text">${text}</span>`;
  return `<span class="${classes}" title="${escapeHTML(item.text)}">${avatar}${content}${link}${sep}</span>`;
}

function copyText(element) {
  post({ type: "copy", text: element.dataset.copy });
  element.classList.add("copied");
  setTimeout(() => element.classList.remove("copied"), 900);
}

function startHeaderEdit() {
  state.editingHeader = true;
  renderHeader();
  requestAnimationFrame(() => document.getElementById("h-title-input").focus());
}

function saveHeaderEdit() {
  const title = document.getElementById("h-title-input").value.trim();
  const body = document.getElementById("h-body-input").value;
  if (!title) return;
  state.editingHeader = false;
  state.header = Object.assign({}, state.header, { title, body });
  renderHeader();
  post({ type: "saveHeader", title, body });
}

function cancelHeaderEdit() {
  state.editingHeader = false;
  renderHeader();
}
