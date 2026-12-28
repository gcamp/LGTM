"use strict";

// MARK: - Readiness summary, at the top of the Overview

// The expanded cell, "checks" or "approvals", and the check groups the user folded.
const readiness = { panel: null, folded: new Set() };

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
  // GitHub merges a stack all or none, so there is nothing to merge until the PRs below are ready. The Mac's merge sheet
  // says what each waits for; the iPhone has none.
  if (can.merge && !conv.isDraft && stackBlockedBelow(conv).length) {
    if (!PHONE) buttons += `<button data-action="pr-merge" title="What keeps the stack from merging (⇧⌘M)">View merge status</button>`;
  } else if (can.merge && !conv.isDraft) {
    const below = stackOpenBelow(conv);
    const label = below ? `Merge ${below + 1} pull requests…` : "Merge pull request…";
    const help = below ? "Merge it with the open PRs below it in its stack, all or none (⇧⌘M)" : "Merge with the repo’s method (⇧⌘M)";
    buttons += `<button class="${tone === "success" ? "primary" : ""}" data-action="pr-merge" title="${help}">${label}</button>`;
  }
  const panel = readiness.panel === "checks" ? checksPanelHTML(conv) : readiness.panel === "approvals" ? approvalsPanelHTML(conv) : "";
  return `<div class="readiness"><div class="rd-top"><span class="rd-icon ${tone}"><span>${octicon(icon)}</span></span>` +
    `<div class="rd-text"><b>${title}</b>${detail ? `<span>${detail}</span>` : ""}</div><div class="rd-actions">${buttons}</div></div>` +
    `<div class="rd-cells">${checksCellHTML(conv)}${commentsCellHTML(conv)}${approvalsCellHTML(conv)}</div>${panel}</div>`;
}

// The open PRs below this one in its stack, which merging it merges too.
function stackOpenBelow(conv) {
  return stackBelow(conv).filter((entry) => entry.state === "OPEN").length;
}

// The PRs below it that can't merge yet, which `mergeStateStatus` leaves out.
function stackBlockedBelow(conv) {
  return stackBelow(conv).filter((entry) => entry.blocker);
}

function stackBelow(conv) {
  const entries = (conv.stack && conv.stack.entries) || [];
  return entries.slice(0, Math.max(entries.findIndex((entry) => entry.url === conv.url), 0));
}

function stackBlockedStatus(blocked) {
  const links = blocked.map((entry) => `<button class="link" data-action="open-pr" data-url="${escapeHTML(entry.url)}" title="${escapeHTML(entry.title)}">#${entry.number}</button>`);
  const names = links.length > 1 ? `${links.slice(0, -1).join(", ")} and ${links[links.length - 1]}` : links[0];
  return ["danger", "x", "Blocked by a downstack pull request", `Resolve the issues in ${names} before merging this pull request.`];
}

function checkCounts(conv) {
  const counts = { failed: 0, pending: 0, passed: 0, skipped: 0, requiredFailed: 0 };
  for (const check of conv.checks || []) {
    counts[check.state]++;
    if (check.state === "failed" && check.required) counts.requiredFailed++;
  }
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
  const blocked = stackBlockedBelow(conv);
  if (blocked.length && ["CLEAN", "HAS_HOOKS", "UNSTABLE"].includes(conv.mergeStateStatus)) return stackBlockedStatus(blocked);
  if (conv.mergeStateStatus === "CLEAN" || conv.mergeStateStatus === "HAS_HOOKS") return ["success", "check", "Ready to merge", "No action needed."];
  if (conv.mergeStateStatus === "UNSTABLE") return ["success", "check", "Ready to merge", "Some optional checks failed, but nothing blocks merging."];
  if (conv.reviewDecision === "CHANGES_REQUESTED") return ["danger", "x", "Changes requested", "Address the requested changes before merging."];
  if (checks.requiredFailed) return ["danger", "x", "Checks failing", "Fix the failing required checks."];
  if (checks.failed) return ["danger", "x", "Checks failing", `${plural(checks.failed, "check")} failed.`];
  if (conv.mergeStateStatus === "BEHIND") return ["attention", "clock", "Required to update", "Update your branch with the base branch before merging."];
  if (conv.reviewDecision === "REVIEW_REQUIRED") return ["attention", "clock", "Approval required", "Request an approving review before this can merge."];
  if (checks.pending) return ["attention", "clock", "Checks in progress", `${plural(checks.pending, "check")} haven’t finished yet.`];
  if (conv.mergeStateStatus === "BLOCKED") return ["danger", "x", "Merging is blocked", "Required checks or reviews are missing."];
  return ["neutral", "clock", "Checking mergeability…", ""];
}

function cellHTML(key, action, title, detail, segments, trailing) {
  const shown = segments.filter(([count]) => count > 0);
  const bar = shown.length ? shown.map(([count, tone]) => `<span class="${tone}" style="flex: ${count}"></span>`).join("") : `<span class="empty" style="flex: 1"></span>`;
  return `<button class="rd-cell${readiness.panel === key ? " on" : ""}" data-action="${action}" data-panel="${key}">` +
    `<span class="rd-label"><b>${title}</b>${detail ? `<span>${detail}</span>` : ""}<span class="spacer"></span>${octicon(trailing, 14)}</span>` +
    `<span class="rd-bar">${bar}</span></button>`;
}

function checksCellHTML(conv) {
  const c = checkCounts(conv);
  const detail = c.requiredFailed ? `${c.requiredFailed} required failing` : c.failed ? `${c.failed} failing` : c.pending ? `${c.pending} in progress` : "";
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
  // As on GitHub, the approval the branch still needs stands for whoever was asked to give it.
  const pending = required ? 0 : requested;
  const detail = changes ? `${changes} requested changes` : required ? "1 still required" : pending ? `${pending} pending` : "";
  return cellHTML("approvals", "rd-toggle", "Approvals", detail,
    [[approved, "success"], [changes, "danger"], [pending, "neutral"], [required ? 1 : 0, "neutral"]],
    readiness.panel === "approvals" ? "chevron-down" : "chevron-right");
}

const CHECK_GROUPS = {
  failed: ["x-circle-fill", "danger", "failing"], pending: ["dot-fill", "attention", "in progress"],
  passed: ["check", "success", "successful"], skipped: ["skip", "neutral", "skipped"],
};

// GitHub's checks list: one foldable group per outcome, each row with its trigger, timing and whether it's required.
function checksPanelHTML(conv) {
  const checks = conv.checks || [];
  if (!checks.length) return `<div class="rd-panel"><div class="rd-empty">No checks ran on this pull request.</div></div>`;
  const groups = Object.keys(CHECK_GROUPS).map((state) => {
    const members = checks.filter((check) => check.state === state);
    if (!members.length) return "";
    const folded = readiness.folded.has(state);
    const head = `<button class="rd-group" data-action="rd-fold" data-state="${state}" aria-expanded="${!folded}">` +
      `${members.length} ${CHECK_GROUPS[state][2]} ${members.length === 1 ? "check" : "checks"}${octicon(folded ? "chevron-right" : "chevron-down", 12)}</button>`;
    return head + (folded ? "" : members.map(checkRowHTML).join(""));
  }).join("");
  return `<div class="rd-panel">${groups}</div>`;
}

function checkRowHTML(check) {
  const [icon, tone] = CHECK_GROUPS[check.state] || CHECK_GROUPS.pending;
  const logo = check.logo && safeURL(check.logo) ? `<img class="rd-logo" src="${escapeHTML(check.logo)}" alt="">` : `<span class="rd-logo"></span>`;
  const event = check.event ? ` <span class="rd-event">(${escapeHTML(check.event)})</span>` : "";
  const meta = checkMeta(check);
  const required = check.required ? `<span class="rd-required">Required</span>` : "";
  const link = check.url && safeURL(check.url) ? `<a class="gh" href="${escapeHTML(check.url)}">Details</a>` : "";
  return `<div class="rd-row rd-check"><span class="rd-glyph ${tone}">${octicon(icon)}</span>${logo}` +
    `<span class="name" title="${escapeHTML(check.name)}">${escapeHTML(check.name)}${event}` +
    `${meta ? ` <span class="rd-meta">${escapeHTML(meta)}</span>` : ""}</span>${required}${link}</div>`;
}

// "Failing after 1m", "Successful in 7s", or a commit status's own description.
function checkMeta(check) {
  if (check.description) return check.description;
  const ran = check.startedAt && check.completedAt ? checkDuration(check.completedAt - check.startedAt) : "";
  switch (check.state) {
    case "failed": return ran ? `Failing after ${ran}` : "Failing";
    case "passed": return ran ? `Successful in ${ran}` : "Successful";
    case "skipped": return "Skipped";
    default: return check.startedAt ? `Started ${relativeTime(check.startedAt)}` : "Queued";
  }
}

function checkDuration(ms) {
  const seconds = Math.max(Math.round(ms / 1000), 0);
  if (seconds < 60) return `${seconds}s`;
  const minutes = Math.floor(seconds / 60);
  return minutes < 60 ? `${minutes}m` : `${Math.floor(minutes / 60)}h ${minutes % 60}m`;
}

const VERDICT_ROWS = {
  REQUESTED: ["dot-fill", "attention", "Awaiting review"], APPROVED: ["check", "success", "Approved"],
  APPROVAL_RECOMMENDED: ["check", "neutral", "Recommended approval"],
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
