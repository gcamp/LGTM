"use strict";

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
