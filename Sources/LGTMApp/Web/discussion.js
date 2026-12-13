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
  sending: {},                // token → what to restore if GitHub refuses
  nextToken: 0,
};

const REACTIONS = {
  THUMBS_UP: "👍", THUMBS_DOWN: "👎", LAUGH: "😄", HOORAY: "🎉", CONFUSED: "😕", HEART: "❤️", ROCKET: "🚀", EYES: "👀",
};

const SMILEY = `<svg viewBox="0 0 16 16" width="15" height="15" aria-hidden="true" fill="none" stroke="currentColor" ` +
  `stroke-width="1.4" stroke-linecap="round"><circle cx="8" cy="8" r="6.3"/><path d="M5.3 9.7c.7.8 1.6 1.2 2.7 1.2s2-.4 2.7-1.2"/>` +
  `<circle cx="5.9" cy="6.4" r=".55" fill="currentColor"/><circle cx="10.1" cy="6.4" r=".55" fill="currentColor"/></svg>`;

function conversationDoc() {
  return state.timeline && state.timeline.conversation;
}

function sendRequest(request, restore) {
  const token = "t" + ++discussion.nextToken;
  discussion.sending[token] = restore || null;
  post({ type: "conversation", request: Object.assign({ token }, request) });
}

// Swift's answer: a refusal puts the text back where the user wrote it.
function actionDone(result) {
  const restore = discussion.sending[result.token];
  delete discussion.sending[result.token];
  if (result.ok || !restore) return;
  if (restore.composer != null) discussion.composer = restore.composer;
  if (restore.reply) discussion.replies[restore.reply.id] = restore.reply.text;
  if (restore.editing) discussion.editing = restore.editing;
  renderTimeline();
}

// MARK: - Status box and composer, above the newest activity

function discussionHTML(conv) {
  return statusBoxHTML(conv) + composerHTML(conv);
}

function statusBoxHTML(conv) {
  if (conv.isIssue || conv.state !== "OPEN") return "";
  const can = conv.can || {};
  let icon = "ready", title = "", detail = "", buttons = "";
  if (conv.isDraft) {
    icon = "draft";
    title = "This pull request is still a work in progress";
    detail = "Draft pull requests can't be merged.";
    if (can.update) buttons = `<button class="primary" data-action="pr-ready">Ready for review</button>`;
  } else {
    [icon, title, detail] = mergeSummary(conv);
    if (can.merge) {
      const ready = icon === "ready";
      buttons = `<button class="${ready ? "merge" : ""}" data-action="pr-merge" title="Merge with the repo’s method (⇧⌘M)">Merge…</button>`;
    }
    if (can.update) buttons = `<button class="link muted-link" data-action="pr-draft">Convert to draft</button>` + buttons;
  }
  return `<div class="tl-item status-box"><span class="sb-icon ${icon}"></span><div class="tl-card"><div class="sb-row">` +
    `<div class="sb-text"><b>${escapeHTML(title)}</b>${detail ? `<span>${escapeHTML(detail)}</span>` : ""}</div>` +
    `<div class="sb-actions">${buttons}</div></div></div></div>`;
}

function mergeSummary(conv) {
  const review = { APPROVED: "Approved.", CHANGES_REQUESTED: "Changes were requested.", REVIEW_REQUIRED: "A review is required." }[conv.reviewDecision] || "";
  if (conv.mergeable === "CONFLICTING") return ["blocked", "This branch has conflicts", "Resolve them before merging."];
  switch (conv.mergeStateStatus) {
    case "CLEAN": return ["ready", "Ready to merge", review || "All checks have passed."];
    case "BEHIND": return ["warn", "This branch is out of date", "Update it with the base branch to merge."];
    case "UNSTABLE": return ["warn", "Some checks were not successful", review];
    case "BLOCKED": return ["blocked", "Merging is blocked", review || "Required checks or reviews are missing."];
    case "HAS_HOOKS": return ["ready", "Ready to merge", review];
    default: return ["pending", "Checking whether this can merge…", review];
  }
}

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
    body = `<div class="cmp-preview md">${hasText ? renderMarkdown(githubMarkdown(text)) : `<span class="h-empty">Nothing to preview</span>`}</div>`;
  } else {
    const placeholder = reviewing ? "Leave a review comment" : "Leave a comment";
    body = `<textarea id="cmp-text" class="cmp-text" placeholder="${placeholder}">${escapeHTML(text)}</textarea>`;
  }
  const verdicts = reviewing ? verdictsHTML() : "";
  const hint = can.comment ? `<span class="cmp-hint">Markdown supported · ⌘↩ to ${reviewing ? "submit" : "comment"}</span>` : "";
  const primary = !can.comment ? "" : reviewing
    ? `<button class="primary" data-action="cmp-review"${hasText || discussion.verdict === "APPROVE" ? "" : " disabled"}>Submit review</button>`
    : `<button class="primary" data-action="cmp-comment"${hasText ? "" : " disabled"}>Comment</button>`;
  const state = reviewing ? "" : stateButtonHTML(conv, noun, hasText);
  const head = `<div class="cmp-head"><div class="tabs">${tabs}</div>${modes}</div>`;
  return `<div class="tl-item composer">${avatarHTML(viewerActor(conv))}<div class="tl-card">${can.comment ? head : ""}` +
    `<div class="cmp-body">${body}</div>${verdicts}<div class="cmp-foot">${hint}<span class="spacer"></span>${state}${primary}</div></div></div>`;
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
    if (!conv.isIssue) return `<button class="state-btn" data-action="cmp-close"><span class="glyph closed"></span>${label}</button>`;
    const open = discussion.menu === "close";
    const menu = open ? `<div class="menu up">` +
      `<button data-action="cmp-close" data-reason="COMPLETED"><span class="glyph completed"></span><span><b>Close as completed</b>` +
      `<span>Done, closed, fixed, resolved</span></span></button>` +
      `<button data-action="cmp-close" data-reason="NOT_PLANNED"><span class="glyph not-planned"></span><span><b>Close as not planned</b>` +
      `<span>Won't fix, can't repro, duplicate, stale</span></span></button></div>` : "";
    return `<span class="split menu-wrap"><button class="state-btn" data-action="cmp-close" data-reason="COMPLETED">` +
      `<span class="glyph completed"></span>${label}</button><button class="state-btn caret" data-action="menu" data-menu="close" ` +
      `title="Choose a reason">▾</button>${menu}</span>`;
  }
  if (conv.state === "CLOSED" && can.reopen) {
    const label = hasText && can.comment ? "Reopen with comment" : `Reopen ${noun}`;
    return `<button class="state-btn" data-action="cmp-reopen"><span class="glyph reopen"></span>${label}</button>`;
  }
  return "";
}

// MARK: - Comments: their menu, edit form and reactions

function commentKind(kind) {
  return { comment: "IssueComment", review: "PullRequestReview", thread: "PullRequestReviewComment" }[kind];
}

// The header's trailing controls: add a reaction, then Edit and Delete behind "⋯".
function commentToolsHTML(id, kind, can, pending) {
  if (pending) return `<span class="sending">Sending…</span>`;
  can = can || {};
  const react = can.react ? reactionPickerHTML(id) : "";
  const items = (can.update ? `<button data-action="c-edit" data-id="${escapeHTML(id)}" data-kind="${kind}">Edit</button>` : "") +
    (can.delete ? `<button class="danger" data-action="c-delete" data-id="${escapeHTML(id)}" data-kind="${kind}">Delete</button>` : "");
  const menuId = "c:" + id;
  const menu = items ? `<span class="menu-wrap"><button class="icon-btn" data-action="menu" data-menu="${escapeHTML(menuId)}" ` +
    `title="More">⋯</button>${discussion.menu === menuId ? `<div class="menu">${items}</div>` : ""}</span>` : "";
  return react + menu;
}

function reactionPickerHTML(id) {
  const menuId = "rx:" + id;
  const palette = discussion.menu === menuId
    ? `<div class="menu palette">${Object.entries(REACTIONS).map(([content, emoji]) =>
      `<button data-action="react" data-id="${escapeHTML(id)}" data-content="${content}" title="${content.toLowerCase().replace("_", " ")}">${emoji}</button>`).join("")}</div>` : "";
  return `<span class="menu-wrap"><button class="icon-btn" data-action="menu" data-menu="${escapeHTML(menuId)}" title="Add a reaction">` +
    `${SMILEY}</button>${palette}</span>`;
}

function reactionsHTML(id, groups, canReact) {
  if (!groups || !groups.length) return "";
  return `<div class="reactions">${groups.map((group) => {
    const emoji = REACTIONS[group.content] || group.content;
    const classes = `rx${group.viewerHasReacted ? " on" : ""}`;
    return canReact
      ? `<button class="${classes}" data-action="react" data-id="${escapeHTML(id)}" data-content="${group.content}">${emoji}<span>${group.count}</span></button>`
      : `<span class="${classes}">${emoji}<span>${group.count}</span></span>`;
  }).join("")}</div>`;
}

function isEditing(id) {
  return discussion.editing && discussion.editing.id === id;
}

function editFormHTML() {
  const edit = discussion.editing;
  return `<div class="edit-form"><textarea id="ed-text" class="cmp-text">${escapeHTML(edit.text)}</textarea>` +
    `<div class="actions"><button data-action="c-edit-cancel">Cancel</button>` +
    `<button class="primary" data-action="c-edit-save">Update comment</button></div></div>`;
}

// MARK: - Review threads: reply and resolve

function threadFooterHTML(thread) {
  const can = thread.can || {};
  const draft = discussion.replies[thread.id];
  const resolve = thread.isResolved
    ? (can.unresolve ? `<button data-action="th-unresolve" data-id="${escapeHTML(thread.threadId)}">Unresolve conversation</button>` : "")
    : (can.resolve ? `<button data-action="th-resolve" data-id="${escapeHTML(thread.threadId)}">Resolve conversation</button>` : "");
  if (draft != null && can.reply) {
    return `<div class="th-reply"><textarea id="rp-${escapeHTML(thread.id)}" class="cmp-text small" placeholder="Reply…">${escapeHTML(draft)}</textarea>` +
      `<div class="actions">${resolve}<span class="spacer"></span><button data-action="th-reply-cancel" data-id="${escapeHTML(thread.id)}">Cancel</button>` +
      `<button class="primary" data-action="th-reply-send" data-id="${escapeHTML(thread.id)}" data-thread="${escapeHTML(thread.threadId)}">Reply</button></div></div>`;
  }
  if (!can.reply && !resolve) return "";
  const reply = can.reply ? `<button class="reply-stub" data-action="th-reply-open" data-id="${escapeHTML(thread.id)}">Reply…</button>` : `<span class="spacer"></span>`;
  return `<div class="th-foot">${reply}${resolve}</div>`;
}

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

// The description's reactions live in the header, the rest in the timeline.
function renderDiscussionViews(menuId) {
  const conv = conversationDoc();
  if (menuId && conv && menuId === "rx:" + conv.id && !state.editingHeader) renderHeader();
  renderTimeline();
}

function submitComposer(action, reason) {
  const conv = conversationDoc();
  if (!conv) return;
  const text = discussion.composer.trim();
  const noun = conv.isIssue ? "issue" : "pull request";
  if (action === "close") {
    const how = conv.isIssue ? (reason === "NOT_PLANNED" ? " as not planned" : " as completed") : "";
    if (!confirm(`Close this ${noun}${how}?${text ? " Your comment is posted first." : ""}`)) return;
  }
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
    case "pr-ready": sendRequest({ action: "ready" }); return true;
    case "pr-draft":
      if (confirm("Convert this pull request to a draft? Code owners are no longer asked to review until it is ready.")) sendRequest({ action: "draft" });
      return true;
    case "pr-merge": post({ type: "merge" }); return true;
    case "c-edit": startCommentEdit(id, element.dataset.kind); return true;
    case "c-edit-save": saveCommentEdit(); return true;
    case "c-edit-cancel": cancelCommentEdit(); return true;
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
  }
}

// A new thread starts with nothing typed.
function resetDiscussion() {
  Object.assign(discussion, { composer: "", mode: "comment", verdict: "COMMENT", preview: false, replies: {}, editing: null, menu: null });
}
