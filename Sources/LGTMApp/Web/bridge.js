"use strict";

// The page's state and the bridge to Swift: `window.lgtm` is called from DiffPage, `post` answers it.

const BIG_FILE_LINES = 1500;
const BIG_TOTAL_LINES = 12000;
const SIGNS = { add: "+", del: "-", ctx: " " };

const state = {
  key: null,              // review shown; view state is saved per key when switching
  version: null,
  files: [],
  comments: [],
  collapsed: new Set(),
  seenPaths: new Set(),
  selection: null,        // { file, start, end }: line indices within one file
  editingId: null,        // comment being edited in place
  draftText: "",          // new-comment text, kept while the selection moves
  header: null,
  editingHeader: false,
  currentFile: -1,
  threads: {},            // comment id → messages (Claude's replies and the user's follow-ups)
  overall: [],            // messages that belong to no comment
  replyOpen: new Set(),   // threads whose reply box is open
  replyDrafts: {},        // unsaved reply text per thread
  expanded: new Set(),    // resolved threads shown in full
  patchLoaded: false,     // false while the Conversation view shows before the diff arrives
  view: "changes",        // or "conversation", which shows the timeline instead of the diff
  scrolls: { changes: 0, conversation: 0 },
  timeline: null,         // the PR's GitHub conversation, newest first
  timelineOpen: new Set(), // resolved threads, long bodies and commit lists the user expanded
  destination: "claude",  // where pending comments go: "claude", or "github" as a PR review
  diffless: false,        // an inbox thread: review threads don't lead to a diff
};

// MARK: - Bridge

function post(message) {
  const handlers = window.webkit && window.webkit.messageHandlers;
  if (handlers && handlers.lgtm) handlers.lgtm.postMessage(JSON.stringify(Object.assign({ key: state.key }, message)));
}

function publishComments() {
  post({ type: "comments", comments: state.comments });
  publishOutline();
}

function publishOutline() {
  const files = state.files.map((f) => ({ path: f.path, oldPath: f.oldPath, status: f.status, adds: f.adds, dels: f.dels }));
  const outdated = state.comments.filter((c) => fileIndexOf(c) < 0).map((c) => c.id);
  post({ type: "outline", files, outdated });
}

function viewState() {
  const main = document.getElementById("main");
  return {
    version: state.version,
    scrollTop: state.view === "changes" ? main.scrollTop : state.scrolls.changes,
    collapsed: [...state.collapsed],
    seen: [...state.seenPaths],
    selection: selectionKeys(),
    draftText: state.draftText,
    replyDrafts: state.replyDrafts,
    replyOpen: [...state.replyOpen],
    github: discussionDrafts(),
  };
}

function saveViewState() {
  if (state.key) post({ type: "viewState", state: JSON.stringify(viewState()) });
}

// Typing saves the drafts too, so Swift can keep them across a quit.
let draftSaveTimer = null;
function saveDraftsSoon() {
  clearTimeout(draftSaveTimer);
  draftSaveTimer = setTimeout(saveViewState, 500);
}

function restoreViewState(saved) {
  state.collapsed = new Set(saved ? saved.collapsed : []);
  state.seenPaths = new Set(saved ? saved.seen : []);
  state.draftText = saved ? saved.draftText || "" : "";
  state.replyDrafts = saved && saved.replyDrafts ? saved.replyDrafts : {};
  state.replyOpen = new Set(saved && saved.replyOpen ? saved.replyOpen : []);
}

// The comment selection by file path and line keys, which outlive a new version of the diff; indices don't.
function selectionKeys() {
  const selection = state.selection;
  const file = selection && state.files[selection.file];
  if (!file || !file.lines[selection.start] || !file.lines[selection.end]) return null;
  return { path: file.path, startKey: file.lines[selection.start].key, endKey: file.lines[selection.end].key };
}

function resolveSelection(keys) {
  if (!keys || !keys.path) return null;
  const file = state.files.findIndex((f) => f.path === keys.path);
  const lines = file >= 0 ? state.files[file].keyIndex : null;
  if (!lines || !lines.has(keys.startKey) || !lines.has(keys.endKey)) return null;
  return { file, start: lines.get(keys.startKey), end: lines.get(keys.endKey) };
}

window.lgtm = {
  render(doc) {
    const main = document.getElementById("main");
    const switching = doc.key !== state.key;
    const saved = switching && doc.viewState ? JSON.parse(doc.viewState) : null;
    // A new version of the same diff keeps the selection and every draft.
    const selection = switching ? saved && saved.selection : selectionKeys();
    if (switching) {
      saveViewState();
      restoreViewState(saved);
      state.header = null;
      state.editingHeader = false;
      state.expanded = new Set();
      state.timeline = null;
      state.timelineOpen = new Set();
      resetDiscussion(saved && saved.github);
      renderHeader();
      renderTimeline();
    }
    const diffScroll = switching ? (saved ? saved.scrollTop : 0) : state.view === "changes" ? main.scrollTop : state.scrolls.changes;
    const scroll = state.view === "changes" ? diffScroll : switching ? 0 : main.scrollTop;
    state.scrolls = { changes: diffScroll, conversation: scroll };
    state.key = doc.key;
    state.version = doc.version;
    state.diffless = !!doc.diffless;
    document.body.classList.toggle("diffless", state.diffless);
    state.patchLoaded = doc.patch != null;
    state.files = parsePatch(doc.patch || "");
    state.comments = doc.comments || [];
    applyThreads(doc.threads);
    state.editingId = null;
    state.currentFile = -1;
    state.selection = resolveSelection(selection);
    collapseLargeFiles();
    renderAll();
    renderConversation();
    main.scrollTop = scroll;
    publishOutline();
    revealCommentedLines();
    trackCurrentFile();
  },
  clear() {
    saveViewState();
    Object.assign(state, { key: null, version: null, files: [], comments: [], header: null, editingHeader: false,
      threads: {}, overall: [], timeline: null });
    renderHeader();
    renderTimeline();
    renderAll();
    renderConversation();
  },
  // Swift owns which comments exist once sent, their ids and the conversation; only changed files re-render.
  setThreads(payload) {
    if (payload.key !== state.key) return;
    const before = fileSignatures();
    applyThreads(payload);
    const after = fileSignatures();
    after.forEach((signature, index) => { if (signature !== before[index]) rerenderFileKeepingFocus(index); });
    revealCommentedLines();
    renderConversation();
    publishOutline();
  },
  setHeader(header) {
    if (header.key !== state.key) return;
    state.header = header;
    // Claude may rewrite the record while the user edits; the edit wins until saved or cancelled.
    if (!state.editingHeader) renderHeader();
  },
  editHeader() {
    if (!state.header || state.header.editable === false) return;
    document.getElementById("main").scrollTop = 0;
    startHeaderEdit();
  },
  jumpToFile(index) { jumpToFile(index); },
  jumpToComment(id) { jumpToComment(id); },
  stepFile(delta) {
    if (!state.files.length) return;
    const next = Math.min(state.files.length - 1, Math.max(0, currentFileIndex() + delta));
    jumpToFile(next);
  },
  stepComment(delta) { stepComment(delta); },
  setAllCollapsed(collapsed) { setAllCollapsed(collapsed); },
  deleteComment(id) { deleteComment(id); },
  setView(view) { setView(view); },
  setTimeline(doc) {
    if (doc.key !== state.key) return;
    state.timeline = doc;
    renderTimeline();
    // The description's reactions come with the conversation.
    if (!state.editingHeader) renderHeader();
  },
  actionDone(result) { actionDone(result); },
  uploadDone(result) { uploadDone(result); },
  previewDone(result) { previewDone(result); },
  mentionsDone(result) { mentionsDone(result); },
  sourceDone(result) { sourceDone(result); },
};
