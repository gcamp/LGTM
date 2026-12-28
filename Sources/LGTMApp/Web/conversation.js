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

function linkHTML(url, label, classes = "gh") {
  return url && safeURL(url) ? `<a class="${classes}" href="${escapeHTML(url)}" title="Open on GitHub">${label}</a>` : label;
}

// GitHub links each timestamp to the item it dates.
function timeLinkHTML(at, url) {
  return linkHTML(url, timeHTML(at), "gh time-link");
}

// `size` is true or "small" for 20px, "medium" for 24px, nothing for 40px.
function avatarHTML(actor, size) {
  const login = actor ? actor.login : "?";
  const classes = `avatar${size === true ? " small" : size ? " " + size : ""}${actor && actor.isBot ? " bot" : ""}`;
  const image = actor && actor.avatarURL && safeURL(actor.avatarURL) ? `<img src="${escapeHTML(actor.avatarURL)}" alt="">` : "";
  return `<span class="${classes}">${escapeHTML(login.slice(0, 1).toUpperCase())}${image}</span>`;
}

function actorHTML(actor) {
  if (!actor) return "<b>Someone</b>";
  return `<b class="login">${escapeHTML(actor.login)}</b>${actor.isBot ? ` <span class="Label">Bot</span>` : ""}`;
}

function isViewer(actor) {
  const conv = conversationDoc();
  return !!(actor && conv && actor.login === conv.viewer);
}

// The label GitHub puts on the right of the author's comments.
function roleLabelsHTML(actor) {
  const conv = conversationDoc();
  const author = conv && conv.author;
  return actor && author && author.login === actor.login && !actor.isBot ? `<span class="Label">Author</span>` : "";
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

function bodyHTML(id, body, bot, html) {
  const open = state.timelineOpen.has(id);
  return `<div class="md clamp" data-clamp="${escapeHTML(id)}" style="--clamp: ${bot ? 180 : 400}px"${open ? ` data-open="1"` : ""}>` +
    `${markdownHTML(body, html)}</div>`;
}

// GitHub's rendering when the fetch brought one, else the local renderer (previews, edits not yet refetched).
function markdownHTML(body, html) {
  return html ? cleanGitHubHTML(html) : renderMarkdown(githubMarkdown(body));
}

// Long bodies fold behind "Show more", measured again whenever their width or content changes.
const clampObservers = new WeakMap();

function clampBodies(root) {
  clampObservers.get(root)?.disconnect();
  const observer = new ResizeObserver((entries) => entries.forEach((entry) => clampBody(entry.target)));
  clampObservers.set(root, observer);
  for (const element of root.querySelectorAll(".clamp")) {
    clampBody(element);
    observer.observe(element);
  }
}

// Folds only when that hides at least a third of the body: hiding a line or two saves less than the button costs.
function clampBody(element) {
  const limit = parseInt(element.style.getPropertyValue("--clamp"), 10);
  const long = element.scrollHeight > limit * 1.5;
  const open = element.dataset.open === "1";
  element.classList.toggle("clamped", long && !open);
  const next = element.nextElementSibling;
  const button = next && next.matches("button.more") ? next : null;
  if (!long) return button?.remove();
  if (button) return;
  element.insertAdjacentHTML("afterend",
    `<button class="link more" data-action="timeline-toggle" data-id="${escapeHTML(element.dataset.clamp)}">` +
    `${octicon(open ? "fold" : "unfold")}${open ? "Show less" : "Show more"}</button>`);
}

function isUnseen(ms, actor) {
  const doc = state.timeline;
  if (state.shownEvent && state.shownEvent.at === ms) return true;
  return doc.seenBefore != null && ms > doc.seenBefore && !(actor && actor.login === doc.conversation.viewer);
}

function unseenHTML(ms, actor) {
  return isUnseen(ms, actor) ? `<span class="unseen" title="New since you last looked"></span>` : "";
}

// MARK: - The notification's event

// GitHub dates a notification up to 30 seconds after its event.
const EVENT_LAG = 60000;
const EVENT_CLOCK_SKEW = 10000;

// A comment's notification links to it; a review's only shares its time. Null when it is about the PR itself.
function matchEvent(conv, event) {
  const entries = [];
  for (const item of conv.items) {
    entries.push({ id: item.id, at: item.at, url: item.url });
    for (const thread of item.threads || []) {
      for (const comment of thread.comments) entries.push({ id: comment.id, at: comment.at, url: comment.url, thread });
    }
  }
  if (event.anchor) return entries.find((entry) => entry.url && entry.url.endsWith(event.anchor)) || null;
  // Commits pushed just before the PR opened aren't news; the PR is.
  const recent = entries.filter((entry) => entry.at > (conv.createdAt || 0) &&
    entry.at >= event.at - EVENT_LAG && entry.at <= event.at + EVENT_CLOCK_SKEW);
  return recent.reduce((latest, entry) => (latest && latest.at >= entry.at ? latest : entry), null);
}

function findEvent() {
  const conv = conversationDoc();
  const found = conv && state.event ? matchEvent(conv, state.event) : null;
  if (!found) return;
  state.event = null;
  state.shownEvent = found;
  state.holdsEvent = true;
  // A resolved thread is folded until opened.
  if (found.thread && found.thread.isResolved) state.timelineOpen.add(found.thread.id);
}

// Scrolls to the event's entry; one the list leaves out, as a merge, keeps the description in view.
function alignEvent() {
  if (!state.holdsEvent || state.view !== "conversation") return;
  const main = document.getElementById("main");
  let element = main.querySelector(`[data-entry="${CSS.escape(state.shownEvent.id)}"]`);
  if (!element) return;
  // A thread's first comment reads with its file and code.
  if (element.matches(".tc") && element.parentElement.querySelector(".tc") === element) element = element.closest(".thread");
  main.scrollTop += element.getBoundingClientRect().top - main.getBoundingClientRect().top - 12;
}

function releaseEvent() {
  state.event = null;
  state.holdsEvent = false;
}

// MARK: - Comments, as GitHub's Overview lists them: filters and sort, the composer, then the activity

// GitHub's Comments controls: the segment, the filter menu (empty authors = everyone) and the sort.
const commentView = { filter: "all", sort: "newest", resolved: true, outdated: true, bots: true, authors: new Set() };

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
  const conv = doc.conversation;
  const items = visibleItems(conv);
  const empty = { all: "No activity yet.", unresolved: "No unresolved conversations.", mine: "You haven’t commented yet." }[commentView.filter];
  const list = items.length ? items.map(timelineItemHTML).join("") : `<div class="tl-status">${empty}</div>`;
  const composer = `<div class="tl-actions">${discussionHTML(conv)}</div>`;
  const newest = commentView.sort === "newest";
  element.innerHTML = commentsHeadHTML(conv) + (newest ? composer : "") + `<div class="tl-list">${list}</div>` + (newest ? "" : composer);
  clampBodies(element);
  restoreFocus(focus);
}

function commentsHeadHTML(conv) {
  const unresolved = conv.unresolvedThreads || 0;
  const filters = [["all", "All", 0], ["unresolved", "Unresolved", unresolved], ["mine", "Mine", 0]].map(([key, title, count]) =>
    `<button class="${commentView.filter === key ? "on" : ""}" data-action="cm-filter" data-filter="${key}">${title}` +
    `${count ? `<span class="Counter">${count}</span>` : ""}</button>`).join("");
  const sorts = [["newest", "Newest first", "sort-desc"], ["oldest", "Oldest first", "sort-asc"]];
  const sortMenu = discussion.menu === "sort" ? `<div class="menu">${sorts.map(([key, title, icon]) =>
    `<button data-action="cm-sort" data-sort="${key}"><span class="menu-check">${commentView.sort === key ? octicon("check") : ""}</span>` +
    `${octicon(icon)}<span>${title}</span></button>`).join("")}</div>` : "";
  const sortIcon = commentView.sort === "newest" ? "sort-desc" : "sort-asc";
  const filtered = !commentView.resolved || !commentView.outdated || !commentView.bots || commentView.authors.size > 0;
  return `<div class="cm-head"><h2>Comments</h2><span class="spacer"></span><div class="cm-filters">${filters}</div>` +
    `<span class="menu-wrap"><button class="icon-btn${filtered ? " on" : ""}" data-action="menu" data-menu="filter" title="Filter">` +
    `${octicon("filter")}</button>${discussion.menu === "filter" ? filterMenuHTML(conv) : ""}</span>` +
    `<span class="menu-wrap"><button class="icon-btn" data-action="menu" data-menu="sort" title="Sort">${octicon(sortIcon)}</button>${sortMenu}</span></div>`;
}

function filterMenuHTML(conv) {
  const toggles = [["resolved", "Show resolved comments"], ["outdated", "Show outdated comments"], ["bots", "Show AI and bot comments"]]
    .map(([key, title]) => `<button data-action="cm-toggle" data-key="${key}">${menuCheckHTML(commentView[key])}<span>${title}</span></button>`).join("");
  const authors = commentAuthors(conv).map((actor) =>
    `<button data-action="cm-author" data-login="${escapeHTML(actor.login)}">${menuCheckHTML(commentView.authors.has(actor.login))}` +
    `${avatarHTML(actor, true)}<span>${escapeHTML(actor.login)}</span></button>`).join("");
  return `<div class="menu filter">${toggles}${authors ? `<div class="menu-title">Filter comments by author</div>${authors}` : ""}</div>`;
}

function menuCheckHTML(on) {
  return `<span class="menu-check">${on ? octicon("check") : ""}</span>`;
}

// Everyone who wrote a comment, review or thread reply, in order of appearance.
function commentAuthors(conv) {
  const seen = new Map();
  for (const item of conv.items) {
    if (isTalk(item) && item.actor && item.kind !== "threadComments") seen.set(item.actor.login, item.actor);
    for (const thread of item.threads || []) for (const comment of thread.comments) seen.set(comment.author.login, comment.author);
  }
  return [...seen.values()].sort((a, b) => a.login.localeCompare(b.login));
}

function isTalk(item) {
  return item.kind === "comment" || item.kind === "review" || item.kind === "threadComments";
}

// A PR's list holds only comments, reviews and commits, as on GitHub; an issue's keeps its events.
function visibleItems(conv) {
  let items = conv.isIssue ? conv.items : conv.items.filter((item) => isTalk(item) || item.kind === "commits");
  items = items.map((item) => item.threads && item.threads.length && !item.threads.every(threadShown)
    ? withThreads(item, item.threads.filter(threadShown), true) : item).filter(Boolean);
  if (!commentView.bots) items = items.filter((item) => !isTalk(item) || !item.actor || !item.actor.isBot);
  const who = commentView.filter === "mine" ? new Set([conv.viewer]) : commentView.authors;
  if (commentView.filter === "unresolved") {
    items = items.map((item) => withThreads(item, item.threads.filter((thread) => !thread.isResolved))).filter(Boolean);
  }
  if (who.size) {
    items = items.filter(isTalk).map((item) => item.actor && who.has(item.actor.login) && item.kind !== "threadComments" ? item
      : withThreads(item, item.threads.filter((thread) => thread.comments.some((c) => who.has(c.author.login))))).filter(Boolean);
  }
  return commentView.sort === "newest" ? items : [...items].reverse();
}

function threadShown(thread) {
  return (commentView.resolved || !thread.isResolved) && (commentView.outdated || !thread.isOutdated);
}

// The item cut down to these threads; keepText leaves a review's own text when only threads were filtered out.
function withThreads(item, threads, keepText = false) {
  if (keepText && (item.body || !threads.length && item.kind === "review")) return Object.assign({}, item, { threads });
  return threads.length ? Object.assign({}, item, { threads, body: "", reactions: [] }) : null;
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
    case "comment": return commentCardHTML(item, "commented", "");
    case "review": case "threadComments": return reviewHTML(item);
    case "commits": return commitsHTML(item);
    default: return eventHTML(item);
  }
}

// A comment or review: avatar, who, then what and when in small type; the body holds the text, reactions and threads.
function commentCardHTML(item, verb, tone, threads = "") {
  const own = item.kind !== "threadComments";
  const tools = own ? commentToolsHTML(item.id, commentKind(item.kind), item.can, item.pending, item.url) : "";
  const badge = item.kind === "review" ? VERDICT_BADGES[item.verdict] || "" : "";
  const head = activityHeadHTML(item.actor, badge, verb, item.at, item.pending ? null : item.url, tools, item.pending);
  let text = "";
  if (isEditing(item.id)) text = editFormHTML();
  else if (item.body) text = bodyHTML(item.id, item.body, item.actor && item.actor.isBot, item.bodyHTML) + (own ? reactionBarHTML(item) : "");
  else if (own && (item.reactions || []).length) text = reactionBarHTML(item);
  const body = text || threads ? `<div class="tl-body">${text}${threads ? `<div class="tl-threads">${threads}</div>` : ""}</div>` : "";
  const classes = ["tl-card", tone, item.pending ? "pending" : ""].filter(Boolean).join(" ");
  return `<div class="tl-item" data-entry="${escapeHTML(item.id)}"><div class="${classes}">${head}${body}</div></div>`;
}

// The header GitHub gives comments, reviews and thread replies alike.
function activityHeadHTML(actor, badge, verb, at, url, tools, pending) {
  const when = pending ? timeHTML(at) : timeLinkHTML(at, url);
  return `<div class="tl-head">${unseenHTML(at, actor)}<span class="av-wrap">${avatarHTML(actor, "medium")}${badge}</span>` +
    `<span class="who">${actorHTML(actor)} <span class="what">${verb ? verb + " " : ""}${when}</span></span>` +
    `<span class="spacer"></span>${roleLabelsHTML(actor)}${tools ? `<span class="tools">${tools}</span>` : ""}</div>`;
}

// The add-reaction button and the reactions so far, under a comment's body.
function reactionBarHTML(item) {
  const can = (item.can || {}).react && !item.pending;
  const groups = reactionsHTML(item.id, item.reactions, can);
  return groups || can ? `<div class="desc-reactions">${can ? reactionPickerHTML(item.id) : ""}${groups}</div>` : "";
}

// An event on the activity line: its icon, then who did what and when.
function eventRowHTML(icon, tone, item, text, trailing = "") {
  return `<div class="ti" data-entry="${escapeHTML(item.id)}"><span class="ti-icon${tone ? " " + tone : ""}">${octicon(icon)}</span>` +
    `<div class="ti-body">${unseenHTML(item.at, item.actor)}${item.actor ? avatarHTML(item.actor, true) : ""}${actorHTML(item.actor)} ` +
    `${text} ${timeLinkHTML(item.at, item.url)}${trailing}</div></div>`;
}

const REVIEW_VERBS = {
  APPROVED: ["check", "success", "approved"],
  APPROVAL_RECOMMENDED: ["check", "", "recommended approval"],
  CHANGES_REQUESTED: ["file-diff", "danger", "requested changes"],
  COMMENTED: ["eye", "", "reviewed"],
  DISMISSED: ["eye", "", "reviewed"],
};

// GitHub's badge on the reviewer's avatar: a check for an approval, the diff sign for requested changes.
const VERDICT_BADGES = {
  APPROVED: `<span class="av-badge success" title="Approved">${octicon("check", 12)}</span>`,
  APPROVAL_RECOMMENDED: `<span class="av-badge neutral" title="Approved without write access, so it doesn't count">${octicon("check", 12)}</span>`,
  CHANGES_REQUESTED: `<span class="av-badge danger" title="Requested changes">${octicon("file-diff", 12)}</span>`,
};

// Every review is a card, even a bare verdict; its border is green for an approval and red for requested changes.
function reviewHTML(item) {
  let [, tone, verb] = REVIEW_VERBS[item.verdict] || REVIEW_VERBS.COMMENTED;
  if (item.kind === "threadComments") {
    const count = item.threads.length;
    verb = `${item.threads.some((thread) => thread.replyTo) ? "replied on" : "commented on"} ${count === 1 ? "a thread" : `${count} threads`}`;
  }
  if (item.verdict === "DISMISSED") verb += ` <span class="Label">Dismissed</span>`;
  return commentCardHTML(item, verb, tone, item.threads.map(timelineThreadHTML).join(""));
}

function resolveThreadButton(resolved, action, id) {
  const label = resolved ? "Unresolve conversation" : "Resolve conversation";
  return `<button class="icon-btn resolve-thread${resolved ? " on" : ""}" data-action="${action}" data-id="${escapeHTML(id)}"
    title="${label}" aria-label="${label}">${octicon(resolved ? "check-circle-fill" : "check-circle")}</button>`;
}

// A review thread as the Overview draws it: a collapsible box with the file, the hunk, the comments and a reply bar.
function timelineThreadHTML(thread) {
  const collapsed = thread.isResolved !== state.timelineOpen.has(thread.id);
  const can = thread.can || {};
  const tags = (thread.isOutdated && !thread.isResolved ? `<span class="Label attention">Outdated</span>` : "") +
    (thread.isResolved ? `<span class="Label">Resolved</span>` : "");
  const line = thread.line != null ? `<span class="th-line">Line ${thread.line}</span>` : "";
  const show = state.diffless ? "" : `<button class="icon-btn" data-action="show-path" data-path="${escapeHTML(thread.path)}" ` +
    `title="Show in Changes">${octicon("file-symlink-file")}</button>`;
  const resolve = (thread.isResolved ? can.unresolve : can.resolve)
    ? resolveThreadButton(thread.isResolved, thread.isResolved ? "th-unresolve" : "th-resolve", thread.threadId) : "";
  const head = `<div class="th-head"><button class="icon-btn chevron" data-action="timeline-toggle" data-id="${escapeHTML(thread.id)}" ` +
    `title="${collapsed ? "Expand" : "Collapse"}">${octicon(collapsed ? "chevron-right" : "chevron-down")}</button>` +
    `<span class="th-file"><a class="th-loc" data-action="show-path" data-path="${escapeHTML(thread.path)}">${PHONE ? slashBreaksHTML(thread.path) : escapeHTML(thread.path)}</a>${line}</span>` +
    `${tags}<span class="spacer"></span>${show}${resolve}</div>`;
  const resolvedBy = thread.isResolved && thread.resolvedBy
    ? `<div class="th-resolved"><b>${escapeHTML(thread.resolvedBy)}</b> marked this conversation as resolved.</div>` : "";
  if (collapsed) return `<div class="thread collapsed${thread.isResolved ? " resolved" : ""}">${head}${resolvedBy}</div>`;
  const replyTo = thread.replyTo
    ? `<div class="th-replyto">${octicon("comment")} In reply to <b>${escapeHTML(thread.replyTo.author.login)}</b>: ` +
      `${escapeHTML(firstLine(thread.replyTo.body))}</div>` : "";
  const comments = thread.comments.map(threadCommentHTML).join("");
  return `<div class="thread${thread.isResolved ? " resolved" : ""}">${head}${hunkHTML(thread)}${replyTo}${comments}${resolvedBy}${threadFooterHTML(thread)}</div>`;
}

// The hunk's tail ends on the commented line, so new-side numbers count back from it; removed lines get none.
function hunkHTML(thread) {
  const span = thread.line != null && thread.startLine != null ? thread.line - thread.startLine + 1 : 1;
  const lines = thread.hunk.slice(-Math.max(1, span));
  if (!lines.length) return "";
  const lang = languageFor(thread.path);
  let next = thread.line;
  const labels = [];
  for (let i = lines.length - 1; i >= 0; i--) labels[i] = lines[i][0] === "-" || next == null ? "" : next--;
  return `<div class="hunk">${lines.map((line, i) => hunkLineHTML(line, lang, labels[i])).join("")}</div>`;
}

function hunkLineHTML(line, lang, number = "") {
  const kind = line[0] === "+" ? "add" : line[0] === "-" ? "del" : "ctx";
  return `<div class="${kind}"><span class="ln">${number}</span><span class="code"><span class="sign">${escapeHTML(line[0] || " ")}</span>` +
    `${highlight(line.slice(1), lang)}</span></div>`;
}

function threadCommentHTML(comment) {
  const pending = comment.id.startsWith("pending-");
  const tools = commentToolsHTML(comment.id, "PullRequestReviewComment", comment.can, pending, comment.url);
  const head = activityHeadHTML(comment.author, "", "", comment.at, pending ? null : comment.url, tools, pending);
  const body = isEditing(comment.id) ? editFormHTML()
    : bodyHTML(comment.id, comment.body, comment.author.isBot, comment.bodyHTML) + reactionBarHTML(Object.assign({ pending }, comment));
  return `<div class="tc${pending ? " pending" : ""}" data-entry="${escapeHTML(comment.id)}">${head}<div class="tc-body">${body}</div></div>`;
}

function firstLine(text) {
  const line = githubMarkdown(text).split("\n").find((l) => l.trim()) || "";
  return line.replace(/^[#>*\-\s]+/, "").slice(0, 200);
}

const COMMITS_SHOWN = 5;

// One row per commit on the activity line: who, the headline, its short sha with a copy button, and when.
function commitsHTML(item) {
  const count = item.commits.length;
  const open = state.timelineOpen.has(item.id);
  const ordered = commentView.sort === "newest" ? item.commits : [...item.commits].reverse();
  const shown = open ? ordered : ordered.slice(0, COMMITS_SHOWN);
  const rows = shown.map((commit) => {
    const link = commit.url && safeURL(commit.url);
    const headline = link ? `<a class="commit-msg" href="${escapeHTML(commit.url)}" title="${escapeHTML(commit.headline)}">${escapeHTML(commit.headline)}</a>`
      : `<span class="commit-msg">${escapeHTML(commit.headline)}</span>`;
    const copy = `<button class="icon-btn" data-action="copy" data-copy="${escapeHTML(commit.oid)}" title="Copy the commit's sha">${octicon("copy")}</button>`;
    return `<div class="ti commit"><span class="ti-icon">${octicon("git-commit")}</span><div class="ti-body">` +
      `${unseenHTML(commit.at, item.actor)}${item.actor ? avatarHTML(item.actor, true) : ""}${headline}` +
      `<span class="commit-at">· ${timeHTML(commit.at)}</span><span class="spacer"></span><span class="sha">${escapeHTML(commit.oid)}</span>${copy}</div></div>`;
  }).join("");
  const more = count > COMMITS_SHOWN
    ? `<div class="ti commit"><span class="ti-icon"></span><div class="ti-body"><button class="link" data-action="timeline-toggle" ` +
      `data-id="${escapeHTML(item.id)}">${open ? "Show fewer commits" : `Show ${count - COMMITS_SHOWN} more commits`}</button></div></div>` : "";
  return `<div class="tl-group commits" data-entry="${escapeHTML(item.id)}">${rows}${more}</div>`;
}

function eventHTML(item) {
  const detail = escapeHTML(item.detail || "");
  const conv = conversationDoc();
  const noun = conv && conv.isIssue ? "issue" : "pull request";
  let text = "", icon = "dot-fill", tone = "";
  switch (item.kind) {
    case "reviewRequested": text = `requested a review from <b>${detail}</b>`; icon = "eye"; break;
    case "readyForReview": text = `marked this ${noun} as ready for review`; icon = "eye"; break;
    case "convertedToDraft": text = `marked this ${noun} as draft`; icon = "git-pull-request-draft"; break;
    case "merged": {
      const into = conv && conv.baseRef ? ` into <span class="branch base">${escapeHTML(conv.baseRef)}</span>` : "";
      text = `merged ${detail ? `commit <code>${detail}</code>` : "this"}${into}`; icon = "git-merge"; tone = "done";
      break;
    }
    case "closed":
      // An issue's closing carries its reason: done reads as completed, otherwise as not planned.
      if (item.detail === "COMPLETED") { text = "closed this as completed"; icon = "issue-closed"; tone = "done"; }
      else if (item.detail === "NOT_PLANNED") { text = "closed this as not planned"; icon = "skip"; tone = "neutral"; }
      else { text = `closed this ${noun}`; icon = conv && conv.isIssue ? "issue-closed" : "git-pull-request-closed"; tone = "danger"; }
      break;
    case "reopened": text = `reopened this ${noun}`; icon = conv && conv.isIssue ? "issue-reopened" : "git-pull-request"; tone = "success"; break;
    case "forcePushed": text = `force-pushed the branch <code>${detail}</code>`; icon = "repo-push"; break;
    case "labeled": text = `added the ${labelChipHTML(item.detail || "", item.color)} label`; icon = "tag"; break;
    default: return "";
  }
  return eventRowHTML(icon, tone, item, text);
}

// GitHub's label: its color behind black or white text, whichever reads; dark mode tints it instead.
function labelChipHTML(name, color) {
  const hex = (color || "888888").replace(/[^0-9a-f]/gi, "").padEnd(6, "8").slice(0, 6);
  const [r, g, b] = [0, 2, 4].map((at) => parseInt(hex.slice(at, at + 2), 16));
  const light = (r * 0.2126 + g * 0.7152 + b * 0.0722) / 255 > 0.453;
  return `<span class="label-chip${light ? " light" : ""}" style="--chip: #${hex}">${escapeHTML(name)}</span>`;
}

// MARK: - Header

const STATE_ICONS = {
  open: "git-pull-request", draft: "git-pull-request-draft", merged: "git-merge", closed: "git-pull-request-closed",
  completed: "issue-closed", "not-planned": "skip", trial: "git-branch",
};

function stateIcon(name) {
  const conv = conversationDoc();
  if (conv && conv.isIssue && name === "open") return "issue-opened";
  return STATE_ICONS[name] || "git-pull-request";
}

function renderHeader() {
  const element = document.getElementById("pr-header");
  const header = state.header;
  if (!header) { element.innerHTML = ""; return; }
  element.classList.toggle("no-conversation", header.hasConversation === false);
  if (state.editingHeader) {
    element.innerHTML = `<input id="h-title-input" value="${escapeHTML(header.title)}" placeholder="Title">
      <textarea id="h-body-input" placeholder="Description (Markdown)">${escapeHTML(header.body)}</textarea>
      ${header.editNote ? `<div class="h-note">${escapeHTML(header.editNote)}</div>` : ""}
      <div class="actions"><button data-action="cancel-header">Cancel</button>
        <button class="primary" data-action="save-header">Save</button></div>`;
    return;
  }
  // GitHub leads with the author and the branches; the rest follows in Swift's order.
  const meta = [...header.meta.filter((item) => item.avatar), ...header.meta.filter((item) => item.copy),
    ...header.meta.filter((item) => !item.avatar && !item.copy)];
  const items = meta.map((item, index) => metaItemHTML(item, index < meta.length - 1)).join("");
  const edit = header.editable === false ? ""
    : `<button class="icon-btn h-edit" data-action="edit-header" title="Edit the title and description">${octicon("pencil")}</button>`;
  element.innerHTML = `<h1 class="h-title">${escapeHTML(header.title)}${numberHTML(header)}${edit}</h1>
    <div class="h-meta">${statePillHTML(header)}${stackPillHTML()}${items}</div>${readinessHTML()}${notesHTML(header)}${descriptionHTML(header)}`;
  clampBodies(element);
  watchMetaWrapping(element.querySelector(".h-meta"));
}

// "#123" after the title, as GitHub shows it, linking to the PR.
function numberHTML(header) {
  if (!header.number) return "";
  const text = escapeHTML(header.number);
  return header.numberURL && safeURL(header.numberURL)
    ? ` <a class="h-number" href="${escapeHTML(header.numberURL)}" title="Open on GitHub">${text}</a>` : ` <span class="h-number">${text}</span>`;
}

// The state pill; on an open PR the viewer can change, it opens GitHub's menu for draft and ready.
function statePillHTML(header) {
  if (!header.state) return "";
  const label = `${octicon(stateIcon(header.state))}${escapeHTML(STATE_LABELS[header.state] || header.state)}`;
  const conv = conversationDoc();
  const can = conv && !conv.isIssue && conv.state === "OPEN" && (conv.can || {}).update;
  if (!can) return `<span class="State ${escapeHTML(header.state)}">${label}</span>`;
  const menu = discussion.menu === "state" ? `<div class="menu">${conv.isDraft
    ? `<button data-action="pr-ready">${octicon("eye")}<span>Ready for review</span></button>`
    : `<button data-action="pr-draft">${octicon("git-pull-request-draft")}<span>Convert to draft</span></button>`}</div>` : "";
  return `<span class="menu-wrap state-wrap"><button class="State ${escapeHTML(header.state)}" data-action="menu" data-menu="state">` +
    `${label}${octicon("triangle-down")}</button>${menu}</span>`;
}

// Where the review sits in its stack, "2/3", opening the stack's reviews top first over its base, as GitHub shows it.
// Swift sends the stack when trials are in it; GitHub's comes with the conversation.
function stackPillHTML() {
  const local = state.header && state.header.stack;
  if (local) return stackMenuHTML(local.title, local.label, local.entries.map(localStackEntryHTML), local.base);
  const conv = conversationDoc();
  const stack = conv && !conv.isIssue && conv.stack;
  const index = stack ? stack.entries.findIndex((entry) => entry.url === conv.url) : -1;
  if (index < 0) return "";
  return stackMenuHTML(`Stack #${stack.number}`, `${index + 1}/${stack.entries.length}`,
    stack.entries.map((entry) => stackEntryHTML(entry, entry.url === conv.url)), stack.base);
}

// `entries` bottom first.
function stackMenuHTML(title, label, entries, base) {
  const menu = discussion.menu === "stack"
    ? `<div class="menu stack-menu"><div class="stack-title">${escapeHTML(title)}</div>${[...entries].reverse().join("")}` +
      `<div class="stack-base">${octicon("git-branch")}<span class="branch base">${escapeHTML(base)}</span></div></div>`
    : "";
  return `<span class="menu-wrap stack-wrap"><button class="stack-pill" data-action="menu" data-menu="stack" title="${escapeHTML(title)}">` +
    `${octicon("stack")}${escapeHTML(label)}${octicon("triangle-down")}</button>${menu}</span>`;
}

function localStackEntryHTML(entry) {
  const open = entry.key ? `data-action="open-review" data-key="${escapeHTML(entry.key)}"`
    : `data-action="open-pr" data-url="${escapeHTML(entry.url || "")}"`;
  return `<button class="${entry.isCurrent ? "current" : ""}" ${open}>` +
    `${octicon(STATE_ICONS[entry.state] || "git-pull-request", 16, "pr-" + entry.state)}<span><b>${escapeHTML(entry.title)}</b>` +
    `<span>${escapeHTML(entry.subtitle)}</span></span></button>`;
}

function stackEntryHTML(entry, current) {
  const state = entry.state === "MERGED" ? "merged" : entry.state === "CLOSED" ? "closed" : entry.isDraft ? "draft" : "open";
  return `<button class="${current ? "current" : ""}" data-action="open-pr" data-url="${escapeHTML(entry.url)}">` +
    `${octicon(STATE_ICONS[state], 16, "pr-" + state)}<span><b>${escapeHTML(entry.title)}</b>` +
    `<span>#${entry.number} · ${escapeHTML(entry.headRef)}</span></span></button>`;
}

// Claude's notes for the user, which never leave LGTM.
function notesHTML(header) {
  if (!header.notes || !header.notes.trim()) return "";
  return `<div class="h-desc h-private"><div class="tl-card"><div class="tl-head"><span class="who"><b>Private notes</b>` +
    `<span class="what"> Never published</span></span></div><div class="tl-body"><div class="md">${markdownHTML(header.notes)}</div></div></div></div>`;
}

// The description, as the Overview shows it: a card headed by who created it.
function descriptionHTML(header) {
  const descId = "desc-" + header.key;
  const body = header.body.trim()
    ? `<div class="md clamp" data-clamp="${escapeHTML(descId)}" style="--clamp: 420px"${state.timelineOpen.has(descId) ? ` data-open="1"` : ""}>` +
      `${markdownHTML(header.body, descriptionSource(header))}</div>`
    : `<div class="h-empty">No description provided.</div>`;
  const conv = conversationDoc();
  const author = conv && conv.author;
  const when = conv && conv.createdAt ? ` ${timeHTML(conv.createdAt)}` : "";
  const who = author ? `<span class="who"><span class="what">Created by</span> ${actorHTML(author)}<span class="what">${when}</span></span>`
    : `<span class="who"><b>Description</b></span>`;
  const edit = header.editable === false ? ""
    : `<button class="icon-btn" data-action="edit-header" title="Edit the title and description">${octicon("pencil")}</button>`;
  const head = `<div class="tl-head">${who}<span class="spacer"></span>${roleLabelsHTML(author)}${edit}</div>`;
  return `<div class="h-desc"><div class="tl-card">${head}<div class="tl-body">${body}${descriptionReactionsHTML()}</div></div></div>`;
}

// GitHub's rendering of the description, unless the header shows a body it didn't render.
function descriptionSource(header) {
  const conv = conversationDoc();
  return conv && conv.bodyHTML && conv.body.trim() === header.body.trim() ? conv.bodyHTML : null;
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

// "branch → base" shows as GitHub does, base ← branch; the copy button copies the branch's full name.
function branchHTML(item) {
  const base = item.text.slice(item.copy.length).replace(/^\s*→\s*/, "");
  return `<span class="branch base">${escapeHTML(base)}</span><span class="arrow">${octicon("arrow-left")}</span>` +
    `<span class="branch" title="${escapeHTML(item.copy)}">${escapeHTML(middleTruncate(item.copy, 48))}</span>` +
    `<button class="icon-btn copy" data-action="copy" data-copy="${escapeHTML(item.copy)}" title="Copy the branch name">${octicon("copy")}</button>`;
}

function metaItemHTML(item, hasNext) {
  const sep = hasNext ? `<span class="sep">·</span>` : "";
  if (item.copy && item.text.startsWith(item.copy)) return `<span class="item">${branchHTML(item)}${sep}</span>`;
  const classes = ["item", item.minor ? "shrink" : "", item.tone].filter(Boolean).join(" ");
  const avatar = item.avatar && safeURL(item.avatar) ? `<img class="h-avatar" src="${escapeHTML(item.avatar)}" alt="">` : "";
  const text = item.avatar ? `<b>${escapeHTML(item.text)}</b>` : escapeHTML(item.text);
  const link = item.linkTitle && item.linkAction
    ? `<button class="link" data-action="${escapeHTML(item.linkAction)}">${escapeHTML(item.linkTitle)}</button>` : "";
  const content = item.parts
    ? `<span class="text">${item.parts.map((part) => part.url && safeURL(part.url)
      ? `<a href="${escapeHTML(part.url)}">${escapeHTML(part.text)}</a>` : escapeHTML(part.text)).join("")}</span>`
    : item.url && safeURL(item.url) ? `<a class="text" href="${escapeHTML(item.url)}">${text}</a>` : `<span class="text">${text}</span>`;
  return `<span class="${classes}" title="${escapeHTML(item.hover || item.text)}">${avatar}${content}${link}${sep}</span>`;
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
