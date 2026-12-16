"use strict";

// MARK: - Markdown (a safe subset: everything is escaped, links must be http(s) or mailto)

const LIST_ITEM = /^(\s*)([-*+]|\d{1,9}[.)])\s+(.*)$/;
const FENCE = /^\s*(```+|~~~+)/;
const TABLE_RULE = /^\s*\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?\s*$/;

function safeURL(url) {
  return /^(https?:|mailto:)/i.test(url);
}

function indentOf(line) {
  return line.length - line.trimStart().length;
}

function isTableStart(lines, i) {
  return lines[i].includes("|") && i + 1 < lines.length && lines[i + 1].includes("-") && TABLE_RULE.test(lines[i + 1]);
}

function isBlockStart(lines, i) {
  const line = lines[i];
  return FENCE.test(line) || /^\s{0,3}#{1,6}\s/.test(line) || /^\s{0,3}>/.test(line) || LIST_ITEM.test(line) ||
    /^\s{0,3}([-*_])(\s*\1){2,}\s*$/.test(line) || isTableStart(lines, i);
}

const UNSAFE_TAGS = "script, style, iframe, frame, object, embed, form, link, meta, base, textarea, select, button";
const URL_ATTRIBUTES = new Set(["href", "src", "srcset", "poster", "action", "formaction", "xlink:href", "background"]);

// GitHub's own rendering (bodyHTML), already sanitized there; this drops anything that could run or navigate here anyway.
function cleanGitHubHTML(html) {
  const template = document.createElement("template");
  template.innerHTML = html;
  for (const element of template.content.querySelectorAll(UNSAFE_TAGS)) element.remove();
  for (const element of template.content.querySelectorAll("*")) {
    if (element.tagName === "INPUT" && element.type !== "checkbox") { element.remove(); continue; }
    for (const { name, value } of [...element.attributes]) {
      const lower = name.toLowerCase();
      if (lower.startsWith("on") || (URL_ATTRIBUTES.has(lower) && !safeURL(value.trim()) && !value.startsWith("#"))) element.removeAttribute(name);
    }
    if (element.tagName === "INPUT") element.disabled = true;
    if (MEDIA_TAGS.has(element.tagName) && element.hasAttribute("src")) element.src = mediaSource(element.getAttribute("src"));
    if (element.tagName === "A" && githubAssetID(element.getAttribute("href"))) element.href = githubAssetPage(element.getAttribute("href"));
  }
  return template.innerHTML;
}

// Images uploaded from this page, shown from memory until GitHub serves them.
const localImages = new Map();

const GITHUB_ASSET = /^https:\/\/(?:private-user-images\.githubusercontent\.com\/\d+\/\d+-|github\.com\/user-attachments\/assets\/)([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})(?=[.?#/]|$)/i;

// The id of a GitHub attachment, from its upload URL or the signed one in bodyHTML, which expires in five minutes.
function githubAssetID(url) {
  const match = GITHUB_ASSET.exec(url || "");
  return match ? match[1].toLowerCase() : null;
}

const MEDIA_TAGS = new Set(["IMG", "VIDEO", "SOURCE"]);

// Attachments load through the app, which fetches them with gh's token; the page has no GitHub sign-in.
function mediaSource(url) {
  if (localImages.has(url)) return localImages.get(url);
  const id = githubAssetID(url);
  return id ? `lgtm-asset://${id}` : url;
}

// A link to an attachment points at its upload URL, which never expires, rather than the signed copy.
function githubAssetPage(url) {
  const id = githubAssetID(url);
  return id ? `https://github.com/user-attachments/assets/${id}` : url;
}

function renderMarkdown(source) {
  return renderBlocks(source.replace(/<!--[\s\S]*?-->/g, "").replace(/\r\n?/g, "\n").split("\n"));
}

function renderBlocks(lines) {
  const out = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    let match;
    if (!line.trim()) {
      i++;
    } else if ((match = FENCE.exec(line))) {
      const body = [];
      for (i++; i < lines.length && !lines[i].trim().startsWith(match[1]); i++) body.push(lines[i]);
      i++;
      out.push(`<pre><code>${escapeHTML(body.join("\n"))}</code></pre>`);
    } else if ((match = /^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$/.exec(line))) {
      out.push(`<h${match[1].length}>${inline(match[2])}</h${match[1].length}>`);
      i++;
    } else if (/^\s{0,3}([-*_])(\s*\1){2,}\s*$/.test(line)) {
      out.push("<hr>");
      i++;
    } else if (/^\s{0,3}>/.test(line)) {
      const quoted = [];
      for (; i < lines.length && /^\s{0,3}>/.test(lines[i]); i++) quoted.push(lines[i].replace(/^\s{0,3}> ?/, ""));
      out.push(`<blockquote>${renderBlocks(quoted)}</blockquote>`);
    } else if (isTableStart(lines, i)) {
      i = renderTable(lines, i, out);
    } else if (LIST_ITEM.test(line)) {
      i = renderList(lines, i, out);
    } else {
      const paragraph = [line.trim()];
      for (i++; i < lines.length && lines[i].trim() && !isBlockStart(lines, i); i++) paragraph.push(lines[i].trim());
      out.push(`<p>${inline(paragraph.join("\n"))}</p>`);
    }
  }
  return out.join("");
}

function tableCells(line) {
  let row = line.trim();
  if (row.startsWith("|")) row = row.slice(1);
  if (row.endsWith("|") && !row.endsWith("\\|")) row = row.slice(0, -1);
  return row.split(/(?<!\\)\|/).map((cell) => cell.trim().replace(/\\\|/g, "|"));
}

function tableCellHTML(tag, text, align) {
  return `<${tag}${align ? ` style="text-align:${align}"` : ""}>${inline(text)}</${tag}>`;
}

function renderTable(lines, start, out) {
  const head = tableCells(lines[start]);
  const aligns = tableCells(lines[start + 1]).map((rule) =>
    rule.startsWith(":") && rule.endsWith(":") ? "center" : rule.endsWith(":") ? "right" : rule.startsWith(":") ? "left" : "");
  const rows = [];
  let i = start + 2;
  for (; i < lines.length && lines[i].trim() && lines[i].includes("|"); i++) {
    const cells = tableCells(lines[i]);
    rows.push(`<tr>${head.map((_, index) => tableCellHTML("td", cells[index] || "", aligns[index])).join("")}</tr>`);
  }
  out.push(`<table><thead><tr>${head.map((text, index) => tableCellHTML("th", text, aligns[index])).join("")}</tr></thead>` +
    `<tbody>${rows.join("")}</tbody></table>`);
  return i;
}

function renderList(lines, start, out) {
  const first = LIST_ITEM.exec(lines[start]);
  const baseIndent = first[1].length;
  const ordered = /\d/.test(first[2]);
  const items = [];
  let loose = false;
  let i = start;
  while (i < lines.length) {
    const match = LIST_ITEM.exec(lines[i]);
    if (!match || match[1].length !== baseIndent || /\d/.test(match[2]) !== ordered) break;
    const contentIndent = baseIndent + match[2].length + 1;
    const body = [match[3]];
    for (i++; i < lines.length; i++) {
      const next = lines[i];
      if (!next.trim()) {
        const following = lines.slice(i + 1).find((l) => l.trim());
        if (following === undefined || indentOf(following) <= baseIndent) break;
        loose = true;
        body.push("");
        continue;
      }
      const nested = LIST_ITEM.exec(next);
      if (nested && nested[1].length <= baseIndent) break;
      if (!nested && indentOf(next) <= baseIndent && isBlockStart(lines, i)) break;
      body.push(next.slice(Math.min(indentOf(next), contentIndent)));
    }
    items.push(body);
  }
  const html = items.map((body) => listItemHTML(body, loose)).join("");
  const number = parseInt(first[2], 10);
  out.push(ordered ? `<ol${number !== 1 ? ` start="${number}"` : ""}>${html}</ol>` : `<ul>${html}</ul>`);
  return i;
}

function listItemHTML(body, loose) {
  const task = /^\[([ xX])\]\s+/.exec(body[0]);
  if (task) body[0] = body[0].slice(task[0].length);
  let content = renderBlocks(body);
  if (!loose) content = content.replace(/^<p>([\s\S]*?)<\/p>/, "$1");
  const box = task ? `<input type="checkbox" disabled${task[1] === " " ? "" : " checked"}> ` : "";
  return `<li${task ? ` class="task"` : ""}>${box}${content}</li>`;
}

// Code spans and links are stashed behind \0 markers so emphasis rules can't reach into them.
function stashHTML(stash, html) {
  return `\u0000${stash.push(html) - 1}\u0000`;
}

function inline(text) {
  const stash = [];
  let html = text.replace(/(`+)([^`]|[^`][\s\S]*?[^`])\1(?!`)/g,
    (_, ticks, code) => stashHTML(stash, `<code>${escapeHTML(code.trim())}</code>`));
  html = escapeHTML(html);
  html = html.replace(/!\[([^\]]*)\]\(([^)\s]+)[^)]*\)/g, (whole, alt, url) =>
    safeURL(url) ? stashHTML(stash, `<a href="${githubAssetPage(url)}"><img src="${mediaSource(url)}" alt="${alt}"></a>`) : whole);
  html = html.replace(/\[([^\]]*)\]\(([^)\s]+)[^)]*\)/g, (whole, label, url) =>
    safeURL(url) ? stashHTML(stash, `<a href="${url}">${label || url}</a>`) : whole);
  html = html.replace(/(^|[\s(])(https?:\/\/[^\s<)]*[^\s<).,;:!?])/g,
    (_, before, url) => before + stashHTML(stash, `<a href="${url}">${url}</a>`));
  html = html.replace(/(\*\*|__)(?=\S)([\s\S]*?\S)\1/g, "<strong>$2</strong>");
  html = html.replace(/(^|[^\w*])\*(?=\S)([^*]*?\S)\*(?![\w*])/g, "$1<em>$2</em>");
  html = html.replace(/(^|[^\w])_(?=\S)([^_]*?\S)_(?!\w)/g, "$1<em>$2</em>");
  html = html.replace(/~~(?=\S)([\s\S]*?\S)~~/g, "<del>$1</del>");
  html = html.replace(/\n/g, "<br>");
  // A link label may hold a stashed code span, so expand until no marker is left.
  for (let pass = 0; pass < 3 && /\u0000\d+\u0000/.test(html); pass++) html = html.replace(/\u0000(\d+)\u0000/g, (_, index) => stash[Number(index)]);
  return html;
}
