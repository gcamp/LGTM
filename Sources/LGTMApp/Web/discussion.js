"use strict";

// Acting on the GitHub conversation: the composer, the PR's status box, replies, resolving, editing, reactions.
// Each control shows only when GitHub's `viewerCan*` fields allow it; Swift checks again before running anything.

const discussion = {
  composer: "",               // the new comment's text
  mode: "comment",            // or "review", for a PR the viewer didn't open
  verdict: "COMMENT",         // the review's event
  preview: false,
  replies: {},                // thread part id → reply text, present while the reply box is open
  editing: null,              // { id, kind, text } of the comment being edited
  menu: null,                 // the open dropdown: "close", "c:<id>" or "rx:<id>"
  sending: {},                // token → what to restore if GitHub refuses, and the key it was sent from
  nextToken: 0,
};

const REACTIONS = {
  THUMBS_UP: "👍", THUMBS_DOWN: "👎", LAUGH: "😄", HOORAY: "🎉", CONFUSED: "😕", HEART: "❤️", ROCKET: "🚀", EYES: "👀",
};

function conversationDoc() {
  return state.timeline && state.timeline.conversation;
}

function sendRequest(request, restore) {
  const token = "t" + ++discussion.nextToken;
  discussion.sending[token] = restore ? Object.assign({ key: state.key }, restore) : null;
  post({ type: "conversation", request: Object.assign({ token }, request) });
}

// Swift's answer: a refusal puts the text back where the user wrote it, if that thread is still shown.
function actionDone(result) {
  const restore = discussion.sending[result.token];
  delete discussion.sending[result.token];
  if (result.ok || !restore || restore.key !== state.key) return;
  if (restore.composer != null) discussion.composer = restore.composer;
  if (restore.reply) discussion.replies[restore.reply.id] = restore.reply.text;
  if (restore.editing) discussion.editing = restore.editing;
  renderTimeline();
  saveDraftsSoon();
}

// MARK: - Readiness summary, at the top of the Overview

const readiness = { panel: null };   // the expanded cell: "checks" or "approvals"

function discussionHTML(conv) {
  return composerHTML(conv);
}

// GitHub's compact merge box: what blocks the merge and the next action, over checks, comments and approvals.
function readinessHTML() {
  const conv = conversationDoc();
  if (!conv || conv.isIssue) return "";
  if (conv.state !== "OPEN") return endedHTML(conv);
  const can = conv.can || {};
  const [tone, icon, title, detail] = readinessStatus(conv);
  const requested = (conv.reviewers || []).some((r) => r.verdict === "REQUESTED" && r.reviewer.login === conv.viewer);
  let buttons = "";
  if (conv.isDraft && can.update) buttons += `<button data-action="pr-ready">Ready for review</button>`;
  if (requested && can.review) buttons += `<button data-action="rd-review">Start your review</button>`;
  if (can.merge && !conv.isDraft) {
    buttons += `<button class="${tone === "success" ? "primary" : ""}" data-action="pr-merge" title="Merge with the repo’s method (⇧⌘M)">Merge pull request…</button>`;
  }
  const panel = readiness.panel === "checks" ? checksPanelHTML(conv) : readiness.panel === "approvals" ? approvalsPanelHTML(conv) : "";
  return `<div class="readiness"><div class="rd-top"><span class="rd-icon ${tone}"><span>${octicon(icon)}</span></span>` +
    `<div class="rd-text"><b>${title}</b>${detail ? `<span>${detail}</span>` : ""}</div><div class="rd-actions">${buttons}</div></div>` +
    `<div class="rd-cells">${checksCellHTML(conv)}${commentsCellHTML(conv)}${approvalsCellHTML(conv)}</div>${panel}</div>`;
}

function checkCounts(conv) {
  const counts = { failed: 0, pending: 0, passed: 0, skipped: 0 };
  for (const check of conv.checks || []) counts[check.state]++;
  return counts;
}

// Failed optional checks don't block a mergeable PR, so the merge state is read before the checks.
// What ended the PR: "Merged, gcamp merged in abc1234 5 days ago." or its closing.
function endedHTML(conv) {
  const merged = conv.state === "MERGED";
  const event = conv.items.find((item) => item.kind === (merged ? "merged" : "closed"));
  const actor = event && event.actor ? `<b>${escapeHTML(event.actor.login)}</b> ` : "";
  const when = event ? ` ${timeLinkHTML(event.at, event.url)}.` : "";
  const detail = merged
    ? `${actor}merged${event && event.detail ? ` in <code>${escapeHTML(event.detail)}</code>` : ""}${when}`
    : `${actor}closed this pull request${when}`;
  return `<div class="readiness"><div class="rd-top"><span class="rd-icon ${merged ? "done" : "danger"}"><span>` +
    `${octicon(merged ? "git-merge" : "git-pull-request-closed")}</span></span>` +
    `<div class="rd-text"><b>${merged ? "Merged" : "Closed"}</b><span>${detail}</span></div></div></div>`;
}

function readinessStatus(conv) {
  const checks = checkCounts(conv);
  // A reviewer sees their own part first, as on GitHub.
  if (!conv.viewerDidAuthor && !conv.isDraft) {
    const mine = (conv.reviewers || []).find((r) => r.reviewer.login === conv.viewer);
    if (mine && mine.verdict === "REQUESTED") return ["attention", "clock", "Review requested", "Your review has been requested."];
    if (mine && mine.verdict !== "DISMISSED") return ["success", "check", "Review submitted", "You’re all set, thanks for your time!"];
  }
  if (conv.isDraft) return ["neutral", "git-pull-request-draft", "Draft", "This pull request is still a work in progress and can’t be merged."];
  if (conv.mergeable === "CONFLICTING") return ["danger", "x", "Conflicts must be resolved", "This branch has conflicts with the base branch."];
  if (conv.mergeStateStatus === "CLEAN" || conv.mergeStateStatus === "HAS_HOOKS") return ["success", "check", "Ready to merge", "No action needed."];
  if (conv.mergeStateStatus === "UNSTABLE") return ["success", "check", "Ready to merge", "Some optional checks failed, but nothing blocks merging."];
  if (conv.reviewDecision === "CHANGES_REQUESTED") return ["danger", "x", "Changes requested", "Address the requested changes before merging."];
  if (checks.failed) return ["danger", "x", "Checks failing", `${plural(checks.failed, "check")} failed.`];
  if (conv.mergeStateStatus === "BEHIND") return ["attention", "clock", "Required to update", "Update your branch with the base branch before merging."];
  if (conv.reviewDecision === "REVIEW_REQUIRED") return ["attention", "clock", "Approval required", "Request an approving review before this can merge."];
  if (checks.pending) return ["attention", "clock", "Checks in progress", `${plural(checks.pending, "check")} haven’t finished yet.`];
  if (conv.mergeStateStatus === "BLOCKED") return ["danger", "x", "Merging is blocked", "Required checks or reviews are missing."];
  return ["neutral", "clock", "Checking mergeability…", ""];
}

function cellHTML(key, action, title, detail, segments, trailing) {
  const shown = segments.filter(([count]) => count > 0);
  const bar = shown.length ? shown.map(([count, tone]) => `<span class="${tone}" style="flex: ${count}"></span>`).join("") : `<span style="flex: 1"></span>`;
  return `<button class="rd-cell${readiness.panel === key ? " on" : ""}" data-action="${action}" data-panel="${key}">` +
    `<span class="rd-label"><b>${title}</b>${detail ? `<span>${detail}</span>` : ""}<span class="spacer"></span>${octicon(trailing, 14)}</span>` +
    `<span class="rd-bar">${bar}</span></button>`;
}

function checksCellHTML(conv) {
  const c = checkCounts(conv);
  const detail = c.failed ? `${c.failed} failing` : c.pending ? `${c.pending} in progress` : (conv.checks || []).length ? "" : "None";
  return cellHTML("checks", "rd-toggle", "Checks", detail,
    [[c.passed, "success"], [c.failed, "danger"], [c.pending, "attention"], [c.skipped, "neutral"]],
    readiness.panel === "checks" ? "chevron-down" : "chevron-right");
}

function commentsCellHTML(conv) {
  const threads = new Set(conv.items.flatMap((item) => item.threads.map((thread) => thread.threadId)));
  const unresolved = conv.unresolvedThreads || 0;
  const resolved = Math.max(threads.size - unresolved, 0);
  const detail = unresolved ? `${unresolved} unresolved` : "";
  return cellHTML("comments", "rd-comments", "Comments", detail, [[resolved, "success"], [unresolved, "neutral"]], "chevron-right");
}

function verdictCount(conv, verdict) {
  return (conv.reviewers || []).filter((r) => r.verdict === verdict).length;
}

function approvalsCellHTML(conv) {
  const [approved, changes, requested] = ["APPROVED", "CHANGES_REQUESTED", "REQUESTED"].map((verdict) => verdictCount(conv, verdict));
  const required = conv.reviewDecision === "REVIEW_REQUIRED";
  const stillRequired = required && !requested ? 1 : 0;
  const detail = changes ? `${changes} requested changes` : requested ? `${requested} pending` : stillRequired ? "1 still required" : "";
  return cellHTML("approvals", "rd-toggle", "Approvals", detail,
    [[approved, "success"], [changes, "danger"], [requested, "neutral"], [stillRequired, "attention"]],
    readiness.panel === "approvals" ? "chevron-down" : "chevron-right");
}

const CHECK_ICONS = { failed: ["x-circle-fill", "danger"], pending: ["dot-fill", "attention"], passed: ["check-circle-fill", "success"], skipped: ["skip", "neutral"] };

function checksPanelHTML(conv) {
  const rows = (conv.checks || []).map((check) => {
    const [icon, tone] = CHECK_ICONS[check.state] || CHECK_ICONS.pending;
    const link = check.url && safeURL(check.url) ? `<a class="gh" href="${escapeHTML(check.url)}">Details</a>` : "";
    return `<div class="rd-row"><span class="rd-glyph ${tone}">${octicon(icon)}</span><span class="name" title="${escapeHTML(check.name)}">` +
      `${escapeHTML(check.name)}</span>${link}</div>`;
  }).join("");
  return `<div class="rd-panel">${rows || `<div class="rd-empty">No checks ran on this pull request.</div>`}</div>`;
}

const VERDICT_ROWS = {
  REQUESTED: ["dot-fill", "attention", "Awaiting review"], APPROVED: ["check", "success", "Approved"],
  CHANGES_REQUESTED: ["file-diff", "danger", "Requested changes"], COMMENTED: ["comment", "neutral", "Commented"],
  DISMISSED: ["x", "neutral", "Dismissed"],
};

function approvalsPanelHTML(conv) {
  const rows = (conv.reviewers || []).map(({ reviewer, verdict }) => {
    const [icon, tone, text] = VERDICT_ROWS[verdict] || VERDICT_ROWS.COMMENTED;
    return `<div class="rd-row">${avatarHTML(reviewer, true)}<span class="name">${actorHTML(reviewer)}</span>` +
      `<span class="rd-verdict ${tone}">${octicon(icon)}${text}</span></div>`;
  }).join("");
  return `<div class="rd-panel">${rows || `<div class="rd-empty">No reviewers yet.</div>`}</div>`;
}

// The Comments cell jumps to the unresolved conversations.
function showUnresolved() {
  commentView.filter = "unresolved";
  renderTimeline();
  scrollToComments();
}

function scrollToComments() {
  const head = document.querySelector(".cm-head");
  if (head) document.getElementById("main").scrollTop += head.getBoundingClientRect().top - 12;
}

// MARK: - Composer

function composerHTML(conv) {
  const can = conv.can || {};
  const noun = conv.isIssue ? "issue" : "pull request";
  const reviewing = discussion.mode === "review" && can.review && conv.state === "OPEN";
  const text = discussion.composer;
  const hasText = text.trim().length > 0;
  if (!can.comment && !can.close && !can.reopen) return "";
  const tabs = `<button class="tab${discussion.preview ? "" : " on"}" data-action="cmp-write">Write</button>` +
    `<button class="tab${discussion.preview ? " on" : ""}" data-action="cmp-preview">Preview</button>`;
  const modes = can.review && conv.state === "OPEN"
    ? `<div class="seg"><button class="${reviewing ? "" : "on"}" data-action="cmp-mode" data-mode="comment">Comment</button>` +
      `<button class="${reviewing ? "on" : ""}" data-action="cmp-mode" data-mode="review">Review</button></div>` : "";
  let body;
  if (!can.comment) {
    body = `<div class="cmp-locked">This conversation is locked; only collaborators can comment.</div>`;
  } else if (discussion.preview) {
    body = `<div class="cmp-preview md">${hasText ? previewHTML(text) : `<span class="h-empty">Nothing to preview</span>`}</div>`;
  } else {
    const placeholder = reviewing ? "Leave a review comment" : "Leave a comment";
    body = `<textarea id="cmp-text" class="cmp-text" placeholder="${placeholder}">${escapeHTML(text)}</textarea>`;
  }
  const verdicts = reviewing ? verdictsHTML() : "";
  const hint = can.comment ? attachButtonHTML("cmp-text") + `<span class="spacer"></span>` +
    `<span class="cmp-hint">${octicon("markdown")}Markdown is supported · ⌘↩ to ${reviewing ? "submit" : "comment"}</span>` : "";
  const primary = !can.comment ? "" : reviewing
    ? `<button class="primary" data-action="cmp-review"${hasText || discussion.verdict === "APPROVE" ? "" : " disabled"}>Submit review</button>`
    : `<button class="primary" data-action="cmp-comment"${hasText ? "" : " disabled"}>Comment</button>`;
  const state = reviewing ? "" : stateButtonHTML(conv, noun, hasText);
  const head = `<div class="cmp-head"><div class="tabs">${tabs}</div>${modes}</div>`;
  return `<div class="tl-item composer"><div class="tl-card">${can.comment ? head : ""}<div class="cmp-body">${body}</div>${verdicts}` +
    `${hint ? `<div class="cmp-hint-row">${hint}</div>` : ""}</div><div class="cmp-foot"><span class="spacer"></span>${state}${primary}</div></div>`;
}

function viewerActor(conv) {
  return { login: conv.viewer || "?", isBot: false, avatarURL: conv.viewerAvatarURL };
}

function verdictsHTML() {
  const options = [
    ["COMMENT", "Comment", "Submit general feedback without explicit approval."],
    ["APPROVE", "Approve", "Give your approval to merge these changes."],
    ["REQUEST_CHANGES", "Request changes", "Submit feedback that must be addressed before merging."],
  ];
  return `<div class="cmp-verdicts">${options.map(([value, title, detail]) =>
    `<label class="verdict-option${value === discussion.verdict ? " on" : ""}"><input type="radio" name="verdict" value="${value}"` +
    `${value === discussion.verdict ? " checked" : ""} data-action="cmp-verdict"><span><b>${title}</b><span>${detail}</span></span></label>`).join("")}</div>`;
}

// GitHub's state button: the reason menu for an issue, "with comment" once something is typed.
function stateButtonHTML(conv, noun, hasText) {
  const can = conv.can || {};
  if (conv.state === "OPEN" && can.close) {
    const label = hasText && can.comment ? "Close with comment" : `Close ${noun}`;
    if (!conv.isIssue) return `<button class="state-btn" data-action="cmp-close">${octicon(conv.isIssue ? "issue-closed" : "git-pull-request-closed", 16, "closed")}${label}</button>`;
    const open = discussion.menu === "close";
    const menu = open ? `<div class="menu up">` +
      `<button data-action="cmp-close" data-reason="COMPLETED">${octicon("issue-closed", 16, "completed")}<span><b>Close as completed</b>` +
      `<span>Done, closed, fixed, resolved</span></span></button>` +
      `<button data-action="cmp-close" data-reason="NOT_PLANNED">${octicon("skip", 16, "not-planned")}<span><b>Close as not planned</b>` +
      `<span>Won't fix, can't repro, duplicate, stale</span></span></button></div>` : "";
    return `<span class="split menu-wrap"><button class="state-btn" data-action="cmp-close" data-reason="COMPLETED">` +
      `${octicon("issue-closed", 16, "completed")}${label}</button><button class="state-btn caret" data-action="menu" data-menu="close" ` +
      `title="Choose a reason">${octicon("triangle-down")}</button>${menu}</span>`;
  }
  if (conv.state === "CLOSED" && can.reopen) {
    const label = hasText && can.comment ? "Reopen with comment" : `Reopen ${noun}`;
    return `<button class="state-btn" data-action="cmp-reopen">${octicon(conv.isIssue ? "issue-reopened" : "git-pull-request", 16, "reopen")}${label}</button>`;
  }
  return "";
}

// MARK: - Comments: their menu, edit form and reactions

function commentKind(kind) {
  return { comment: "IssueComment", review: "PullRequestReview", thread: "PullRequestReviewComment" }[kind];
}

// The header's "⋯" menu: copy the link, quote, then Edit and Delete when GitHub allows them. Reactions sit under the body.
function commentToolsHTML(id, kind, can, pending, url) {
  if (pending) return `<span class="sending">Sending…</span>`;
  can = can || {};
  const items = (url ? `<button data-action="copy" data-copy="${escapeHTML(url)}">${octicon("link-external")}<span>Copy link</span></button>` : "") +
    (quoteTarget(id) ? `<button data-action="c-quote" data-id="${escapeHTML(id)}">${octicon("quote")}<span>Quote reply</span></button>` : "") +
    (can.update ? `<button data-action="c-edit" data-id="${escapeHTML(id)}" data-kind="${kind}">${octicon("pencil")}<span>Edit</span></button>` : "") +
    (can.delete ? `<button class="danger" data-action="c-delete" data-id="${escapeHTML(id)}" data-kind="${kind}">${octicon("x")}<span>Delete</span></button>` : "");
  const menuId = "c:" + id;
  return items ? `<span class="menu-wrap"><button class="icon-btn" data-action="menu" data-menu="${escapeHTML(menuId)}" ` +
    `title="More">${octicon("kebab-horizontal")}</button>${discussion.menu === menuId ? `<div class="menu">${items}</div>` : ""}</span>` : "";
}

function reactionPickerHTML(id) {
  const menuId = "rx:" + id;
  const palette = discussion.menu === menuId
    ? `<div class="menu palette">${Object.entries(REACTIONS).map(([content, emoji]) =>
      `<button data-action="react" data-id="${escapeHTML(id)}" data-content="${content}" title="${content.toLowerCase().replace("_", " ")}">${emoji}</button>`).join("")}</div>` : "";
  return `<span class="menu-wrap"><button class="icon-btn" data-action="menu" data-menu="${escapeHTML(menuId)}" title="Add a reaction">` +
    `${octicon("smiley")}</button>${palette}</span>`;
}

// "You, alice and 2 others reacted with 👍", from the first few reactors GitHub sent and the total count.
function reactorsTitle(group, emoji) {
  const others = (group.reactors || []).filter((login) => !isViewer({ login }));
  const names = (group.viewerHasReacted ? ["You"] : []).concat(others);
  const rest = group.count - names.length;
  if (rest > 0) names.push(`${rest} other${rest === 1 ? "" : "s"}`);
  if (!names.length) return "";
  const list = names.length === 1 ? names[0] : `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
  return `${list} reacted with ${emoji}`;
}

function reactionsHTML(id, groups, canReact) {
  if (!groups || !groups.length) return "";
  return `<div class="reactions">${groups.map((group) => {
    const emoji = REACTIONS[group.content] || group.content;
    const classes = `rx${group.viewerHasReacted ? " on" : ""}`;
    const title = escapeHTML(reactorsTitle(group, emoji));
    return canReact
      ? `<button class="${classes}" title="${title}" data-action="react" data-id="${escapeHTML(id)}" data-content="${group.content}">${emoji}<span>${group.count}</span></button>`
      : `<span class="${classes}" title="${title}">${emoji}<span>${group.count}</span></span>`;
  }).join("")}</div>`;
}

function isEditing(id) {
  return discussion.editing && discussion.editing.id === id;
}

function editFormHTML() {
  const edit = discussion.editing;
  return `<div class="edit-form"><textarea id="ed-text" class="cmp-text">${escapeHTML(edit.text)}</textarea>` +
    `<div class="actions">${attachButtonHTML("ed-text")}<span class="spacer"></span><button data-action="c-edit-cancel">Cancel</button>` +
    `<button class="primary" data-action="c-edit-save">Update comment</button></div></div>`;
}

// MARK: - Review threads: reply and resolve

// GitHub's reply bar: a field that opens the reply box, and Resolve beside it.
function threadFooterHTML(thread) {
  const can = thread.can || {};
  const draft = discussion.replies[thread.id];
  const resolve = thread.isResolved
    ? (can.unresolve ? `<button data-action="th-unresolve" data-id="${escapeHTML(thread.threadId)}">Unresolve</button>` : "")
    : (can.resolve ? `<button data-action="th-resolve" data-id="${escapeHTML(thread.threadId)}">Resolve</button>` : "");
  if (draft != null && can.reply) {
    return `<div class="th-reply"><textarea id="rp-${escapeHTML(thread.id)}" class="cmp-text small" placeholder="Write a reply">${escapeHTML(draft)}</textarea>` +
      `<div class="actions">${resolve}${attachButtonHTML("rp-" + thread.id)}<span class="spacer"></span><button data-action="th-reply-cancel" data-id="${escapeHTML(thread.id)}">Cancel</button>` +
      `<button class="primary" data-action="th-reply-send" data-id="${escapeHTML(thread.id)}" data-thread="${escapeHTML(thread.threadId)}">Reply</button></div></div>`;
  }
  if (!can.reply && !resolve) return "";
  const reply = can.reply ? `<button class="reply-stub" data-action="th-reply-open" data-id="${escapeHTML(thread.id)}">Write a reply</button>` : `<span class="spacer"></span>`;
  return `<div class="th-foot">${reply}${resolve}</div>`;
}

// MARK: - Quote reply

// The selection when a comment's "⋯" was pressed: opening the menu re-renders the body and loses it.
let menuQuote = null;

// The body a selection lies in, by comment id ("desc-…" for the description), and the quoted text.
function selectedQuote() {
  const selection = window.getSelection();
  if (state.view !== "conversation" || !selection.rangeCount || selection.isCollapsed) return null;
  const node = selection.getRangeAt(0).commonAncestorContainer;
  const body = (node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement).closest(".md[data-clamp]");
  const text = selection.toString().trim();
  return body && text ? { id: body.dataset.clamp, text } : null;
}

// Where a quote of this comment goes: its thread's reply box when it can take one, else the composer.
function quoteTarget(commentId) {
  const conv = conversationDoc();
  if (!conv) return null;
  for (const item of conv.items) {
    const thread = item.threads.find((t) => t.comments.some((c) => c.id === commentId));
    if (thread && (thread.can || {}).reply) return { partId: thread.id };
  }
  return (conv.can || {}).comment ? { partId: null } : null;
}

function quoteMarkdown(text) {
  return text.split("\n").map((line) => "> " + line).join("\n") + "\n\n";
}

// A quote starts its own paragraph after whatever is already typed.
function appendQuote(text, quote) {
  if (!text) return quote;
  return text + (text.endsWith("\n\n") ? "" : text.endsWith("\n") ? "\n" : "\n\n") + quote;
}

function insertQuote(commentId, text) {
  const target = quoteTarget(commentId);
  if (!target) return false;
  const quote = quoteMarkdown(text);
  let field;
  if (target.partId) {
    discussion.replies[target.partId] = appendQuote(discussion.replies[target.partId] || "", quote);
    field = "rp-" + target.partId;
  } else {
    discussion.composer = appendQuote(discussion.composer, quote);
    discussion.preview = false;
    field = "cmp-text";
  }
  discussion.menu = null;
  renderTimeline();
  saveDraftsSoon();
  focusAndReveal(field);
  return true;
}

function focusAndReveal(id) {
  requestAnimationFrame(() => {
    const element = document.getElementById(id);
    if (!element) return;
    element.focus({ preventScroll: true });
    element.setSelectionRange(element.value.length, element.value.length);
    element.scrollIntoView({ block: "nearest", behavior: "smooth" });
  });
}

// The menu's Quote reply: the selection within this comment, else its whole Markdown source.
function quoteComment(id) {
  const selected = menuQuote && menuQuote.id === id ? menuQuote.text : null;
  menuQuote = null;
  const comment = conversationDoc() && findComment(conversationDoc(), id);
  const text = selected || (comment && (comment.body || "").replace(/\r\n?/g, "\n").trim());
  if (text) insertQuote(id, text);
}

// GitHub's `r`: quotes the selected text of a comment into the box that answers it.
function handleQuoteKey(event) {
  if (event.key !== "r" || event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return false;
  if (event.target.closest("input, textarea, select, [contenteditable]")) return false;
  const quote = selectedQuote();
  if (!quote || !insertQuote(quote.id, quote.text)) return false;
  event.preventDefault();
  return true;
}

document.addEventListener("mousedown", (event) => {
  const button = event.target.closest('[data-action="menu"]');
  if (button && button.dataset.menu.startsWith("c:")) menuQuote = selectedQuote();
}, true);

// MARK: - Actions

function openMenu(id) {
  discussion.menu = discussion.menu === id ? null : id;
  renderDiscussionViews(id);
}

function closeMenus() {
  if (!discussion.menu) return false;
  const id = discussion.menu;
  discussion.menu = null;
  renderDiscussionViews(id);
  return true;
}

// The state menu, readiness summary and description's reactions live in the header, the rest in the timeline.
function renderDiscussionViews(menuId) {
  const conv = conversationDoc();
  if (menuId && (menuId === "state" || (conv && menuId === "rx:" + conv.id)) && !state.editingHeader) renderHeader();
  renderTimeline();
}

function submitComposer(action, reason) {
  const conv = conversationDoc();
  if (!conv) return;
  const text = discussion.composer.trim();
  if (action === "comment" && !text) return;
  discussion.menu = null;
  sendRequest({ action, body: text, reason }, { composer: discussion.composer });
  discussion.composer = "";
  discussion.preview = false;
  renderTimeline();
}

function submitReview() {
  const text = discussion.composer.trim();
  const verdict = discussion.verdict;
  if (!text && verdict !== "APPROVE") return;
  if (verdict === "REQUEST_CHANGES" && !confirm("Request changes? The author must address your review before merging.")) return;
  sendRequest({ action: "review", event: verdict, body: text }, { composer: discussion.composer });
  Object.assign(discussion, { composer: "", preview: false, mode: "comment", verdict: "COMMENT" });
  renderTimeline();
}

function startCommentEdit(id, kind) {
  const conv = conversationDoc();
  const found = conv && findComment(conv, id);
  if (!found) return;
  discussion.menu = null;
  discussion.editing = { id, kind, text: found.body };
  renderTimeline();
  focusLater("ed-text");
}

function findComment(conv, id) {
  for (const item of conv.items) {
    if (item.id === id) return item;
    for (const thread of item.threads) {
      const comment = thread.comments.find((c) => c.id === id);
      if (comment) return comment;
    }
  }
  return null;
}

function saveCommentEdit() {
  const edit = discussion.editing;
  if (!edit) return;
  const text = document.getElementById("ed-text").value;
  if (!text.trim() && edit.kind !== "PullRequestReview") return;
  discussion.editing = null;
  sendRequest({ action: "edit", id: edit.id, kind: edit.kind, body: text }, { editing: Object.assign({}, edit, { text }) });
}

function cancelCommentEdit() {
  discussion.editing = null;
  renderTimeline();
}

function deleteConversationComment(id, kind) {
  discussion.menu = null;
  renderTimeline();
  if (!confirm("Delete this comment? This can't be undone.")) return;
  sendRequest({ action: "delete", id, kind });
}

function toggleReaction(id, content) {
  const wasMenu = discussion.menu;
  discussion.menu = null;
  if (wasMenu) renderDiscussionViews(wasMenu);
  sendRequest({ action: "react", id, content });
}

function sendThreadReply(partId, threadId) {
  const text = (discussion.replies[partId] || "").trim();
  if (!text) return;
  delete discussion.replies[partId];
  sendRequest({ action: "reply", id: threadId, body: text }, { reply: { id: partId, text } });
  renderTimeline();
}

// Returns whether the click was one of the conversation's controls.
function handleDiscussionAction(element) {
  const id = element.dataset.id;
  switch (element.dataset.action) {
    case "menu": openMenu(element.dataset.menu); return true;
    case "cmp-write": discussion.preview = false; renderTimeline(); focusLater("cmp-text"); return true;
    case "cmp-preview": discussion.preview = true; renderTimeline(); return true;
    case "cmp-mode": discussion.mode = element.dataset.mode; renderTimeline(); focusLater("cmp-text"); return true;
    case "cmp-verdict": discussion.verdict = element.value; renderTimeline(); return true;
    case "cmp-comment": submitComposer("comment"); return true;
    case "cmp-close": submitComposer("close", element.dataset.reason); return true;
    case "cmp-reopen": submitComposer("reopen"); return true;
    case "cmp-review": submitReview(); return true;
    case "pr-ready": discussion.menu = null; sendRequest({ action: "ready" }); renderDiscussionViews("state"); return true;
    case "pr-draft":
      discussion.menu = null;
      renderDiscussionViews("state");
      if (confirm("Convert this pull request to a draft? Code owners are no longer asked to review until it is ready.")) sendRequest({ action: "draft" });
      return true;
    case "pr-merge": post({ type: "merge" }); return true;
    case "attach-pick": pickFiles(element.dataset.field); return true;
    case "cm-filter": commentView.filter = element.dataset.filter; renderTimeline(); return true;
    case "cm-toggle": commentView[element.dataset.key] = !commentView[element.dataset.key]; renderTimeline(); return true;
    case "cm-author": {
      const login = element.dataset.login;
      if (!commentView.authors.delete(login)) commentView.authors.add(login);
      renderTimeline();
      return true;
    }
    case "cm-sort": commentView.sort = element.dataset.sort; discussion.menu = null; renderTimeline(); return true;
    case "rd-toggle":
      readiness.panel = readiness.panel === element.dataset.panel ? null : element.dataset.panel;
      if (!state.editingHeader) renderHeader();
      return true;
    case "rd-comments": showUnresolved(); return true;
    case "rd-review":
      discussion.mode = "review";
      commentView.sort = "newest";
      renderTimeline();
      scrollToComments();
      focusLater("cmp-text");
      return true;
    case "c-edit": startCommentEdit(id, element.dataset.kind); return true;
    case "c-edit-save": saveCommentEdit(); return true;
    case "c-edit-cancel": cancelCommentEdit(); return true;
    case "c-quote": quoteComment(id); return true;
    case "c-delete": deleteConversationComment(id, element.dataset.kind); return true;
    case "react": toggleReaction(id, element.dataset.content); return true;
    case "th-reply-open": discussion.replies[id] = discussion.replies[id] || ""; renderTimeline(); focusLater("rp-" + id); return true;
    case "th-reply-cancel": delete discussion.replies[id]; renderTimeline(); return true;
    case "th-reply-send": sendThreadReply(id, element.dataset.thread); return true;
    case "th-resolve": sendRequest({ action: "resolve", id }); return true;
    case "th-unresolve": sendRequest({ action: "unresolve", id }); return true;
    default: return false;
  }
}

// ⌘↩ sends what the focused box holds, Escape backs out of a reply or edit.
function handleDiscussionKey(event) {
  if (handleSuggestionKey(event)) return true;
  const id = event.target.id || "";
  const send = event.key === "Enter" && event.metaKey;
  if (id === "cmp-text") {
    if (!send) return false;
    event.preventDefault();
    if (discussion.mode === "review" && (conversationDoc()?.can || {}).review) submitReview(); else submitComposer("comment");
    return true;
  }
  if (id === "ed-text") {
    if (send) saveCommentEdit(); else if (event.key === "Escape") cancelCommentEdit(); else return false;
    event.preventDefault();
    return true;
  }
  if (id.startsWith("rp-")) {
    const partId = id.slice(3);
    if (send) {
      const button = document.querySelector(`[data-action="th-reply-send"][data-id="${CSS.escape(partId)}"]`);
      if (button) sendThreadReply(partId, button.dataset.thread);
    } else if (event.key === "Escape") {
      delete discussion.replies[partId];
      renderTimeline();
    } else {
      return false;
    }
    event.preventDefault();
    return true;
  }
  return false;
}

// Drafts live in `discussion`, so re-rendering the timeline never loses what is typed.
function handleDiscussionInput(event) {
  const id = event.target.id || "";
  if (id === "cmp-text") {
    const hadText = discussion.composer.trim().length > 0;
    discussion.composer = event.target.value;
    if (hadText !== (discussion.composer.trim().length > 0)) renderTimeline();
  } else if (id === "ed-text" && discussion.editing) {
    discussion.editing.text = event.target.value;
  } else if (id.startsWith("rp-")) {
    discussion.replies[id.slice(3)] = event.target.value;
  } else {
    return;
  }
  saveDraftsSoon();
  // The composer may have re-rendered, so the box is looked up again.
  const field = document.getElementById(id);
  if (field) updateSuggestions(field);
}

// What the user was writing on GitHub, saved per key with the view state.
function discussionDrafts() {
  const { composer, mode, verdict, replies, editing } = discussion;
  return { composer, mode, verdict, replies, editing };
}

// A new thread starts with what was typed there before, if anything.
function resetDiscussion(drafts) {
  const saved = drafts || {};
  Object.assign(attachments, { error: null, preview: null });
  closeSuggestions();
  suggest.remote.clear();
  Object.assign(discussion, { composer: saved.composer || "", mode: saved.mode || "comment", verdict: saved.verdict || "COMMENT",
    preview: false, replies: saved.replies || {}, editing: saved.editing || null, menu: null });
  Object.assign(commentView, { filter: "all", resolved: true, outdated: true, bots: true, authors: new Set() });
  readiness.panel = null;
}

// MARK: - Attachments and GitHub's preview

// Uploads in flight by id, the last refusal, and GitHub's rendering of the composer's text.
const attachments = { next: 0, pending: {}, error: null, preview: null };

function attachButtonHTML(fieldId) {
  const error = attachments.error && attachments.error.field === fieldId
    ? `<span class="attach-error">${octicon("alert-fill")}${escapeHTML(attachments.error.message)}</span>` : "";
  return `<button class="link attach" data-action="attach-pick" data-field="${escapeHTML(fieldId)}">` +
    `${octicon("paperclip")}Paste, drop, or click to add files</button>${error}`;
}

function pickFiles(fieldId) {
  const input = document.createElement("input");
  input.type = "file";
  input.multiple = true;
  input.accept = "image/png,image/jpeg,image/gif,image/webp,image/svg+xml,video/mp4,video/quicktime,video/webm";
  input.addEventListener("change", () => {
    const field = document.getElementById(fieldId);
    if (field) attachFiles(field, input.files);
  });
  input.click();
}

// Each file leaves GitHub's "Uploading…" placeholder at the caret, replaced by its markdown once Swift has uploaded it.
function attachFiles(field, files) {
  attachments.error = null;
  for (const file of files) {
    const id = "up" + ++attachments.next;
    const placeholder = `![Uploading ${file.name.replace(/[\[\]]/g, "")}…]()`;
    const before = field.value.slice(0, field.selectionStart);
    const text = (before && !before.endsWith("\n") ? "\n" : "") + placeholder + "\n";
    field.setRangeText(text, field.selectionStart, field.selectionEnd, "end");
    field.dispatchEvent(new Event("input", { bubbles: true }));
    attachments.pending[id] = { placeholder, field: field.id, local: URL.createObjectURL(file) };
    const reader = new FileReader();
    reader.addEventListener("load", () => {
      post({ type: "upload", id, name: file.name, data: String(reader.result).replace(/^data:[^,]*,/, "") });
    });
    reader.readAsDataURL(file);
  }
}

function uploadDone(result) {
  const upload = attachments.pending[result.id];
  if (!upload) return;
  delete attachments.pending[result.id];
  const markdown = result.markdown || "";
  const url = /\((https:[^)\s]+)\)$/.exec(markdown);
  if (url) localImages.set(url[1], upload.local); else URL.revokeObjectURL(upload.local);
  if (result.error) attachments.error = { field: upload.field, message: result.error };
  replaceInField(upload.field, upload.placeholder, markdown);
  saveDraftsSoon();
}

// The draft behind a box is the truth; the box itself may have been re-rendered since the upload started.
function replaceInField(fieldId, from, to) {
  if (fieldId === "cmp-text") discussion.composer = replacePlaceholder(discussion.composer, from, to);
  else if (fieldId === "ed-text" && discussion.editing) discussion.editing.text = replacePlaceholder(discussion.editing.text, from, to);
  else if (fieldId.startsWith("rp-") && discussion.replies[fieldId.slice(3)] != null) {
    discussion.replies[fieldId.slice(3)] = replacePlaceholder(discussion.replies[fieldId.slice(3)], from, to);
  }
  const field = document.getElementById(fieldId);
  if (field && field.value.includes(from)) {
    const caret = field.selectionStart;
    field.value = replacePlaceholder(field.value, from, to);
    if (document.activeElement === field) field.setSelectionRange(caret, caret);
  }
  renderTimeline();
}

// A failed upload takes its placeholder's line with it.
function replacePlaceholder(text, from, to) {
  return to ? text.replace(from, to) : text.replace(from + "\n", "").replace(from, "");
}

// GitHub renders the preview; the local renderer stands in until it answers.
function previewHTML(text) {
  const shown = attachments.preview;
  if (shown && shown.text === text && shown.html != null) return cleanGitHubHTML(shown.html);
  if (!shown || shown.text !== text) {
    attachments.preview = { id: "pv" + ++attachments.next, text, html: null };
    post({ type: "preview", id: attachments.preview.id, text });
  }
  return renderMarkdown(githubMarkdown(text));
}

function previewDone(result) {
  const shown = attachments.preview;
  if (!shown || shown.id !== result.id || result.error) return;
  shown.html = result.html;
  if (discussion.preview) renderTimeline();
}

function isCommentBox(element) {
  return element && element.tagName === "TEXTAREA" && element.classList.contains("cmp-text");
}

document.addEventListener("paste", (event) => {
  const files = event.clipboardData && event.clipboardData.files;
  if (!isCommentBox(event.target) || !files || !files.length) return;
  event.preventDefault();
  attachFiles(event.target, files);
});

document.addEventListener("dragover", (event) => {
  if (isCommentBox(event.target) && event.dataTransfer.types.includes("Files")) event.preventDefault();
});

document.addEventListener("drop", (event) => {
  if (!isCommentBox(event.target) || !event.dataTransfer.files.length) return;
  event.preventDefault();
  event.target.focus();
  attachFiles(event.target, event.dataTransfer.files);
});

// MARK: - Suggestions: @people, #issues, :emoji:

// The open suggestion list: the box, which trigger, where it sits, what follows it, and the highlighted row.
const suggest = { field: null, kind: null, at: 0, query: "", items: [], active: 0, remote: new Map(), timer: null, next: 0 };
const SUGGEST_LIMIT = 8;

// GitHub's triggers: the character at the start or after a non-word character, then what it completes up to the caret.
const SUGGESTERS = {
  mention: { trigger: /(^|[^\w`@/])@([A-Za-z0-9-]{0,39})$/, delay: 150, candidates: mentionCandidates, row: mentionRow, text: mentionText },
  issue: { trigger: /(^|[^\w`#/&])#([\p{L}\p{N}_-]{0,50})$/u, delay: 150, candidates: issueCandidates, row: issueRow, text: issueText },
  emoji: { trigger: /(^|[^\w`:]):([a-z0-9_+-]{2,40})$/i, delay: 0, candidates: emojiCandidates, row: emojiRow, text: emojiText },
};

function acceptsSuggestions(element) {
  return isCommentBox(element) || (element && element.id === "h-body-input");
}

function suggestionAtCaret(field) {
  if (field.selectionStart !== field.selectionEnd) return null;
  const before = field.value.slice(0, field.selectionStart);
  for (const [kind, suggester] of Object.entries(SUGGESTERS)) {
    const match = suggester.trigger.exec(before);
    if (match) return { kind, at: before.length - match[2].length - 1, query: kind === "emoji" ? match[2].toLowerCase() : match[2] };
  }
  return null;
}

function updateSuggestions(field) {
  const found = acceptsSuggestions(field) && document.activeElement === field ? suggestionAtCaret(field) : null;
  if (!found) { closeSuggestions(); return; }
  const changed = suggest.field !== field.id || suggest.kind !== found.kind || suggest.query !== found.query;
  Object.assign(suggest, { field: field.id, kind: found.kind, at: found.at, query: found.query });
  if (changed) suggest.active = 0;
  requestSuggestions();
  renderSuggestions();
}

function mentionMatches(user, needle) {
  return !needle || user.login.toLowerCase().includes(needle) || (user.name || "").toLowerCase().includes(needle);
}

// Logins that start with the query come first.
function mentionRank(user, needle) {
  return user.login.toLowerCase().startsWith(needle) ? 0 : 1;
}

// The people already in the conversation, then whoever GitHub says the repo can mention.
function mentionCandidates(query) {
  const needle = query.toLowerCase();
  const local = conversationParticipants()
    .filter((user) => mentionMatches(user, needle))
    .sort((a, b) => mentionRank(a, needle) - mentionRank(b, needle));
  const seen = new Set(local.map((user) => user.login));
  const remote = (suggest.remote.get("mention:" + query) || []).filter((user) => !seen.has(user.login));
  return local.concat(remote);
}

function issueCandidates(query) {
  const needle = query.toLowerCase();
  return remoteCandidates("issue", query, (item) => String(item.number).startsWith(needle) || item.title.toLowerCase().includes(needle));
}

function emojiCandidates(query) {
  return remoteCandidates("emoji", query, (emoji) => emoji.name.includes(query));
}

// GitHub's answer for `query`, or until it comes, the answer for a shorter query narrowed to what still matches.
function remoteCandidates(kind, query, matches) {
  for (let end = query.length; end >= 0; end--) {
    const answer = suggest.remote.get(`${kind}:${query.slice(0, end)}`);
    if (answer) return end === query.length ? answer : answer.filter(matches);
  }
  return [];
}

function conversationParticipants() {
  const conv = conversationDoc();
  if (!conv) return [];
  const people = new Map();
  addParticipant(people, conv.author, conv.viewer);
  for (const reviewer of conv.reviewers || []) addParticipant(people, reviewer.reviewer, conv.viewer);
  for (const assignee of conv.assignees || []) addParticipant(people, assignee, conv.viewer);
  for (const actor of commentAuthors(conv)) addParticipant(people, actor, conv.viewer);
  return [...people.values()];
}

// Humans other than the viewer, once each by login.
function addParticipant(people, actor, viewer) {
  if (actor && actor.login && !actor.isBot && actor.login !== viewer) people.set(actor.login, actor);
}

function mentionRow(user) {
  return `${avatarHTML(user, true)}<b>${escapeHTML(user.login)}</b>${user.name ? `<span>${escapeHTML(user.name)}</span>` : ""}`;
}

function issueRow(item) {
  const icon = item.isIssue && item.state === "open" ? "issue-opened" : STATE_ICONS[item.state] || "git-pull-request";
  return `${octicon(icon, 16, item.state)}<span class="num">#${item.number}</span><span class="title">${escapeHTML(item.title)}</span>`;
}

function emojiRow(emoji) {
  const glyph = emoji.glyph ? escapeHTML(emoji.glyph) : `<img src="${escapeHTML(emoji.imageURL)}" alt="">`;
  return `<span class="glyph">${glyph}</span><b>${escapeHTML(emoji.name)}</b>`;
}

function mentionText(user) { return `@${user.login} `; }
function issueText(item) { return `#${item.number} `; }
function emojiText(emoji) { return `${emoji.glyph || `:${emoji.name}:`} `; }

// Each query asks Swift once, a moment after typing pauses.
function requestSuggestions() {
  clearTimeout(suggest.timer);
  const { kind, query } = suggest;
  if (suggest.remote.has(`${kind}:${query}`)) return;
  suggest.timer = setTimeout(() => post({ type: "suggest", kind, id: "sg" + ++suggest.next, text: query }), SUGGESTERS[kind].delay);
}

function suggestDone(result) {
  suggest.remote.set(`${result.kind}:${result.query}`, result.items || []);
  if (suggest.field && suggest.kind === result.kind) renderSuggestions();
}

function renderSuggestions() {
  const field = document.getElementById(suggest.field);
  const suggester = SUGGESTERS[suggest.kind];
  suggest.items = suggester ? suggester.candidates(suggest.query).slice(0, SUGGEST_LIMIT) : [];
  let menu = document.getElementById("suggest-menu");
  if (!field || !suggest.items.length) { if (menu) menu.remove(); return; }
  suggest.active = Math.min(suggest.active, suggest.items.length - 1);
  if (!menu) {
    menu = document.createElement("div");
    menu.id = "suggest-menu";
    menu.className = "suggest-menu";
    document.body.appendChild(menu);
  }
  menu.innerHTML = suggest.items.map((item, index) =>
    `<div class="suggest-row${index === suggest.active ? " on" : ""}" data-index="${index}">${suggester.row(item)}</div>`).join("");
  const caret = caretPoint(field, suggest.at);
  const below = caret.bottom + menu.offsetHeight + 4 <= window.innerHeight;
  menu.style.left = `${Math.max(4, Math.min(caret.left, window.innerWidth - menu.offsetWidth - 4))}px`;
  menu.style.top = `${below ? caret.bottom + 4 : caret.top - menu.offsetHeight - 4}px`;
}

function closeSuggestions() {
  clearTimeout(suggest.timer);
  suggest.field = null;
  const menu = document.getElementById("suggest-menu");
  if (menu) menu.remove();
}

// Swaps the trigger and what follows it for the row's text, and lets the box's input handlers save the draft.
function acceptSuggestion(index) {
  const field = document.getElementById(suggest.field);
  const item = suggest.items[index];
  if (!field || !item) return;
  const text = SUGGESTERS[suggest.kind].text(item);
  closeSuggestions();
  field.focus();
  field.setRangeText(text, suggest.at, field.selectionStart, "end");
  field.dispatchEvent(new Event("input", { bubbles: true }));
}

// Arrows, ⌃N/⌃P, Return and Tab work the list while it is open; Escape closes only the list.
function handleSuggestionKey(event) {
  if (!suggest.field || event.isComposing || event.target.id !== suggest.field || !suggest.items.length) return false;
  const step = event.key === "ArrowDown" || (event.ctrlKey && event.key === "n") ? 1
    : event.key === "ArrowUp" || (event.ctrlKey && event.key === "p") ? -1 : 0;
  if (step) {
    suggest.active = (suggest.active + step + suggest.items.length) % suggest.items.length;
    renderSuggestions();
  } else if ((event.key === "Enter" || event.key === "Tab") && !event.metaKey && !event.shiftKey) {
    acceptSuggestion(suggest.active);
  } else if (event.key === "Escape") {
    closeSuggestions();
  } else {
    return false;
  }
  event.preventDefault();
  event.stopImmediatePropagation();
  return true;
}

// Where the character at `index` sits on screen, measured on a hidden copy of the box.
function caretPoint(field, index) {
  const style = getComputedStyle(field);
  const mirror = document.createElement("div");
  for (const name of ["boxSizing", "width", "fontFamily", "fontSize", "fontWeight", "lineHeight", "letterSpacing", "tabSize",
    "paddingTop", "paddingRight", "paddingBottom", "paddingLeft", "borderTopWidth", "borderRightWidth", "borderBottomWidth", "borderLeftWidth"]) {
    mirror.style[name] = style[name];
  }
  Object.assign(mirror.style, { position: "absolute", visibility: "hidden", top: "0", left: "-9999px", whiteSpace: "pre-wrap", overflowWrap: "break-word", borderStyle: "solid" });
  mirror.textContent = field.value.slice(0, index);
  const marker = document.createElement("span");
  marker.textContent = "@";
  mirror.appendChild(marker);
  document.body.appendChild(mirror);
  const box = field.getBoundingClientRect();
  const top = box.top + field.clientTop + marker.offsetTop - field.scrollTop;
  const left = box.left + field.clientLeft + marker.offsetLeft - field.scrollLeft;
  const height = marker.offsetHeight;
  mirror.remove();
  return { top, left, bottom: top + height };
}

document.addEventListener("mousedown", (event) => {
  const row = event.target.closest(".suggest-row");
  if (row) { event.preventDefault(); acceptSuggestion(Number(row.dataset.index)); return; }
  if (suggest.field && event.target.id !== suggest.field) closeSuggestions();
});

document.addEventListener("keyup", (event) => {
  if (["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key) && acceptsSuggestions(event.target)) updateSuggestions(event.target);
});

document.addEventListener("click", (event) => { if (acceptsSuggestions(event.target)) updateSuggestions(event.target); });
document.addEventListener("focusout", (event) => { if (event.target.id === suggest.field) closeSuggestions(); });
document.getElementById("main").addEventListener("scroll", () => { if (suggest.field) closeSuggestions(); }, { passive: true });
