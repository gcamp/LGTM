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
    selection: state.selection,
    draftText: state.draftText,
  };
}

function saveViewState() {
  if (state.key) post({ type: "viewState", state: JSON.stringify(viewState()) });
}

function restoreViewState(saved, version) {
  state.collapsed = new Set(saved ? saved.collapsed : []);
  state.seenPaths = new Set(saved ? saved.seen : []);
  // Line indices only mean something in the diff they were taken from.
  const sameDiff = saved && saved.version === version;
  state.selection = sameDiff ? saved.selection : null;
  state.draftText = sameDiff ? saved.draftText || "" : "";
}

window.lgtm = {
  render(doc) {
    const main = document.getElementById("main");
    const switching = doc.key !== state.key;
    const saved = switching && doc.viewState ? JSON.parse(doc.viewState) : null;
    if (switching) {
      saveViewState();
      restoreViewState(saved, doc.version);
      state.header = null;
      state.editingHeader = false;
      state.replyOpen = new Set();
      state.replyDrafts = {};
      state.expanded = new Set();
      state.timeline = null;
      state.timelineOpen = new Set();
      resetDiscussion();
      renderHeader();
      renderTimeline();
    } else {
      state.selection = null;
      state.draftText = "";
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
    if (state.selection && !state.files[state.selection.file]) state.selection = null;
    collapseLargeFiles();
    renderAll();
    renderConversation();
    main.scrollTop = scroll;
    publishOutline();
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
};
