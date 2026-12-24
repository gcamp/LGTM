"use strict";

// The Changes view: the patch parsed, syntax-colored and rendered with the review's comments and threads.

// MARK: - Parsing

function parsePatch(text) {
  const files = [];
  let file = null;
  let oldLine = 0, newLine = 0;
  for (const raw of text.split("\n")) {
    if (raw.startsWith("diff --git ")) {
      const names = /^diff --git a\/(.*) b\/(.*)$/.exec(raw);
      file = { path: names ? names[2] : raw.slice(11), oldPath: names ? names[1] : null, status: "M", binary: false,
               lines: [], chars: 0, adds: 0, dels: 0, keyIndex: new Map(), inHunk: false, lang: null,
               nextOld: 1, nextNew: 1, source: null, waiting: null };
      files.push(file);
      continue;
    }
    if (!file) continue;
    const hunk = /^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/.exec(raw);
    if (hunk) {
      file.inHunk = true;
      const oldCount = Number(hunk[2] ?? 1), newCount = Number(hunk[4] ?? 1);
      // An empty side's start names the line before the hunk.
      oldLine = Number(hunk[1]) + (oldCount ? 0 : 1);
      newLine = Number(hunk[3]) + (newCount ? 0 : 1);
      file.lines.push({ kind: "hunk", text: raw, gapStart: file.nextNew, gapEnd: newLine - 1, offset: oldLine - newLine });
      file.nextOld = oldLine + oldCount;
      file.nextNew = newLine + newCount;
    } else if (!file.inHunk) {
      parseFileHeader(file, raw);
    } else if (raw[0] === "+") {
      addLine(file, { kind: "add", text: raw.slice(1), old: null, new: newLine, key: "n" + newLine++ });
      file.adds++;
    } else if (raw[0] === "-") {
      addLine(file, { kind: "del", text: raw.slice(1), old: oldLine, new: null, key: "o" + oldLine++ });
      file.dels++;
    } else if (raw[0] === " ") {
      addLine(file, { kind: "ctx", text: raw.slice(1), old: oldLine++, new: newLine, key: "n" + newLine++ });
    } else if (raw[0] === "\\") {
      file.lines.push({ kind: "note", text: raw });
    }
  }
  for (const f of files) {
    f.lang = languageFor(f.path);
    if (mayContinue(f)) f.lines.push({ kind: "hunk", tail: true, text: "", gapStart: f.nextNew, gapEnd: null, offset: f.nextOld - f.nextNew });
  }
  return files;
}

// Git shows 3 lines of context, so fewer after the last change means the file ends there.
function mayContinue(file) {
  if (!file.inHunk || file.binary || file.status === "A" || file.status === "D") return false;
  let trailing = 0;
  for (let i = file.lines.length - 1; i >= 0 && file.lines[i].kind === "ctx"; i--) trailing++;
  return trailing >= 3;
}

function parseFileHeader(file, raw) {
  if (raw.startsWith("new file mode")) file.status = "A";
  else if (raw.startsWith("deleted file mode")) file.status = "D";
  else if (raw.startsWith("rename from ")) { file.status = "R"; file.oldPath = raw.slice(12); }
  else if (raw.startsWith("rename to ")) file.path = raw.slice(10);
  else if (raw.startsWith("Binary files")) file.binary = true;
  else if (raw.startsWith("+++ ") && raw !== "+++ /dev/null") file.path = stripPrefix(raw.slice(4));
  else if (raw.startsWith("--- ") && raw !== "--- /dev/null") file.oldPath = stripPrefix(raw.slice(4));
}

function stripPrefix(path) {
  return /^[ab]\//.test(path) ? path.slice(2) : path;
}

function addLine(file, line) {
  file.keyIndex.set(line.key, file.lines.length);
  file.chars += line.text.length;
  file.lines.push(line);
}

// The patch only starts these files; their counts are for the whole diff.
function applyCuts(cuts) {
  for (const { index, adds, dels } of cuts) Object.assign(state.files[index], { adds, dels });
}

// MARK: - Expanding context

// A hunk row hides new-side lines gapStart…gapEnd (null past the last hunk until the file loads); old = new + offset.
const EXPAND_STEP = 20;

function hiddenCount(gap) {
  return gap.gapEnd == null ? Infinity : gap.gapEnd - gap.gapStart + 1;
}

function expandGap(fileIndex, lineIndex, direction) {
  const file = state.files[fileIndex];
  const gap = file.lines[lineIndex];
  withSource(file, () => {
    const { gapStart, gapEnd } = gap;
    if (direction === "down") revealLines(file, gap, gapStart, Math.min(gapEnd, gapStart + EXPAND_STEP - 1));
    else if (direction === "up") revealLines(file, gap, Math.max(gapStart, gapEnd - EXPAND_STEP + 1), gapEnd);
    else revealLines(file, gap, gapStart, gapEnd);
  });
}

// The file at the diff's tip comes from Swift once; `change` runs when it is here.
function withSource(file, change) {
  if (file.source) return changeLines(file, [change]);
  if (file.waiting) return file.waiting.push(change);
  file.waiting = [change];
  post({ type: "source", text: file.path, id: String(state.version) });
}

function sourceDone(result) {
  if (result.key !== state.key || result.id !== String(state.version)) return;
  const file = state.files.find((f) => f.path === result.path);
  if (!file || !file.waiting) return;
  const waiting = file.waiting;
  file.waiting = null;
  if (result.text == null) return;
  file.source = result.text.split("\n");
  if (file.source[file.source.length - 1] === "") file.source.pop();
  const tail = file.lines.find((line) => line.tail);
  if (tail) tail.gapEnd = file.source.length;
  if (tail && hiddenCount(tail) <= 0) file.lines.splice(file.lines.indexOf(tail), 1);
  changeLines(file, waiting);
}

// Runs changes to a file's rows, keeping the comment selection on the same lines.
function changeLines(file, changes) {
  const index = state.files.indexOf(file);
  const selection = state.selection && state.selection.file === index ? selectionKeys() : null;
  for (const change of changes) change();
  file.keyIndex = new Map(file.lines.flatMap((line, i) => (line.key ? [[line.key, i]] : [])));
  if (selection) state.selection = resolveSelection(selection);
  rerenderFileKeepingFocus(index);
  publishOutline();
}

function gapContaining(file, line) {
  return file.lines.find((row) => row.kind === "hunk" && row.gapStart <= line && (row.gapEnd == null || line <= row.gapEnd));
}

// Shows lines from…to of the gap, leaving a hunk row above and below for what stays hidden.
function revealLines(file, gap, from, to) {
  const at = file.lines.indexOf(gap);
  from = Math.max(from, gap.gapStart);
  to = Math.min(to, gap.gapEnd);
  if (at < 0 || from > to) return;
  const revealed = [];
  for (let n = from; n <= to; n++) {
    revealed.push({ kind: "ctx", text: file.source[n - 1] ?? "", old: n + gap.offset, new: n, key: "n" + n });
  }
  const keepAbove = from > gap.gapStart, keepBelow = to < gap.gapEnd;
  const rows = [];
  if (keepAbove && keepBelow) rows.push({ kind: "hunk", text: "", gapStart: gap.gapStart, gapEnd: from - 1, offset: gap.offset });
  else if (keepAbove) rows.push(Object.assign(gap, { gapEnd: from - 1 }));
  rows.push(...revealed);
  if (keepBelow) rows.push(Object.assign(gap, { gapStart: to + 1 }));
  file.lines.splice(at, 1, ...rows);
}

// Comments left on expanded lines expand them again in a new render.
function revealCommentedLines() {
  for (const comment of state.comments) {
    const end = /^n(\d+)$/.exec(comment.endKey || "");
    const file = end && state.files.find((f) => f.path === comment.path && !f.keyIndex.has(comment.endKey));
    const endLine = end && Number(end[1]);
    if (!file || !gapContaining(file, endLine)) continue;
    const start = /^n(\d+)$/.exec(comment.startKey || "");
    withSource(file, () => revealCommentLines(file, start ? Number(start[1]) : endLine, endLine));
  }
}

function revealCommentLines(file, start, end) {
  const gap = gapContaining(file, end);
  if (gap) revealLines(file, gap, start, end);
}

// Lock files GitHub folds as generated, besides any `*.lock`; the repo's linguist-generated wins either way.
const LOCK_FILES = new Set([
  "package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "packages.lock.json", "Package.resolved",
  "Cartfile.resolved", "go.sum", "gradle.lockfile",
]);

function isGenerated(path) {
  if (Object.hasOwn(state.generated, path)) return state.generated[path];
  const name = path.slice(path.lastIndexOf("/") + 1);
  return LOCK_FILES.has(name) || /\.lockb?$/.test(name);
}

// GitHub's "Load diff": a large file's rows render once asked for. Unfolding a generated one already asks.
function awaitsLoad(file) {
  if (state.loaded.has(file.path) || isGenerated(file.path)) return false;
  return file.adds + file.dels > LARGE_FILE_LINES || file.chars > LARGE_FILE_CHARS;
}

function loadFile(index) {
  state.loaded.add(state.files[index].path);
  rerenderFileKeepingFocus(index);
}

// Generated files start folded, as on GitHub; big ones show, and only a huge diff folds what comes past its budget.
function collapseDefaultFiles() {
  let total = 0;
  for (const file of state.files) {
    const generated = isGenerated(file.path);
    if (!generated && !awaitsLoad(file)) total += file.lines.length;
    if (state.seenPaths.has(file.path)) continue;
    state.seenPaths.add(file.path);
    if (generated || total > BIG_TOTAL_LINES) state.collapsed.add(file.path);
  }
}

// MARK: - Syntax coloring (keyword level, one line at a time)

const KEYWORDS = {
  c: "alignas alignof auto bool break case catch char class const constexpr consteval constinit continue co_await co_return co_yield decltype default delete do double else enum explicit export extern false float for friend goto if inline int long mutable namespace new noexcept nullptr operator override final private protected public return short signed sizeof static static_assert static_cast dynamic_cast reinterpret_cast const_cast struct switch template this thread_local throw true try typedef typeid typename union unsigned using virtual void volatile while size_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t uint64_t #include #define #if #ifdef #ifndef #endif #else #elif #pragma #undef",
  swift: "actor any as associatedtype async await break case catch class continue default defer deinit didSet do else enum extension fallthrough false fileprivate final for func get guard if import in init inout internal is lazy let mutating nil nonisolated open operator override private protocol public repeat rethrows return self Self set some static struct subscript super switch throw throws true try typealias var weak where while willSet",
  py: "and as assert async await break class continue def del elif else except False finally for from global if import in is lambda None nonlocal not or pass raise return self True try while with yield",
  ts: "abstract any as async await boolean break case catch class const constructor continue debugger declare default delete do else enum export extends false finally for from function get if implements import in instanceof interface let new null number of private protected public readonly return set static string super switch this throw true try type typeof undefined var void while yield",
  hash: "",
};
const KEYWORD_SETS = Object.fromEntries(Object.entries(KEYWORDS).map(([lang, words]) => [lang, new Set(words.split(" "))]));
const SLASH_TOKENS = /(\/\/.*$|\/\*.*?(?:\*\/|$)|"(?:[^"\\]|\\.)*"?|'(?:[^'\\]|\\.)*'?|`(?:[^`\\]|\\.)*`?|\b\d[\w.]*|[#@]?[A-Za-z_]\w*)/g;
const HASH_TOKENS = /(#.*$|"(?:[^"\\]|\\.)*"?|'(?:[^'\\]|\\.)*'?|\b\d[\w.]*|[A-Za-z_]\w*)/g;
const EXTENSIONS = {
  c: "c cc cpp cxx h hh hpp hxx ipp inl m mm java kt kts go rs cs djinni",
  swift: "swift",
  py: "py pyi",
  ts: "ts tsx js jsx mjs cjs",
  hash: "sh zsh bash cmake rb toml yml yaml",
};
const LANGUAGE_BY_EXTENSION = new Map(
  Object.entries(EXTENSIONS).flatMap(([lang, list]) => list.split(" ").map((ext) => [ext, lang])));

function languageFor(path) {
  const name = path.split("/").pop();
  if (name === "CMakeLists.txt") return "hash";
  const dot = name.lastIndexOf(".");
  return dot < 0 ? null : LANGUAGE_BY_EXTENSION.get(name.slice(dot + 1).toLowerCase()) || null;
}

function highlight(text, lang) {
  if (!lang || text.length > 2000) return escapeHTML(text);
  const pattern = lang === "py" || lang === "hash" ? HASH_TOKENS : SLASH_TOKENS;
  let html = "", last = 0;
  pattern.lastIndex = 0;
  for (let match = pattern.exec(text); match; match = pattern.exec(text)) {
    html += escapeHTML(text.slice(last, match.index)) + tokenHTML(match[0], lang);
    last = match.index + match[0].length;
  }
  return html + escapeHTML(text.slice(last));
}

function tokenHTML(token, lang) {
  const first = token[0];
  const hashComments = lang === "py" || lang === "hash";
  let cls = null;
  if (token.startsWith("//") || token.startsWith("/*") || (first === "#" && hashComments)) cls = "com";
  else if (first === '"' || first === "'" || first === "`") cls = "str";
  else if (first >= "0" && first <= "9") cls = "nu";
  else if (KEYWORD_SETS[lang].has(token)) cls = "kw";
  else if (first === "@" || (first >= "A" && first <= "Z" && !hashComments)) cls = "ty";
  return cls ? `<span class="${cls}">${escapeHTML(token)}</span>` : escapeHTML(token);
}

function escapeHTML(text) {
  return String(text).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}

// "1 check", "2 checks".
function plural(n, word) {
  return `${n} ${word}${n === 1 ? "" : "s"}`;
}

// MARK: - Comments

function commentLocation(comment) {
  if (comment.newStart != null) return `${comment.path}:${range(comment.newStart, comment.newEnd)}`;
  if (comment.oldStart != null) return `${comment.path}:${range(comment.oldStart, comment.oldEnd)} (removed)`;
  return comment.path;
}

function range(start, end) {
  return end == null || end === start ? String(start) : `${start}-${end}`;
}

function fileIndexOf(comment) {
  return state.files.findIndex((file) => file.path === comment.path && file.keyIndex.has(comment.endKey));
}

function applyThreads(payload) {
  if (!payload) return;
  state.comments = payload.comments || state.comments;
  for (const comment of state.comments) state.loaded.add(comment.path);
  state.threads = payload.threads || {};
  state.overall = payload.overall || [];
  state.destination = payload.destination || "claude";
  state.access = payload.access || null;
  // The review sheet may have flipped it; open reply boxes in the diff don't re-render for that.
  document.querySelectorAll(".access-toggle").forEach((box) => { box.checked = state.access === "edit"; });
}

// What a file's comment rows show, to re-render only the files a thread update touched.
function fileSignatures() {
  return state.files.map((file) => JSON.stringify(state.comments.filter((c) => c.path === file.path)
    .map((c) => [c.id, c.shortId, !!c.sentAt, !!c.resolved, c.text, state.threads[c.id] || [], c.sentAt ? "" : state.destination])));
}

function rerenderFileKeepingFocus(index) {
  const active = document.activeElement;
  const section = document.getElementById("file-" + index);
  const focusId = active && active.id && section && section.contains(active) ? active.id : null;
  const caret = focusId && active.selectionStart != null ? [active.selectionStart, active.selectionEnd] : null;
  rerenderFile(index);
  const element = focusId && document.getElementById(focusId);
  if (!element) return;
  element.focus();
  if (caret) element.setSelectionRange(caret[0], caret[1]);
}

function commentFromSelection(text) {
  const { file: fileIndex, start, end } = state.selection;
  const file = state.files[fileIndex];
  const rows = file.lines.slice(start, end + 1).filter((line) => line.key);
  const newLines = rows.filter((line) => line.new != null).map((line) => line.new);
  const oldLines = rows.filter((line) => line.old != null).map((line) => line.old);
  const removedOnly = !newLines.length && oldLines.length > 0;
  return {
    id: "c" + Date.now().toString(36) + Math.random().toString(36).slice(2, 8),
    path: file.path,
    startKey: rows[0].key,
    endKey: rows[rows.length - 1].key,
    newStart: newLines.length ? Math.min(...newLines) : null,
    newEnd: newLines.length ? Math.max(...newLines) : null,
    oldStart: removedOnly ? Math.min(...oldLines) : null,
    oldEnd: removedOnly ? Math.max(...oldLines) : null,
    lines: rows.map((line) => SIGNS[line.kind] + line.text),
    text,
  };
}

// MARK: - Rendering

function renderAll() {
  const empty = state.key && state.patchLoaded && !state.files.length ? `<div class="no-changes">No changes — the branch matches its base.</div>` : "";
  document.getElementById("files").innerHTML = state.files.map(fileHTML).join("") + empty;
}

function rerenderFile(index) {
  const section = document.getElementById("file-" + index);
  if (section) section.outerHTML = fileHTML(state.files[index], index);
}

// GitHub's five blocks: the share of added lines in green, removed in red.
function diffstatHTML(adds, dels) {
  const total = adds + dels;
  const added = total ? Math.round((5 * adds) / total) : 0;
  const removed = total ? 5 - added : 0;
  const blocks = [...Array(5)].map((_, i) => `<span class="${i < added ? "a" : i < added + removed ? "d" : ""}"></span>`);
  return `<span class="diffstat" title="${adds + dels} lines changed">${blocks.join("")}</span>`;
}

function fileHTML(file, index) {
  const collapsed = state.collapsed.has(file.path);
  const commentCount = state.comments.filter((c) => c.path === file.path).length;
  const renamed = file.status === "R" && file.oldPath ? `<span class="muted">${escapeHTML(file.oldPath)} →</span> ` : "";
  const badge = commentCount ? `<span class="badge">${plural(commentCount, "comment")}</span>` : "";
  const generated = isGenerated(file.path) ? `<span class="badge" title="Folded by default, as GitHub does">Generated</span>` : "";
  return `<section class="file${collapsed ? " collapsed" : ""}" id="file-${index}">
    <div class="file-header" data-action="toggle-file" data-f="${index}">
      <span class="chevron">${octicon("triangle-down")}</span><span class="status-${file.status}">${file.status}</span>
      <span class="path">${renamed}${PHONE ? splitPathHTML(file.path) : escapeHTML(file.path)}</span>${copyPathHTML(file)}${badge}<span class="spacer"></span>
      ${openFileHTML(file, index)}${generated}
      <span class="add-count">+${file.adds}</span><span class="del-count">−${file.dels}</span>${diffstatHTML(file.adds, file.dels)}
    </div>
    ${collapsed ? "" : fileBodyHTML(file, index)}
  </section>`;
}

// The phone puts the directory on its own line, so the name doesn't break mid-word beside the counts.
function splitPathHTML(path) {
  const slash = path.lastIndexOf("/") + 1;
  return `<span class="dir">${slashBreaksHTML(path.slice(0, slash))}</span>${escapeHTML(path.slice(slash))}`;
}

// A path that wraps after its slashes before anywhere else.
function slashBreaksHTML(path) {
  return path.split("/").map(escapeHTML).join("/<wbr>");
}

// Shown on hover, right after the path as GitHub does.
function copyPathHTML(file) {
  return `<span class="file-tools"><button class="icon-btn copy" data-action="copy" data-copy="${escapeHTML(file.path)}" title="Copy path">${octicon("copy")}</button></span>`;
}

// Shown on hover: opens the file where the comment selection is, else at its first change.
function openFileHTML(file, index) {
  if (file.status === "D" || state.diffless) return "";
  return `<span class="file-tools"><button class="icon-btn" data-action="open-file" data-f="${index}" title="Open in editor">${octicon("code")}</button></span>`;
}

function editorLine(file, fileIndex) {
  const lines = file.lines;
  const selected = state.selection && state.selection.file === fileIndex ? lines[state.selection.end] : null;
  const line = selected && selected.new != null ? selected : lines.find((l) => l.kind === "add") || lines.find((l) => l.new != null);
  return line ? line.new : null;
}

function fileBodyHTML(file, fileIndex) {
  if (file.binary) return `<div class="empty-file">Binary file not shown</div>`;
  if (!file.lines.length) return `<div class="empty-file">No content changes</div>`;
  if (awaitsLoad(file)) {
    return `<div class="large-file"><button data-action="load-file" data-f="${fileIndex}">Load diff</button>` +
      `<div>Large diffs are not rendered by default.</div></div>`;
  }
  const commentsByEnd = new Map();
  for (const comment of state.comments) {
    if (comment.path !== file.path || !file.keyIndex.has(comment.endKey)) continue;
    if (!commentsByEnd.has(comment.endKey)) commentsByEnd.set(comment.endKey, []);
    commentsByEnd.get(comment.endKey).push(comment);
  }
  const selection = state.selection && state.selection.file === fileIndex ? state.selection : null;
  const rows = [];
  file.lines.forEach((line, lineIndex) => {
    if (line.kind === "hunk") {
      rows.push(`<tr class="hunk"><td class="expander" colspan="${NUM_COLUMNS}">${expandersHTML(line, fileIndex, lineIndex)}</td>` +
        `<td class="code">${escapeHTML(line.text)}</td></tr>`);
      return;
    }
    if (line.kind === "note") {
      rows.push(`<tr class="${line.kind}">${numCellsHTML(line)}<td class="code">${escapeHTML(line.text)}</td></tr>`);
      return;
    }
    const selected = selection && lineIndex >= selection.start && lineIndex <= selection.end ? " selected" : "";
    rows.push(`<tr class="line ${line.kind}${selected}" data-f="${fileIndex}" data-l="${lineIndex}">` +
      numCellsHTML(line) +
      `<td class="code"><span class="sign">${SIGNS[line.kind]}</span>${highlight(line.text, file.lang)}</td></tr>`);
    const comments = commentsByEnd.get(line.key) || [];
    const showEditor = selection && lineIndex === selection.end;
    if (comments.length || showEditor) {
      const cards = comments.map(commentHTML).join("") + (showEditor ? newCommentHTML() : "");
      rows.push(`<tr class="comment-row"><td colspan="${NUM_COLUMNS + 1}">${cards}</td></tr>`);
    }
  });
  return `<table class="diff"><colgroup>${`<col class="c-num">`.repeat(NUM_COLUMNS)}<col></colgroup>` +
    `<tbody>${rows.join("")}</tbody></table>`;
}

// The phone has room for one line number: the new side's, or the old side's on a removed line.
const NUM_COLUMNS = PHONE ? 1 : 2;

function numCellsHTML(line) {
  if (PHONE) return `<td class="num">${line.new ?? line.old ?? ""}</td>`;
  return `<td class="num">${line.old ?? ""}</td><td class="num">${line.new ?? ""}</td>`;
}

// GitHub's buttons: all of a short gap at once, else 20 lines below the hunk above or above the hunk below.
function expandersHTML(gap, fileIndex, lineIndex) {
  const hidden = hiddenCount(gap);
  if (hidden <= 0) return "";
  if (gap.tail) return expanderHTML("down", fileIndex, lineIndex);
  if (hidden <= EXPAND_STEP) return expanderHTML("all", fileIndex, lineIndex);
  const down = gap.gapStart > 1 ? expanderHTML("down", fileIndex, lineIndex) : "";
  return down + expanderHTML("up", fileIndex, lineIndex);
}

const EXPANDERS = { down: ["fold-down", "Expand down"], up: ["fold-up", "Expand up"], all: ["unfold", "Expand all"] };

function expanderHTML(direction, fileIndex, lineIndex) {
  const [icon, title] = EXPANDERS[direction];
  return `<button class="expand" data-action="expand" data-dir="${direction}" data-f="${fileIndex}" data-l="${lineIndex}" ` +
    `title="${title}">${octicon(icon)}</button>`;
}

function commentHTML(comment) {
  if (comment.sentAt) return threadHTML(comment);
  if (comment.id === state.editingId) {
    return `<div class="comment" id="c-${comment.id}">
      <div class="meta"><span>${idLabel(comment)}${escapeHTML(commentLocation(comment))}</span></div>
      <textarea id="edit-text">${escapeHTML(comment.text)}</textarea>
      <div class="actions"><button data-action="cancel-edit">Cancel</button>
        <button class="primary" data-action="save-edit" data-id="${comment.id}">Save</button></div>
    </div>`;
  }
  return `<div class="comment" id="c-${comment.id}">
    <div class="meta"><span>${idLabel(comment)}${escapeHTML(commentLocation(comment))}${destinationTag()}</span>
      <span><button class="link" data-action="edit" data-id="${comment.id}">Edit</button>
      <button class="link danger" data-action="delete" data-id="${comment.id}">Delete</button></span></div>
    <div class="text">${escapeHTML(comment.text)}</div>
  </div>`;
}

// Where the next send takes a pending comment: the Claude session, or GitHub as a review comment.
function destinationTag() {
  return state.destination === "github"
    ? `<span class="tag pending dest github" title="Posted as a review comment when you submit the review">pending · GitHub review</span>`
    : `<span class="tag pending dest" title="Sent to the Claude session with your review">pending · for Claude</span>`;
}

function idLabel(comment) {
  return comment.shortId ? `<span class="cid">${escapeHTML(comment.shortId)}</span>` : "";
}

function threadLink(action, label, id) {
  return `<button class="link" data-action="${action}" data-id="${id}">${label}</button>`;
}

function threadHTML(comment) {
  const id = comment.id;
  const messages = state.threads[id] || [];
  const location = `${idLabel(comment)}${escapeHTML(commentLocation(comment))}`;
  const resolve = resolveThreadButton(comment.resolved, comment.resolved ? "unresolve" : "resolve", id);
  if (comment.resolved && !state.expanded.has(id)) {
    const count = messages.length ? ` · ${messages.length} repl${messages.length > 1 ? "ies" : "y"}` : "";
    return `<div class="comment thread resolved" id="c-${id}">
      <div class="meta"><span>${location}<span class="tag resolved">resolved</span>${count}</span>
        <span class="tools">${threadLink("expand-thread", "Show", id)}${resolve}</span></div>
      <div class="summary">${escapeHTML(comment.text.split("\n")[0])}</div>
    </div>`;
  }
  const hide = comment.resolved ? threadLink("collapse-thread", "Hide", id) : "";
  const sendQueued = messages.some((message) => message.pending)
    ? threadLink("send-reply", "Send Queued Replies", id) : "";
  return `<div class="comment thread${comment.resolved ? " resolved" : ""}" id="c-${id}">
    <div class="meta"><span>${location}</span><span class="tools">${hide}${resolve}</span></div>
    <div class="text">${escapeHTML(comment.text)}</div>
    ${messages.length ? `<div class="msgs">${messages.map(messageHTML).join("")}</div>` : ""}
    ${state.replyOpen.has(id) ? replyBoxHTML(id) : `<div class="actions">${sendQueued}${threadLink("reply", "Reply", id)}</div>`}
  </div>`;
}

function messageHTML(message) {
  const claude = message.author === "claude";
  const time = message.time ? ` · ${escapeHTML(message.time)}` : "";
  const queued = message.pending ? ` · <span class="queued">queued for the next send</span>` : "";
  const commits = (message.commits || []).length
    ? ` · ${message.commits.map((sha) => `<code>${escapeHTML(sha)}</code>`).join(" ")}` : "";
  const remove = message.pending
    ? `<span><button class="link danger" data-action="delete-reply" data-id="${escapeHTML(message.id)}">Delete</button></span>` : "";
  const body = claude ? `<div class="md">${renderMarkdown(message.body)}</div>` : `<div class="text">${escapeHTML(message.body)}</div>`;
  return `<div class="msg ${claude ? "claude" : "you"}">
    <div class="meta"><span><b>${claude ? "Claude" : "You"}</b>${time}${queued}${commits}</span>${remove}</div>${body}
  </div>`;
}

// `lead` replaces Cancel, for the conversation's box that stays open as GitHub's does.
function replyBoxHTML(id, lead = `<span class="spacer"></span><button data-action="cancel-reply" data-id="${id}">Cancel</button>`) {
  return `<textarea id="reply-${id}" class="reply-text" placeholder="Reply to Claude${PHONE ? "" : " (⌘↩ sends immediately)"}">${escapeHTML(state.replyDrafts[id] || "")}</textarea>
    <div class="actions">${accessToggleHTML()}${lead}
      <button data-action="queue-reply" data-id="${id}" title="Include this reply the next time you send a review to Claude">Add to Review</button>
      <button class="primary" data-action="send-reply-now" data-id="${id}">Send Reply Immediately</button></div>`;
}

// The review sheet's "Let Claude make changes", shared by every reply box of the review.
function accessToggleHTML() {
  if (!state.access) return "";
  return `<label class="access" title="On: Claude fixes what the reply asks with new commits. Off: Claude only answers, without touching the code.">
    <input type="checkbox" class="access-toggle"${state.access === "edit" ? " checked" : ""}> Let Claude make changes</label>`;
}

// The thread id of the main conversation, whose replies are on no comment; ReviewModel.overallThreadID.
const OVERALL = "overall";

function renderConversation() {
  const element = document.getElementById("conversation");
  if (!state.key || !state.overall.length) {
    element.innerHTML = "";
    return;
  }
  const sendQueued = state.overall.some((message) => message.pending) ? threadLink("send-reply", "Send Queued Replies", OVERALL) : "";
  const focused = document.activeElement && document.activeElement.id === "reply-" + OVERALL ? document.activeElement : null;
  const caret = focused ? [focused.selectionStart, focused.selectionEnd] : null;
  element.innerHTML = `<div class="conv-title">Conversation</div>${state.overall.map(messageHTML).join("")}` +
    replyBoxHTML(OVERALL, `${sendQueued}<span class="spacer"></span>`);
  // Claude's replies re-render the box; keep the user typing where they were.
  if (caret) {
    const box = document.getElementById("reply-" + OVERALL);
    box.focus();
    box.setSelectionRange(...caret);
  }
}

function newCommentHTML() {
  return `<div class="comment">
    <textarea id="new-text" placeholder="${state.destination === "github" ? "Review comment for GitHub" : "Comment for Claude"}${PHONE ? "" : " (⌘↩ saves; shift-click another line for a range)"}">${escapeHTML(state.draftText)}</textarea>
    <div class="actions">${destinationTag()}<span class="spacer"></span><button data-action="cancel-new">Cancel</button>
      <button class="primary" data-action="save-new">${state.destination === "github" ? "Add review comment" : "Comment"}</button></div>
  </div>`;
}
