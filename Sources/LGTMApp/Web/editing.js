"use strict";

// github.com's Markdown composer behaviors: formatting shortcuts, list continuation on Return, and pasting a URL over a selection.
// Loaded before actions.js so its keydown listener runs first.

const URL_PATTERN = /^https?:\/\/[^\s<>]+$/;
// Indentation, then a bullet or number with its delimiter, then an optional task box.
const COMPOSER_LIST_ITEM = /^(\s*)(?:([-*+])|(\d+)([.)]))(\s+)(\[[ xX]\](?:\s+|$))?/;
const QUOTE_ITEM = /^(\s*(?:>\s?)+)/;
const LINE_FORMATS = {
  quote: { test: /^\s*>\s?/, marker: () => "> " },
  bullet: { test: /^\s*[-*+]\s+(?!\[[ xX]\])/, marker: () => "- " },
  numbered: { test: /^\s*\d+[.)]\s+/, marker: (index) => `${index + 1}. ` },
};

let pastePlain = false;

function isMarkdownBox(element) {
  if (!element || element.tagName !== "TEXTAREA") return false;
  return isCommentBox(element) || element.classList.contains("reply-text") ||
    ["h-body-input", "new-text", "edit-text"].includes(element.id);
}

// Replaces start…end through the editing commands so ⌘Z undoes it; they also fire the `input` event.
function replaceText(field, start, end, text, selectStart, selectEnd) {
  field.focus();
  field.setSelectionRange(start, end);
  const done = start === end && !text ? true : document.execCommand(text ? "insertText" : "delete", false, text);
  if (!done) {
    field.setRangeText(text, start, end, "end");
    field.dispatchEvent(new Event("input", { bubbles: true }));
  }
  field.setSelectionRange(selectStart, selectEnd);
}

// MARK: - Inline formatting

function toggleWrap(field, prefix, suffix) {
  const { selectionStart: start, selectionEnd: end, value } = field;
  const selected = value.slice(start, end);
  if (start >= prefix.length && value.slice(start - prefix.length, start) === prefix && value.slice(end, end + suffix.length) === suffix) {
    replaceText(field, start - prefix.length, end + suffix.length, selected, start - prefix.length, end - prefix.length);
    return;
  }
  if (selected.length >= prefix.length + suffix.length && selected.startsWith(prefix) && selected.endsWith(suffix)) {
    const inner = selected.slice(prefix.length, selected.length - suffix.length);
    replaceText(field, start, end, inner, start, start + inner.length);
    return;
  }
  // Like github.com, whitespace at the selection's edges stays outside the markers.
  const lead = selected.trim() ? /^\s*/.exec(selected)[0] : "";
  const trail = selected.trim() ? /\s*$/.exec(selected)[0] : "";
  const inner = selected.slice(lead.length, selected.length - trail.length);
  const innerStart = start + lead.length + prefix.length;
  replaceText(field, start, end, lead + prefix + inner + suffix + trail, innerStart, innerStart + inner.length);
}

function toggleCode(field) {
  const { selectionStart: start, selectionEnd: end, value } = field;
  const selected = value.slice(start, end);
  if (!selected.includes("\n")) { toggleWrap(field, "`", "`"); return; }
  const fenced = /^```[^\n]*\n([\s\S]*)\n```$/.exec(selected);
  if (fenced) { replaceText(field, start, end, fenced[1], start, start + fenced[1].length); return; }
  if (value.slice(start - 4, start) === "```\n" && value.slice(end, end + 4) === "\n```") {
    replaceText(field, start - 4, end + 4, selected, start - 4, end - 4);
    return;
  }
  const trailing = selected.endsWith("\n");
  const body = trailing ? selected.slice(0, -1) : selected;
  const before = start > 0 && value[start - 1] !== "\n" ? "\n" : "";
  const after = trailing || (end < value.length && value[end] !== "\n") ? "\n" : "";
  const bodyStart = start + before.length + 4;
  replaceText(field, start, end, `${before}\`\`\`\n${body}\n\`\`\`${after}`, bodyStart, bodyStart + body.length);
}

// `[selection](url)` with "url" selected, or `[](url)` with the caret in the brackets when the selection is the URL.
function insertLink(field) {
  const { selectionStart: start, selectionEnd: end, value } = field;
  const selected = value.slice(start, end);
  if (URL_PATTERN.test(selected.trim())) {
    replaceText(field, start, end, `[](${selected.trim()})`, start + 1, start + 1);
    return;
  }
  const urlStart = start + selected.length + 3;
  replaceText(field, start, end, `[${selected}](url)`, urlStart, urlStart + 3);
}

// MARK: - Line formatting

// The whole lines the selection touches; a selection ending just after a newline leaves the next line out.
function selectedLines(field) {
  const { selectionStart: start, value } = field;
  let end = field.selectionEnd;
  if (end > start && value[end - 1] === "\n") end--;
  const from = value.lastIndexOf("\n", start - 1) + 1;
  const newline = value.indexOf("\n", end);
  return { from, to: newline < 0 ? value.length : newline };
}

function toggleLinePrefix(field, kind) {
  const format = LINE_FORMATS[kind];
  const { selectionStart: start, selectionEnd: end, value } = field;
  const { from, to } = selectedLines(field);
  const lines = value.slice(from, to).split("\n");
  const filled = lines.filter((line) => line.trim());
  const removing = filled.length > 0 && filled.every((line) => format.test.test(line));
  let count = 0;
  const changed = lines.map((line) => {
    if (removing) return line.replace(format.test, (match) => /^\s*/.exec(match)[0]);
    if (!line.trim() && lines.length > 1) return line;
    const stripped = kind === "quote" ? line : line.replace(COMPOSER_LIST_ITEM, "$1");
    const indent = /^\s*/.exec(stripped)[0];
    return indent + format.marker(count++) + stripped.slice(indent.length);
  });
  const text = changed.join("\n");
  if (start === end) {
    const caret = Math.max(from, start + changed[0].length - lines[0].length);
    replaceText(field, from, to, text, caret, caret);
  } else {
    replaceText(field, from, to, text, from, from + text.length);
  }
}

// MARK: - Lists

// The marker the next line gets after `line`, or null when `line` isn't a list item or quote.
function listMarker(line) {
  const item = COMPOSER_LIST_ITEM.exec(line);
  if (item) {
    const [marker, indent, bullet, number, delimiter, space, task] = item;
    const next = bullet || `${Number(number) + 1}${delimiter}`;
    return { length: marker.length, next: `${indent}${next}${space}${task ? "[ ] " : ""}` };
  }
  const quote = QUOTE_ITEM.exec(line);
  return quote ? { length: quote[1].length, next: quote[1] } : null;
}

function continueList(field) {
  const { selectionStart: start, value } = field;
  const from = value.lastIndexOf("\n", start - 1) + 1;
  const newline = value.indexOf("\n", start);
  const line = value.slice(from, newline < 0 ? value.length : newline);
  const marker = listMarker(line);
  if (!marker || start < from + marker.length) return false;
  if (!line.slice(marker.length).trim()) {
    replaceText(field, from, from + line.length, "", from, from);
    return true;
  }
  const text = "\n" + marker.next;
  replaceText(field, start, start, text, start + text.length, start + text.length);
  return true;
}

// Tab and ⇧Tab move list items in and out by two spaces; elsewhere Tab keeps moving focus.
function indentList(field, outdent) {
  const { selectionStart: start, selectionEnd: end, value } = field;
  const { from, to } = selectedLines(field);
  const lines = value.slice(from, to).split("\n");
  if (!lines.every((line) => COMPOSER_LIST_ITEM.test(line))) return false;
  const changed = lines.map((line) => outdent ? line.replace(/^ {1,2}/, "") : "  " + line);
  if (changed.every((line, index) => line === lines[index])) return true;
  const text = changed.join("\n");
  if (start === end) {
    const caret = Math.max(from, start + changed[0].length - lines[0].length);
    replaceText(field, from, to, text, caret, caret);
  } else {
    replaceText(field, from, to, text, from, from + text.length);
  }
  return true;
}

// MARK: - Events

// github.com's bindings: ⌘B, ⌘I, ⌘E, ⌘K, ⌘⇧. quote, ⌘⇧8 bullets, ⌘⇧7 numbers.
function handleFormattingKey(event, field) {
  if (!event.metaKey || event.ctrlKey || event.altKey) return false;
  if (!event.shiftKey) {
    const key = event.key.toLowerCase();
    if (key === "b") toggleWrap(field, "**", "**");
    else if (key === "i") toggleWrap(field, "_", "_");
    else if (key === "e") toggleCode(field);
    else if (key === "k") insertLink(field);
    else return false;
    return true;
  }
  const kind = { Period: "quote", Digit8: "bullet", Digit7: "numbered" }[event.code];
  if (!kind) return false;
  toggleLinePrefix(field, kind);
  return true;
}

function handleEditingKey(event) {
  const field = event.target;
  if (!isMarkdownBox(field) || event.isComposing || event.keyCode === 229) return;
  if (event.metaKey && event.key.toLowerCase() === "v") { pastePlain = event.shiftKey; return; }
  let handled = handleFormattingKey(event, field);
  if (!handled && !event.metaKey && !event.ctrlKey && !event.altKey && !document.getElementById("suggest-menu")) {
    if (event.key === "Enter" && !event.shiftKey && field.selectionStart === field.selectionEnd) handled = continueList(field);
    else if (event.key === "Tab") handled = indentList(field, event.shiftKey);
  }
  if (handled) event.preventDefault();
}

// A URL pasted over a selection links it, unless it was ⌘⇧V or the selection is itself a URL.
function handleEditingPaste(event) {
  const field = event.target;
  const plain = pastePlain;
  pastePlain = false;
  if (!isMarkdownBox(field) || plain || field.selectionStart === field.selectionEnd) return;
  const data = event.clipboardData;
  if (!data || (data.files && data.files.length)) return;
  const url = data.getData("text/plain").trim();
  const selected = field.value.slice(field.selectionStart, field.selectionEnd);
  if (!URL_PATTERN.test(url) || URL_PATTERN.test(selected.trim())) return;
  event.preventDefault();
  const text = `[${selected}](${url})`;
  const start = field.selectionStart;
  replaceText(field, start, field.selectionEnd, text, start + text.length, start + text.length);
}

document.addEventListener("keydown", handleEditingKey);
document.addEventListener("paste", handleEditingPaste);
