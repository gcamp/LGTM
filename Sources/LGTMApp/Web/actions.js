"use strict";

// What clicks and keys do, wired up once the other scripts have loaded.

// MARK: - Current file

function currentFileIndex() {
  const top = document.getElementById("main").getBoundingClientRect().top + 8;
  let current = 0;
  for (let index = 0; index < state.files.length; index++) {
    const section = document.getElementById("file-" + index);
    if (section && section.getBoundingClientRect().top <= top) current = index; else break;
  }
  return state.files.length ? current : -1;
}

let trackScheduled = false;

function trackCurrentFile() {
  if (trackScheduled || state.view !== "changes") return;
  trackScheduled = true;
  setTimeout(() => {
    trackScheduled = false;
    const index = currentFileIndex();
    if (index === state.currentFile) return;
    state.currentFile = index;
    post({ type: "currentFile", index });
  }, 50);
}

function focusLater(id) {
  requestAnimationFrame(() => {
    const element = document.getElementById(id);
    if (!element) return;
    element.focus();
    element.setSelectionRange(element.value.length, element.value.length);
  });
}

// MARK: - Actions

function selectLine(fileIndex, lineIndex, extend) {
  const previous = state.selection;
  if (extend && previous && previous.file === fileIndex) {
    state.selection = { file: fileIndex, start: Math.min(previous.start, lineIndex), end: Math.max(previous.end, lineIndex) };
  } else {
    state.selection = { file: fileIndex, start: lineIndex, end: lineIndex };
  }
  if (previous && previous.file !== fileIndex) rerenderFile(previous.file);
  rerenderFile(fileIndex);
  focusLater("new-text");
}

function clearSelection() {
  const previous = state.selection;
  state.selection = null;
  state.draftText = "";
  if (previous) rerenderFile(previous.file);
  saveDraftsSoon();
}

function saveNewComment() {
  const text = document.getElementById("new-text").value.trim();
  if (!text || !state.selection) return;
  state.comments.push(commentFromSelection(text));
  clearSelection();
  publishComments();
}

function startEdit(id) {
  const previous = state.editingId;
  state.editingId = id;
  if (previous) rerenderCommentFile(previous);
  rerenderCommentFile(id);
  focusLater("edit-text");
}

function saveEdit(id) {
  const text = document.getElementById("edit-text").value.trim();
  const comment = state.comments.find((c) => c.id === id);
  if (!comment || !text) return;
  comment.text = text;
  state.editingId = null;
  rerenderCommentFile(id);
  publishComments();
}

function cancelEdit() {
  const id = state.editingId;
  state.editingId = null;
  if (id) rerenderCommentFile(id);
}

function deleteComment(id) {
  const comment = state.comments.find((c) => c.id === id);
  const question = comment && comment.sentAt ? "Delete this comment and its thread?" : "Delete this comment?";
  if (!comment || !confirm(question)) return;
  const fileIndex = fileIndexOf(comment);
  state.comments = state.comments.filter((c) => c.id !== id);
  if (fileIndex >= 0) rerenderFile(fileIndex);
  post({ type: "deleteComment", id });
  publishOutline();
}

function openReply(id) {
  state.replyOpen.add(id);
  rerenderCommentFile(id);
  focusLater("reply-" + id);
}

function closeReply(id) {
  state.replyOpen.delete(id);
  delete state.replyDrafts[id];
  rerenderCommentFile(id);
  saveDraftsSoon();
}

function setAccess(access) {
  state.access = access;
  document.querySelectorAll(".access-toggle").forEach((box) => { box.checked = access === "edit"; });
  post({ type: "access", text: access });
}

function submitReply(id, sendNow) {
  const box = document.getElementById("reply-" + id);
  const text = box ? box.value.trim() : "";
  if (!text) return;
  post({ type: "reply", id, text, send: sendNow });
  closeReply(id);
}

function setResolved(id, resolved) {
  const comment = state.comments.find((c) => c.id === id);
  if (!comment) return;
  comment.resolved = resolved || null;
  state.expanded.delete(id);
  rerenderCommentFile(id);
  post({ type: "resolve", id, resolved });
}

function setExpanded(id, expanded) {
  if (expanded) state.expanded.add(id); else state.expanded.delete(id);
  rerenderCommentFile(id);
}

function rerenderCommentFile(id) {
  if (id === OVERALL) return renderConversation();
  const comment = state.comments.find((c) => c.id === id);
  const fileIndex = comment ? fileIndexOf(comment) : -1;
  if (fileIndex >= 0) rerenderFile(fileIndex);
}

function toggleFile(index) {
  const path = state.files[index].path;
  if (state.collapsed.has(path)) state.collapsed.delete(path); else state.collapsed.add(path);
  rerenderFile(index);
}

function setAllCollapsed(collapsed) {
  for (const file of state.files) {
    if (collapsed) state.collapsed.add(file.path); else state.collapsed.delete(file.path);
  }
  renderAll();
}

function expandFile(index) {
  if (!state.collapsed.delete(state.files[index].path)) return;
  rerenderFile(index);
}

function jumpToFile(index) {
  if (!state.files[index]) return;
  expandFile(index);
  document.getElementById("file-" + index).scrollIntoView({ block: "start" });
}

function jumpToComment(id) {
  const comment = state.comments.find((c) => c.id === id);
  const fileIndex = comment ? fileIndexOf(comment) : -1;
  if (fileIndex < 0) return;
  expandFile(fileIndex);
  const card = document.getElementById("c-" + id);
  card.scrollIntoView({ block: "center" });
  card.classList.remove("flash");
  void card.offsetWidth;  // restarts the animation
  card.classList.add("flash");
}

// The next or previous open comment from the middle of the view; skips the one just jumped to when it can't center.
let lastJumpedComment = null;

function stepComment(delta) {
  const main = document.getElementById("main");
  const box = main.getBoundingClientRect();
  const middle = box.top + main.clientHeight / 2;
  const positioned = state.comments
    .filter((c) => !c.resolved && fileIndexOf(c) >= 0)
    .map((c) => {
      const element = document.getElementById("c-" + c.id) || document.getElementById("file-" + fileIndexOf(c));
      const rect = element.getBoundingClientRect();
      return { id: c.id, at: rect.top + rect.height / 2 };
    })
    .filter((c) => c.id !== lastJumpedComment || Math.abs(c.at - middle) > box.height / 2)
    .sort((a, b) => a.at - b.at);
  const target = delta > 0 ? positioned.find((c) => c.at > middle + 2) : positioned.reverse().find((c) => c.at < middle - 2);
  if (!target) return;
  lastJumpedComment = target.id;
  jumpToComment(target.id);
}

// Space folds the file at the top of the view and keeps its header there.
function toggleCurrentFile() {
  const index = currentFileIndex();
  if (index < 0) return;
  toggleFile(index);
  const section = document.getElementById("file-" + index);
  const main = document.getElementById("main");
  if (section.getBoundingClientRect().top < main.getBoundingClientRect().top) section.scrollIntoView({ block: "start" });
}

function handleAction(element) {
  // Sending, cancelling or switching mode changes the GitHub drafts too.
  if (handleDiscussionAction(element)) {
    saveDraftsSoon();
    return;
  }
  const id = element.dataset.id;
  const fileIndex = Number(element.dataset.f);
  switch (element.dataset.action) {
    case "toggle-file": toggleFile(fileIndex); break;
    case "load-file": loadFile(fileIndex); break;
    case "expand": expandGap(fileIndex, Number(element.dataset.l), element.dataset.dir); break;
    case "edit-header": startHeaderEdit(); break;
    case "open-project": post({ type: "openProject" }); break;
    case "snooze": post({ type: "snooze" }); break;
    case "save-header": saveHeaderEdit(); break;
    case "cancel-header": cancelHeaderEdit(); break;
    case "save-new": saveNewComment(); break;
    case "cancel-new": clearSelection(); break;
    case "edit": startEdit(id); break;
    case "save-edit": saveEdit(id); break;
    case "cancel-edit": cancelEdit(); break;
    case "delete": deleteComment(id); break;
    case "reply": openReply(id); break;
    case "cancel-reply": closeReply(id); break;
    case "queue-reply": submitReply(id, false); break;
    case "send-reply-now": submitReply(id, true); break;
    case "send-reply": post({ type: "sendReply", id }); break;
    case "delete-reply": post({ type: "deleteReply", id }); break;
    case "resolve": setResolved(id, true); break;
    case "unresolve": setResolved(id, false); break;
    case "expand-thread": setExpanded(id, true); break;
    case "collapse-thread": setExpanded(id, false); break;
    case "show-path": showPath(element.dataset.path); break;
    case "timeline-toggle": toggleTimelineOpen(id); break;
    case "copy": copyText(element); break;
    case "open-file": post({ type: "openFile", text: state.files[fileIndex].path, index: editorLine(state.files[fileIndex], fileIndex) }); break;
  }
}

document.addEventListener("click", (event) => {
  // A click anywhere else closes an open dropdown.
  if (!event.target.closest(".menu-wrap") && closeMenus()) return;
  // Footnotes and headings link within the page.
  const anchor = event.target.closest('.md a[href^="#"]');
  if (anchor) {
    event.preventDefault();
    const target = document.getElementById(decodeURIComponent(anchor.getAttribute("href").slice(1)));
    if (target) target.scrollIntoView({ block: "center", behavior: "smooth" });
    return;
  }
  const actionElement = event.target.closest("[data-action]");
  // ⌥-click folds or unfolds every file, as ⌥-clicking a disclosure triangle does in Finder.
  if (actionElement && actionElement.dataset.action === "toggle-file" && event.altKey) {
    setAllCollapsed(!state.collapsed.has(state.files[Number(actionElement.dataset.f)].path));
    return;
  }
  if (actionElement) {
    handleAction(actionElement);
    return;
  }
  const row = event.target.closest("tr.line");
  // A drag that selected text is a copy, not a request to comment.
  if (!row || (!event.shiftKey && !window.getSelection().isCollapsed)) return;
  selectLine(Number(row.dataset.f), Number(row.dataset.l), event.shiftKey);
});

// Shift-click would otherwise extend a text selection across the diff.
document.addEventListener("mousedown", (event) => {
  if (event.shiftKey && event.target.closest("tr.line")) event.preventDefault();
});

document.addEventListener("keydown", (event) => {
  if (handleDiscussionKey(event)) {
    saveDraftsSoon();
    return;
  }
  if (event.key === "Escape" && closeMenus()) return;
  if (handleQuoteKey(event)) return;
  const id = event.target.id;
  const typing = event.target.closest("input, textarea, select, button, [contenteditable]");
  if (event.key === " " && !typing && !event.metaKey && !event.altKey && !event.ctrlKey && !event.shiftKey &&
      state.view === "changes" && state.files.length) {
    event.preventDefault();
    toggleCurrentFile();
    return;
  }
  if (id === "h-title-input" || id === "h-body-input") {
    if (event.key === "Enter" && (event.metaKey || id === "h-title-input")) {
      event.preventDefault();
      saveHeaderEdit();
    } else if (event.key === "Escape") {
      event.preventDefault();
      cancelHeaderEdit();
    }
    return;
  }
  if (id.startsWith("reply-")) {
    const commentId = id.slice("reply-".length);
    if (event.key === "Enter" && event.metaKey) {
      event.preventDefault();
      submitReply(commentId, true);
    } else if (event.key === "Escape") {
      event.preventDefault();
      closeReply(commentId);
    }
    return;
  }
  if (id !== "new-text" && id !== "edit-text") return;
  if (event.key === "Enter" && event.metaKey) {
    event.preventDefault();
    if (id === "new-text") saveNewComment(); else saveEdit(state.editingId);
  } else if (event.key === "Escape") {
    event.preventDefault();
    if (id === "new-text") clearSelection(); else cancelEdit();
  }
});

document.addEventListener("input", (event) => {
  handleDiscussionInput(event);
  if (event.target.classList.contains("access-toggle")) setAccess(event.target.checked ? "edit" : "readOnly");
  if (event.target.id === "new-text") state.draftText = event.target.value;
  if (event.target.id.startsWith("reply-")) state.replyDrafts[event.target.id.slice("reply-".length)] = event.target.value;
  if (event.target.id === "new-text" || event.target.id.startsWith("reply-")) saveDraftsSoon();
});

document.getElementById("main").addEventListener("scroll", trackCurrentFile, { passive: true });

// Images and folds above the notification's event move it after it was scrolled to.
const eventObserver = new ResizeObserver(alignEvent);
for (const id of ["pr-header", "timeline"]) eventObserver.observe(document.getElementById(id));
for (const type of ["pointerdown", "wheel", "keydown"]) document.addEventListener(type, releaseEvent, { passive: true });

// Avatars that fail to load leave the initial underneath.
document.addEventListener("error", (event) => {
  if (event.target.tagName === "IMG" && event.target.closest(".avatar")) event.target.remove();
}, true);

setInterval(refreshTimes, 60 * 1000);

post({ type: "ready" });
