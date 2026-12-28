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

function discussionHTML(conv) {
  return composerHTML(conv);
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
    `<span class="cmp-hint">${octicon("markdown")}Markdown is supported${PHONE ? "" : ` · ⌘↩ to ${reviewing ? "submit" : "comment"}`}</span>` : "";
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

// The state and stack menus, readiness summary and description's reactions live in the header, the rest in the timeline.
function renderDiscussionViews(menuId) {
  const conv = conversationDoc();
  const inHeader = menuId === "state" || menuId === "stack" || (conv && menuId === "rx:" + conv.id);
  if (inHeader && !state.editingHeader) renderHeader();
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
    case "open-pr": closeMenus(); if (!element.classList.contains("current")) post({ type: "openPullRequest", text: element.dataset.url }); return true;
    case "open-review":
      closeMenus();
      if (!element.classList.contains("current")) post({ type: "openReview", text: element.dataset.key });
      return true;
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
    case "rd-fold": {
      const fold = element.dataset.state;
      if (!readiness.folded.delete(fold)) readiness.folded.add(fold);
      if (!state.editingHeader) renderHeader();
      return true;
    }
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
