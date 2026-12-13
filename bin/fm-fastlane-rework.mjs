#!/usr/bin/env node
// Render a worker's rework instructions from the published Lookout fastlane reviews of one PR.
//
// bin/fm-fastlane-rework.sh owns the command line and fetches the pull request from GitHub; this
// module owns how a published fastlane review is read and what the instructions say. Its rule is
// that nothing the reviews said is dropped on the way to the worker:
//   - every disagreed decision, with every reviewer note on it;
//   - every asked decision, as a question to answer on its thread with no code change;
//   - every remark on any other decision, since a remark can carry a new requirement;
//   - every drafted comment, on a line or folded into the review body;
//   - Lookout's notes and every other line of the body, verbatim;
//   - the reply-then-resolve rule for each thread, with each thread's id.
//
// A published fastlane review is a submitted, undismissed review whose body has a line starting
// "<!-- lookout-fastlane:". The instructions render one of them first, at the highest priority: the
// review named with --review, or else the newest by submission time, GitHub's list order breaking a
// tie. Every earlier fastlane review of the PR follows, newest first, at lower priority: the first
// review wins where they conflict, and an item on a decision it does not address still has to be
// handled. A fastlane review newer than the named one is left to its own instructions.
//
// Lookout publishes a fastlane review as: an outcome line and that marker, a "**Decisions**" table
// with one verdict per decision, one "🧭 **Decision <n>, "<title>":** <words>" entry per reviewer
// note kept in the body, then optional "**Notes**" and "**Additional notes**" lists of
// "- `<where>` — <text>". A reviewer note on a decision with a range on the diff posts on that line
// instead, led by "🧭 Decision <n>, "<title>": " or "🧭 I disagree with decision <n>, "<title>": ".
// Any other inline comment of the review is a drafted comment. A verdict word this reader does not
// know keeps its decision and every note on it, under remarks.
//
// CLI: node fm-fastlane-rework.mjs --pr <github-pr-url> --out-dir <dir> [--review <id>] < graphql.json
// Reads the GraphQL response bin/fm-fastlane-rework.sh asks for, writes
// <dir>/fastlane-rework-<review-id>.md for the review rendered first, never overwriting, and prints
// its path.
// Exit 0 written · 1 unreadable input or write failure · 2 usage · 3 no published fastlane review,
// or none with the given id · 4 the file for that review already exists.

import { realpathSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const MARKER = /(^|\n)<!-- lookout-fastlane:/;
const COMPASS = "\u{1F9ED}";
const LEAD = new RegExp(`^${COMPASS}\\s*(?:\\*\\*)?(I disagree with decision|Decision)\\s+(\\d+),\\s*"([^"]*)":(?:\\*\\*)?[ \\t]*([\\s\\S]*)$`, "iu");
const ORPHAN = new RegExp(`^${COMPASS}[ \\t]?(.*)$`, "u");
const ROW = /^\|\s*(\d+)\s*\|(.*)\|([^|]*)\|\s*$/;
const LOCATED = /^`([^`]*)`\s*—\s*([\s\S]*)$/u;

// A pending review is the reader's own unsent draft and a dismissed one was withdrawn.
export function isFastlaneReview(review) {
  return !!review && review.state !== "PENDING" && review.state !== "DISMISSED" && MARKER.test(String(review.body ?? ""));
}

// Every published fastlane review, newest first: a later submission is newer, and GitHub's list
// order, oldest first, breaks a tie.
export function fastlaneReviews(reviews) {
  const list = (Array.isArray(reviews) ? reviews : [])
    .map((review, index) => ({ review, index }))
    .filter(({ review }) => isFastlaneReview(review));
  const at = (x) => String(x.review.submittedAt ?? "");
  list.sort((a, b) => (at(a) < at(b) ? 1 : at(a) > at(b) ? -1 : b.index - a.index));
  return list.map(({ review }) => review);
}

// "disagreed" is checked before "agreed", which it contains.
export function verdictKind(text) {
  const t = String(text ?? "").toLowerCase();
  if (/disagree|challenge/.test(t)) return "disagreed";
  if (/\bask/.test(t)) return "asked";
  if (/\bagree/.test(t)) return "agreed";
  if (/matter/.test(t)) return "indifferent";
  return "other";
}

// A reviewer note led by its decision, as Lookout posts it on a line or folds it into the body.
export function parseDecisionLead(text) {
  const m = LEAD.exec(String(text ?? "").trim());
  if (!m) return null;
  return { number: Number(m[2]), title: m[3], text: m[4].trim(), disagree: /disagree/i.test(m[1]) };
}

export function parseReviewBody(body) {
  const out = { summary: [], decisions: [], remarks: [], notes: [], folded: [], other: [] };
  let section = "head";
  let current = null;
  const lines = String(body ?? "").replace(/\r\n?/g, "\n").split("\n");
  for (const line of lines) {
    let m;
    if (/^\*\*Decisions\*\*/.test(line)) { section = "decisions"; current = null; continue; }
    if (/^\*\*Notes\*\*/.test(line)) { section = "notes"; current = null; continue; }
    if (/^\*\*Additional notes\*\*/.test(line)) { section = "folded"; current = null; continue; }
    if ((m = ORPHAN.exec(line))) {
      const lead = parseDecisionLead(line);
      current = lead ? { number: lead.number, title: lead.title, text: lead.text } : { number: null, title: "", text: m[1] };
      out.remarks.push(current);
      section = "remarks";
      continue;
    }
    if (/^>\s*⚠/u.test(line)) { section = "other"; current = null; out.other.push(line); continue; }
    if (section === "head") {
      if (/^<!--\s*lookout-fastlane:/.test(line) || /^\*\*Fastlane review:/.test(line)) continue;
      out.summary.push(line);
    } else if (section === "decisions") {
      if ((m = ROW.exec(line))) {
        const cell = m[2].trim();
        out.decisions.push({
          number: Number(m[1]),
          title: cell.replace(/\s*\*\(inferred\)\*$/, "").replace(/\\\|/g, "|"),
          inferred: /\*\(inferred\)\*$/.test(cell),
          verdict: m[3].trim(),
          kind: verdictKind(m[3]),
        });
      } else if (/^\|\s*#\s*\|/.test(line) || /^\|[\s|:-]+\|\s*$/.test(line)) {
        continue;
      } else if (line.trim()) {
        out.other.push(line);
      }
    } else if (section === "remarks") {
      current.text += `\n${line}`;
    } else if (section === "notes" || section === "folded") {
      const list = section === "notes" ? out.notes : out.folded;
      if ((m = /^-\s+(.*)$/.exec(line))) list.push(m[1]);
      else if (line.trim() && list.length) list[list.length - 1] += `\n${line}`;
      else if (line.trim()) out.other.push(line);
    } else if (line.trim()) {
      out.other.push(line);
    }
  }
  for (const r of out.remarks) r.text = r.text.trim();
  out.summary = trimBlankEdges(out.summary);
  return out;
}

function trimBlankEdges(lines) {
  const out = [...lines];
  while (out.length && !out[0].trim()) out.shift();
  while (out.length && !out[out.length - 1].trim()) out.pop();
  return out;
}

function located(text) {
  const m = LOCATED.exec(String(text ?? "").trim());
  return m ? { where: m[1], text: m[2].trim() } : { where: "", text: String(text ?? "").trim() };
}

// Everything the review said, grouped for the worker. `threads` maps a comment's databaseId to its
// review thread {id, isResolved}.
export function collectReview(review, threads = new Map()) {
  const body = parseReviewBody(review.body);
  const decisions = new Map();
  for (const d of body.decisions) decisions.set(d.number, { ...d, words: [] });
  const decisionFor = (number, title) => {
    if (!decisions.has(number)) decisions.set(number, { number, title, inferred: false, verdict: "not in the table", kind: "other", words: [] });
    return decisions.get(number);
  };
  const orphans = [];
  for (const r of body.remarks) {
    if (r.number === null) orphans.push(r.text);
    else decisionFor(r.number, r.title).words.push({ text: r.text, thread: null, where: "" });
  }
  const drafted = [];
  for (const c of (review.comments && review.comments.nodes) || []) {
    if (!c) continue;
    const line = c.line ?? c.originalLine;
    const where = c.path ? (line ? `${c.path}:${line}` : c.path) : "";
    const thread = threads.get(c.databaseId) || null;
    const item = { text: String(c.body ?? "").trim(), where, url: c.url || "", thread };
    const lead = parseDecisionLead(item.text);
    if (lead) decisionFor(lead.number, lead.title).words.push({ ...item, text: lead.text });
    else drafted.push(item);
  }
  for (const f of body.folded) {
    const { where, text } = located(f);
    const lead = parseDecisionLead(text);
    if (lead) decisionFor(lead.number, lead.title).words.push({ text: lead.text, where, thread: null });
    else drafted.push({ text, where, url: "", thread: null });
  }
  // Lookout states a disagreement note both under the table and on the decision's line: the copy on
  // a thread is the one to answer, so the identical body copy goes.
  const same = (s) => String(s).replace(/\s+/g, " ").trim();
  for (const d of decisions.values()) {
    const threaded = new Set(d.words.filter((w) => w.thread || w.url).map((w) => same(w.text)));
    d.words = d.words.filter((w) => w.thread || w.url || w.where || !threaded.has(same(w.text)));
  }
  const sorted = [...decisions.values()].sort((a, b) => a.number - b.number);
  return {
    decisions: sorted,
    drafted,
    notes: body.notes.map(located),
    summary: body.summary,
    orphans,
    other: body.other,
  };
}

const quote = (text) => String(text).split("\n").map((l) => (l.trim() ? `> ${l}` : ">")).join("\n");

function threadLine(item) {
  if (!item.thread) return "No thread: answer it in your closing PR comment.";
  const resolved = item.thread.isResolved ? " (already resolved)" : "";
  return `Thread${resolved}: ${item.url || "on the PR"} · id \`${item.thread.id}\``;
}

function wordsBlock(item) {
  const where = item.where ? `At \`${item.where}\`:\n\n` : "";
  return `${where}${quote(item.text || "(no words)")}\n\n${threadLine(item)}`;
}

function decisionHeading(d, h) {
  return `${h} Decision ${d.number}: "${d.title}"${d.inferred ? " (inferred by Lookout)" : ""}`;
}

// The verdict as the table words it, without its mark or its pointer below.
const verdictWords = (v) => String(v).replace(/^[^\p{L}]+/u, "").replace(/,\s*see below$/, "").trim() || "no verdict";

function tally(decisions) {
  const counts = new Map();
  for (const d of decisions) counts.set(verdictWords(d.verdict), (counts.get(verdictWords(d.verdict)) || 0) + 1);
  const order = (v) => ["agreed", "disagreed", "asked", "indifferent", "other"].indexOf(verdictKind(v));
  return [...counts.entries()]
    .sort((a, b) => order(a[0]) - order(b[0]))
    .map(([verdict, n]) => `${n} ${verdict}`)
    .join(", ");
}

const count = (decisions) => `${decisions.length} decision${decisions.length === 1 ? "" : "s"}`;

const reviewDate = (review) => String(review.submittedAt ?? "").replace(/^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}).*$/, "$1 at $2 UTC");

// The sections for one review, under headings of level `h`. An earlier review's wording defers to
// the first review, the one rendered at the top.
function reviewSections(review, threads, h, earlier) {
  const r = collectReview(review, threads);
  const out = [];
  const rework = r.decisions.filter((d) => d.kind === "disagreed");
  const asked = r.decisions.filter((d) => d.kind === "asked");
  const remarked = r.decisions.filter((d) => d.kind !== "disagreed" && d.kind !== "asked" && (d.kind === "other" || d.words.length));
  const unless = earlier ? ", unless the first review settles it otherwise" : "";

  if (rework.length) {
    out.push("", `${h} Decisions to rework`, "");
    out.push("The reviewer disagreed with these.");
    out.push(`Rework the change so it follows each note${unless}, and restate or drop the decision in the PR's Decisions section to match.`);
    for (const d of rework) {
      out.push("", decisionHeading(d, `${h}#`), "");
      if (!d.words.length) out.push(`The review gives no note for it${unless}: append \`needs-decision: decision ${d.number} was disagreed without a note\` and stop before reworking it.`);
      for (const w of d.words) out.push(wordsBlock(w), "");
    }
  }
  if (asked.length) {
    out.push("", `${h} Questions to answer, with no code change`, "");
    out.push("The reviewer asked about these instead of judging them.");
    out.push("Answer each on its thread in plain words, and change no code for it: an answer is not a rework.");
    out.push("Firstmate relays your answers to the reviewer, and the merge does not wait for a reply.");
    for (const d of asked) {
      out.push("", decisionHeading(d, `${h}#`), "");
      if (!d.words.length) out.push(`The review marks it asked but carries no question${unless}: append \`needs-decision: decision ${d.number} was asked without a question\` and stop.`);
      for (const w of d.words) out.push(wordsBlock(w), "");
    }
  }
  if (remarked.length) {
    out.push("", `${h} Remarks on other decisions`, "");
    out.push("The reviewer left these words on decisions they did not disagree with, or gave a verdict this reader does not know.");
    out.push("They are the reviewer's own words and can carry a new requirement: act on each one, and where one needs no change, reply saying why.");
    for (const d of remarked) {
      out.push("", `${decisionHeading(d, `${h}#`)} - ${verdictWords(d.verdict)}`, "");
      if (!d.words.length) out.push("The review leaves no words on it: check the verdict above and act on it.", "");
      for (const w of d.words) out.push(wordsBlock(w), "");
    }
  }
  if (r.drafted.length) {
    out.push("", `${h} Drafted comments`, "");
    out.push(`Lookout drafted ${r.drafted.length === 1 ? "this comment" : `these ${r.drafted.length} comments`} from the reviewer's verdicts.`);
    out.push("Fix each one, or reply with why it does not apply.");
    r.drafted.forEach((c, i) => {
      out.push("", `${i + 1}. ${c.where ? `\`${c.where}\`` : "On the PR"}`, "");
      out.push(quote(c.text || "(no words)"), "", threadLine(c));
    });
  }
  if (r.notes.length) {
    out.push("", `${h} Lookout's notes`, "");
    out.push("Lookout flagged these as each needing a decision of its own; the review says no answer is needed before merging.");
    out.push("Change nothing for them unless one is a bug this PR introduces, and name any you think matters in your done line.");
    for (const n of r.notes) out.push("", `- ${n.where ? `\`${n.where}\` - ` : ""}${n.text.replace(/\n/g, "\n  ")}`);
  }
  const rest = [...r.summary, ...r.orphans.map((t) => `${COMPASS} ${t}`), ...r.other].filter((l) => l.trim());
  if (rest.length) {
    out.push("", `${h} Everything else the review said`, "");
    out.push("The reviewer's other words, verbatim; act on anything they ask.");
    out.push("", quote(rest.join("\n\n")));
  }
  const handled = [...rework, ...asked, ...remarked];
  return {
    lines: out,
    decisions: r.decisions,
    asked: asked.length > 0,
    unthreaded: handled.some((d) => d.words.some((w) => !w.thread)) || r.drafted.some((c) => !c.thread),
  };
}

const byLine = (review) => (review.author && review.author.login ? ` (${review.author.login})` : "");

// `earlier` holds the PR's other fastlane reviews submitted before `review`, newest first.
export function renderRework({ prUrl, baseRef, review, earlier = [], threads }) {
  const first = reviewSections(review, threads, "##", false);
  const others = earlier.map((e) => ({ review: e, ...reviewSections(e, threads, "####", true) }));
  const when = reviewDate(review);
  const out = [];
  out.push(`# Rework from the fastlane review of ${prUrl}`);
  out.push("");
  out.push(`The reviewer${byLine(review)} published a fastlane review of your PR${when ? ` on ${when}` : ""}: ${review.url || prUrl}`);
  if (first.decisions.length) out.push(`Its verdicts: ${tally(first.decisions)} (${count(first.decisions)}).`);
  if (others.length) out.push(`The PR's ${others.length === 1 ? "earlier fastlane review follows" : `${others.length} earlier fastlane reviews follow`} at lower priority, under "Earlier fastlane reviews".`);
  out.push("Everything the review said is below, grouped by what it asks of you; work through every item.");
  out.push("The reviewer's own words come first: where a drafted comment and a reviewer note differ, follow the note.");
  out.push(...first.lines);

  if (others.length) {
    out.push("", "## Earlier fastlane reviews", "");
    out.push(`The PR had ${others.length === 1 ? "an earlier fastlane review" : `${others.length} earlier fastlane reviews`} before the first one, newest first below.`);
    out.push("The first review, at the top, has priority: where an earlier item conflicts with it, follow the first review.");
    out.push("Every earlier item the first review does not address still has to be handled the same way, especially on a decision it leaves out.");
    out.push("An item an earlier rework already handled needs only a check that it still holds, and a reply if its thread is still open.");
    for (const o of others) {
      const at = reviewDate(o.review);
      out.push("", `### The fastlane review${at ? ` of ${at}` : ""}${byLine(o.review)}`, "");
      out.push(o.review.url || prUrl);
      if (o.decisions.length) out.push(`Its verdicts: ${tally(o.decisions)} (${count(o.decisions)}).`);
      out.push(...o.lines);
    }
  }

  const asked = first.asked || others.some((o) => o.asked);
  const unthreaded = first.unthreaded || others.some((o) => o.unthreaded);
  out.push("", "## Replying and resolving", "");
  out.push("Answer every item where it was said, once the change for it is pushed:");
  out.push("- On its thread, reply with what changed (the commit and one or two lines), then resolve the thread.");
  if (asked) out.push("- An asked decision: reply on its thread with your answer, then resolve it.");
  out.push("- If you handled an item differently from what it asked, or it cannot be settled without the reviewer, reply saying so and leave that thread open: it is the only kind that stays open.");
  if (unthreaded) out.push("- Items marked \"No thread\" get one closing PR comment that names each of them.");
  out.push("");
  out.push("With plain gh:");
  out.push("");
  out.push("```sh");
  out.push(`gh api graphql -f query='mutation($t: ID!, $b: String!) { addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $t, body: $b}) { comment { url } } }' -f t=<thread id> -f b='<reply>'`);
  out.push(`gh api graphql -f query='mutation($t: ID!) { resolveReviewThread(input: {threadId: $t}) { thread { isResolved } } }' -f t=<thread id>`);
  out.push(`gh pr comment ${prUrl} --body-file <file>`);
  out.push("```");
  out.push("", "## Then", "");
  out.push(`1. Merge \`origin/${baseRef || "main"}\` if it moved, and resolve any conflicts.`);
  out.push("2. Keep tests and lint green, and put the numbers in the PR body.");
  out.push("3. Bring the PR description up to date, its Decisions section included.");
  out.push(`4. Append \`done: PR ${prUrl} reworked after the fastlane review\`, naming any asked decisions you answered and any thread you left open, and stop. Don't merge.`);
  return `${out.join("\n").replace(/\n{3,}/g, "\n\n")}\n`;
}

function threadMap(pr) {
  const map = new Map();
  for (const t of (pr.reviewThreads && pr.reviewThreads.nodes) || []) {
    const first = t && t.comments && t.comments.nodes && t.comments.nodes[0];
    if (first && first.databaseId != null) map.set(first.databaseId, { id: t.id, isResolved: !!t.isResolved });
  }
  return map;
}

function main(argv) {
  let prUrl = "";
  let outDir = "";
  let reviewId = "";
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--pr") prUrl = argv[++i] || "";
    else if (argv[i] === "--out-dir") outDir = argv[++i] || "";
    else if (argv[i] === "--review") reviewId = argv[++i] || "";
    else return usage();
  }
  if (!prUrl || !outDir) return usage();
  if (reviewId && !/^[1-9][0-9]{0,19}$/.test(reviewId)) return usage();
  let pr;
  try {
    const data = JSON.parse(readFileSync(0, "utf8"));
    pr = data && data.data && data.data.repository && data.data.repository.pullRequest;
  } catch (e) {
    process.stderr.write(`error: the pull request could not be read: ${e.message}\n`);
    return 1;
  }
  if (!pr) {
    process.stderr.write("error: the pull request could not be read\n");
    return 1;
  }
  const list = fastlaneReviews(pr.reviews && pr.reviews.nodes);
  const at = reviewId ? list.findIndex((r) => String(r.databaseId ?? "") === reviewId) : 0;
  if (!list.length || at < 0) {
    process.stderr.write(`no published fastlane review${reviewId ? ` ${reviewId}` : ""} on ${prUrl}\n`);
    return 3;
  }
  const review = list[at];
  const id = String(review.databaseId ?? "");
  if (!/^[1-9][0-9]{0,19}$/.test(id)) {
    process.stderr.write("error: the fastlane review has no usable id\n");
    return 1;
  }
  const file = path.join(outDir, `fastlane-rework-${id}.md`);
  const text = renderRework({ prUrl, baseRef: pr.baseRefName, review, earlier: list.slice(at + 1), threads: threadMap(pr) });
  try {
    writeFileSync(file, text, { flag: "wx", mode: 0o600 });
  } catch (e) {
    if (e.code === "EEXIST") {
      process.stderr.write(`error: ${file} already exists; it is never overwritten\n`);
      return 4;
    }
    process.stderr.write(`error: ${file} could not be written: ${e.message}\n`);
    return 1;
  }
  process.stdout.write(`${file}\n`);
  return 0;
}

function usage() {
  process.stderr.write("usage: fm-fastlane-rework.mjs --pr <github-pr-url> --out-dir <dir> [--review <id>] < graphql.json\n");
  return 2;
}

const invoked = process.argv[1] && realpathSync(process.argv[1]) === realpathSync(fileURLToPath(import.meta.url));
if (invoked) process.exitCode = main(process.argv.slice(2));
