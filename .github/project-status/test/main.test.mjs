// main.mjs end to end against a fake GitHub: which calls it makes, with which
// token, and what the board holds afterwards. Nothing reaches the network.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { beforeEach, describe, mock, test } from "node:test";

const dir = fs.mkdtempSync(path.join(os.tmpdir(), "project-status-"));
const OPTIONS = ["Triage", "Issue review", "Ready to build", "In progress", "In review", "Upstream", "Done"].map((name, i) => ({ id: `OPT${i}`, name }));
const REVIEW = { id: 6167015210, node_id: "IC_review", body: "## 🔎 QA Review\n\n**Decision:** READY", user: { login: "jaysbeekay" }, author_association: "OWNER", created_at: "2026-10-14T11:11:18Z" };

let github;

// One fake repository and board per test. `items` is the repository's
// issues and PRs; `status` is each one's card on the board (a key set to null
// is a card with no status).
// `pulls` is what the open-PR listing serves, filtered by its state parameter
// as GitHub does (no parameter means open).
// The board's item listing serves this repository's cards, then `foreign`
// cards from other repositories and one draft issue, `pageSize` at a time.
// `afterBoardRead` runs once the last page has been served. `boardFailsAt`
// is a page number that answers 502 (or, with `boardFailure: "network"`,
// never answers; `"reset"`, a 200 whose body breaks mid-read; `"html"`, a 200
// whose body is not JSON; `"hang"`, no answer until the request is aborted);
// `unreadable` cards are served as GitHub
// serves content the token cannot read: null content and an error at its path.
// Each `unreadable` entry may set the error's `type` (FORBIDDEN by default).
// `boardError` is an extra error served with every board page's data;
// `boardShape` changes what a board page answers: `"noData"`, a 200 with no
// data; `"nullNode"`, a null project node, both with no error; `"badRepo"`, an
// item whose repository name is not text; `"stuckCursor"`, a next page whose
// cursor is always the one just used.
function fakeGitHub({ items, status = {}, options = OPTIONS, link = null, pulls = [], foreign = [], unreadable = [], pageSize = 2, afterBoardRead = () => {}, boardFailsAt = null, boardError = null, boardShape = null, boardFailure = "502" }) {
  const calls = [];
  const added = new Set();
  let boardReads = 0;
  const ok = (data, headers = {}) => ({ ok: true, status: 200, json: async () => data, text: async () => JSON.stringify(data), headers: { get: (h) => headers[h] ?? null } });
  const numberOf = (itemId) => Object.keys(items).find((n) => `ITEM_${items[n].node_id}` === itemId);
  const card = (repo, number, name) => ({ content: { number: Number(number), repository: { nameWithOwner: repo } }, fieldValueByName: name ? { name } : null });

  globalThis.fetch = async (url, init) => {
    const body = init.body ? JSON.parse(init.body) : null;
    const token = init.headers.authorization.replace("Bearer ", "");
    calls.push({ method: init.method, url, token, query: body?.query, variables: body?.variables });
    if (!url.startsWith("https://api.github.com/")) throw new Error(`fake GitHub reached ${url}`);

    if (url.endsWith("/graphql")) {
      const { query, variables } = body;
      if (query.includes("projectV2(number")) return ok({ data: { repositoryOwner: { projectV2: { id: "P1", title: "Sure delivery", field: { id: "F1", options } } } } });
      if (query.includes("items(first")) {
        const cards = [
          ...[...new Set([...Object.keys(status), ...added])].map((n) => card("jaysbeekay/sure", n, status[n])),
          ...foreign.map((f) => card(f.repo, f.number, f.status)),
          ...unreadable.map((u) => (u.wholeNode ? { unreadable: u.type ?? "FORBIDDEN", wholeNode: true } : { content: null, fieldValueByName: u.status ? { name: u.status } : null, unreadable: u.type ?? "FORBIDDEN" })),
          { content: {}, fieldValueByName: null },
        ];
        const start = Number(variables.cursor ?? 0);
        const end = start + pageSize;
        if (boardFailsAt && start / pageSize + 1 === boardFailsAt) {
          if (boardFailure === "network") throw new TypeError("fetch failed");
          if (boardFailure === "reset") return { ...ok({}), json: async () => { throw new TypeError("terminated"); } };
          if (boardFailure === "html") return { ...ok({}), json: async () => JSON.parse("<html>") };
          if (boardFailure === "hang") return new Promise((_, reject) => init.signal?.addEventListener("abort", () => reject(init.signal.reason)));
          return { ok: false, status: 502, json: async () => ({}), text: async () => "Bad Gateway", headers: { get: () => null } };
        }
        if (end >= cards.length) afterBoardRead(status);
        if (boardShape === "noData") return ok({});
        if (boardShape === "nullNode") return ok({ data: { rateLimit: { cost: 1 }, node: null } });
        if (boardShape === "badRepo") return ok({ data: { node: { items: { pageInfo: { hasNextPage: false, endCursor: null }, nodes: [{ content: { number: 1, repository: { nameWithOwner: 5 } } }] } } } });
        if (boardShape === "stuckCursor") {
          boardReads += 1;
          if (boardReads > 5) throw new TypeError("still paging");
          return ok({ data: { node: { items: { pageInfo: { hasNextPage: true, endCursor: "0" }, nodes: [] } } } });
        }
        const nodes = cards.slice(start, end);
        const errors = (boardError ? [boardError] : []).concat(nodes.flatMap((n, i) => (n.unreadable ? [{ type: n.unreadable, message: n.unreadable === "NOT_FOUND" ? "Could not resolve to a node" : "Resource not accessible by personal access token", path: ["node", "items", "nodes", i, "content"] }] : [])));
        return ok({
          data: {
            rateLimit: { cost: 1, remaining: 4999 },
            node: { items: { pageInfo: { hasNextPage: end < cards.length, endCursor: String(end) }, nodes: nodes.map(({ unreadable: _, wholeNode, ...n }) => (wholeNode ? null : n)) } },
          },
          ...(errors.length ? { errors } : {}),
        });
      }
      if (query.includes("addProjectV2ItemById")) {
        added.add(numberOf(`ITEM_${variables.content}`));
        return ok({ data: { addProjectV2ItemById: { item: { id: `ITEM_${variables.content}` } } } });
      }
      if (query.includes("fieldValueByName")) {
        const name = status[numberOf(variables.id)];
        return ok({ data: { node: { fieldValueByName: name ? { name } : null } } });
      }
      if (query.includes("updateProjectV2ItemFieldValue")) {
        status[numberOf(variables.item)] = options.find((o) => o.id === variables.option).name;
        return ok({ data: { updateProjectV2ItemFieldValue: { projectV2Item: { id: variables.item } } } });
      }
    }
    const list = url.match(/\/repos\/jaysbeekay\/sure\/pulls\?(.*)$/);
    if (list) {
      const state = new URLSearchParams(list[1]).get("state") ?? "open";
      return ok(pulls.filter((p) => state === "all" || p.state === state));
    }
    const m = url.match(/\/repos\/jaysbeekay\/sure\/issues\/(\d+)(\/comments)?/);
    if (m?.[2]) return ok([REVIEW], link ? { link } : {});
    if (m && items[m[1]]) return ok({ number: Number(m[1]), state: "open", labels: [], ...items[m[1]] });
    throw new Error(`fake GitHub has no ${init.method} ${url}`);
  };
  return { calls, status };
}

// Runs main.mjs once for an event. A fresh query string makes Node evaluate
// the module again, as each workflow run does.
let run = 0;
async function runMain(eventName, event, env = {}, args = []) {
  const eventPath = path.join(dir, `event-${++run}.json`);
  fs.writeFileSync(eventPath, JSON.stringify(event));
  Object.assign(process.env, {
    GITHUB_REPOSITORY: "jaysbeekay/sure",
    GITHUB_EVENT_NAME: eventName,
    GITHUB_EVENT_PATH: eventPath,
    GITHUB_STEP_SUMMARY: "",
    GITHUB_TOKEN: "actions-token",
    PROJECT_TOKEN: "project-token",
    PROJECT_NUMBER: "3",
    GATEKEEPER_LOGINS: "",
    INPUT_NUMBER: "",
    INPUT_STATUS: "",
    ...env,
  });
  const lines = [];
  const log = console.log;
  const argv = process.argv;
  console.log = (line) => lines.push(line);
  process.argv = [...argv.slice(0, 2), ...args];
  process.exitCode = 0;
  try {
    await import(`../main.mjs?run=${run}`);
    return { lines, exitCode: process.exitCode };
  } finally {
    console.log = log;
    process.argv = argv;
    process.exitCode = 0;
  }
}

const sweep = () => runMain("schedule", { schedule: "0 * * * *" }, {}, ["--sweep"]);
const writes = () => github.calls.filter((c) => c.query?.includes("updateProjectV2ItemFieldValue")).length;
const adds = (content) => github.calls.filter((c) => c.query?.includes("addProjectV2ItemById") && (!content || c.variables.content === content)).length;
const boardPages = () => github.calls.filter((c) => c.query?.includes("items(first")).length;
const issueReads = () => github.calls.filter((c) => /\/issues\/\d+$/.test(c.url)).map((c) => Number(c.url.split("/").pop()));
const pull = (number, { draft = false, state = "open", base = "main", body = "", association = "OWNER" } = {}) => ({ number, draft, state, body, base: { ref: base }, author_association: association });

const draftPr = (body) => ({ action: "opened", pull_request: { number: 432, draft: true, state: "open", body, base: { ref: "main" }, author_association: "OWNER" } });

describe("main.mjs against a fake GitHub", () => {
  beforeEach(() => {
    github = null;
  });

  test("a draft PR moves itself and its issue, skips the epic, and writes only with the project token", async () => {
    github = fakeGitHub({
      items: { 432: { node_id: "PR_432" }, 424: { node_id: "I_424" }, 118: { node_id: "I_118", labels: [{ name: "type:epic" }] } },
      status: { 424: "Ready to build", 118: "In progress" },
    });
    const { exitCode } = await runMain("pull_request_target", draftPr("Closes #424\nPart of #118"));

    assert.equal(exitCode, 0);
    assert.deepEqual(github.status, { 432: "In progress", 424: "In progress", 118: "In progress" });
    for (const call of github.calls) {
      assert.equal(call.token, call.url.endsWith("/graphql") ? "project-token" : "actions-token", call.url);
    }
    const added = github.calls.filter((c) => c.query?.includes("addProjectV2ItemById")).length;
    assert.equal(added, 2, "the epic is never added or moved");
  });

  test("a card already further on is not moved back", async () => {
    github = fakeGitHub({ items: { 432: { node_id: "PR_432" }, 424: { node_id: "I_424" } }, status: { 432: "In review", 424: "Upstream" } });
    await runMain("pull_request_target", draftPr("Closes #424"));
    assert.deepEqual(github.status, { 432: "In review", 424: "Upstream" });
    assert.equal(github.calls.filter((c) => c.query?.includes("updateProjectV2ItemFieldValue")).length, 0);
  });

  // Behind the card's status, so only the closed check holds it there.
  test("a closed issue is left where it is", async () => {
    github = fakeGitHub({ items: { 432: { node_id: "PR_432" }, 424: { node_id: "I_424", state: "closed" } }, status: { 424: "Ready to build" } });
    await runMain("pull_request_target", draftPr("Closes #424"));
    assert.deepEqual(github.status, { 432: "In progress", 424: "Ready to build" });
  });

  test("a reply citing a READY review reads the comments and moves the issue to Ready to build", async () => {
    github = fakeGitHub({ items: { 455: { node_id: "I_455" } }, status: { 455: "Issue review" } });
    const reply = { id: 6168876231, body: "Re QA review 6167015210 (READY).", user: { login: "jaysbeekay" }, author_association: "OWNER", created_at: "2026-10-14T12:57:43Z" };
    await runMain("issue_comment", { action: "created", issue: { number: 455 }, comment: reply });

    assert.deepEqual(github.status, { 455: "Ready to build" });
    const read = github.calls.find((c) => c.url.includes("/issues/455/comments"));
    assert.equal(read.token, "actions-token");
  });

  test("a manual run forces the status, backwards included", async () => {
    github = fakeGitHub({ items: { 424: { node_id: "I_424" } }, status: { 424: "In review" } });
    await runMain("workflow_dispatch", {}, { INPUT_NUMBER: "424", INPUT_STATUS: "Triage" });
    assert.deepEqual(github.status, { 424: "Triage" });
  });

  test("a PR event leaves a Blocked card where it is", async () => {
    github = fakeGitHub({ items: { 432: { node_id: "PR_432" }, 424: { node_id: "I_424" } }, status: { 432: "Blocked", 424: "Ready to build" } });
    const { lines } = await runMain("pull_request", draftPr("Closes #424"));
    assert.deepEqual(github.status, { 432: "Blocked", 424: "In progress" });
    assert.match(lines.join("\n"), /#432: at Blocked, held there/);
  });

  test("a manual run moves a Blocked card", async () => {
    github = fakeGitHub({ items: { 424: { node_id: "I_424" } }, status: { 424: "Blocked" } });
    await runMain("workflow_dispatch", {}, { INPUT_NUMBER: "424", INPUT_STATUS: "In review" });
    assert.deepEqual(github.status, { 424: "In review" });
  });

  test("a missing Status option fails the run and names the options the board has", async () => {
    github = fakeGitHub({ items: { 432: { node_id: "PR_432" } }, options: OPTIONS.filter((o) => o.name !== "In progress") });
    const { lines, exitCode } = await runMain("pull_request_target", draftPr(""));
    assert.equal(exitCode, 1);
    assert.match(lines.join("\n"), /no Status option "In progress"\. Its options: Triage, Issue review/);
    assert.deepEqual(github.status, {});
  });

  test("without the project token it calls nothing", async () => {
    github = fakeGitHub({ items: {} });
    const { lines } = await runMain("pull_request_target", draftPr("Closes #424"), { PROJECT_TOKEN: "" });
    assert.deepEqual(github.calls, []);
    assert.match(lines[0], /^Not configured/);
  });

  test("a paging link to another host never receives a token", async () => {
    github = fakeGitHub({ items: {}, link: '<https://elsewhere.example/next?page=2>; rel="next"' });
    const reply = { id: 1, body: "Re 6167015210", user: { login: "jaysbeekay" }, author_association: "OWNER", created_at: "2026-10-14T12:57:43Z" };
    await assert.rejects(runMain("issue_comment", { action: "created", issue: { number: 455 }, comment: reply }), /Refusing to send a token to https:\/\/elsewhere\.example/);
    assert.deepEqual(github.calls.map((c) => new URL(c.url).host), ["api.github.com"]);
  });
});

// The hourly sweep reads every open PR as if it had just been edited. It is
// the only path for pre-flights (their up/* heads lack this workflow), PRs
// with a merge conflict and PRs from forks (no secrets on pull_request).
describe("main.mjs --sweep", () => {
  test("moves draft, ready and upstream-named pre-flights, a conflicted PR into main and an outside PR's own card", async () => {
    github = fakeGitHub({
      pulls: [
        pull(701, { draft: true, base: "mirror/upstream-main", body: "Closes #601" }),
        pull(702, { base: "mirror/upstream-main", body: "Closes #602" }),
        pull(703, { base: "mirror/upstream-main", body: "Closes #603\nUpstream PR: we-promise/sure#5196" }),
        pull(704, { body: "Fixes #604" }),
        pull(705, { body: "Closes #605", association: "NONE" }),
      ],
      items: Object.fromEntries([601, 602, 603, 604, 605, 701, 702, 703, 704, 705].map((n) => [n, { node_id: `N_${n}` }])),
      status: { 601: "Ready to build", 602: "In progress", 603: "In review", 604: "In progress", 605: "Ready to build", 704: "In progress" },
    });
    const { exitCode } = await sweep();

    assert.equal(exitCode, 0);
    assert.deepEqual(github.status, {
      701: "In progress", 601: "In progress",
      702: "In review", 602: "In review",
      703: "Upstream", 603: "Upstream",
      704: "In review", 604: "In review",
      705: "In review", 605: "Ready to build",
    });
    const listing = github.calls.find((c) => c.url.includes("/pulls?"));
    assert.equal(listing.token, "actions-token");
    assert.equal(new URL(listing.url).searchParams.get("state"), "open");
  });

  test("never moves a card backwards", async () => {
    github = fakeGitHub({
      pulls: [pull(701, { draft: true, body: "Closes #601" })],
      items: { 601: { node_id: "N_601" }, 701: { node_id: "N_701" } },
      status: { 601: "Upstream", 701: "In review" },
    });
    await sweep();
    assert.deepEqual(github.status, { 601: "Upstream", 701: "In review" });
    assert.equal(writes(), 0);
  });

  test("leaves a Blocked card alone and still moves a card with no status", async () => {
    github = fakeGitHub({
      pulls: [pull(857, { base: "mirror/upstream-main", body: "Upstream PR: we-promise/sure#5506" }), pull(709, { body: "Closes #609" })],
      items: Object.fromEntries([609, 709, 857].map((n) => [n, { node_id: `N_${n}` }])),
      status: { 857: "Blocked" },
    });
    await sweep();
    assert.deepEqual(github.status, { 857: "Blocked", 709: "In review", 609: "In review" });
    assert.equal(writes(), 2);
  });

  test("skips closed PRs", async () => {
    github = fakeGitHub({
      pulls: [pull(706, { state: "closed", body: "Closes #606" })],
      items: { 606: { node_id: "N_606" }, 706: { node_id: "N_706", state: "closed" } },
      status: { 606: "In progress", 706: "In progress" },
    });
    const { lines } = await sweep();
    assert.deepEqual(github.status, { 606: "In progress", 706: "In progress" });
    assert.match(lines.join("\n"), /Nothing to move/);
  });

  test("a second sweep makes zero status writes", async () => {
    const pulls = [pull(702, { base: "mirror/upstream-main", body: "Closes #602" }), pull(704, { body: "Fixes #604" })];
    const items = Object.fromEntries([602, 604, 702, 704].map((n) => [n, { node_id: `N_${n}` }]));
    github = fakeGitHub({ pulls, items, status: {} });
    await sweep();
    assert.equal(writes(), 4);
    github = fakeGitHub({ pulls, items, status: github.status });
    await sweep();
    assert.equal(writes(), 0);
  });

  test("an issue named by several PRs is moved once, to the furthest status", async () => {
    github = fakeGitHub({
      pulls: [pull(708, { body: "Part of #607" }), pull(707, { draft: true, body: "Part of #607" })],
      items: Object.fromEntries([607, 707, 708].map((n) => [n, { node_id: `N_${n}` }])),
      status: { 607: "Ready to build" },
    });
    await sweep();
    assert.equal(github.status[607], "In review");
    assert.equal(github.calls.filter((c) => c.url.endsWith("/issues/607")).length, 1);
  });
});

// The sweep reads the board once and makes no per-item call for a card the
// board already shows at or past its target. Anything else takes the event
// path's checks, including the fresh status read before a write.
describe("main.mjs --sweep reads the board once", () => {
  test("every card already in place: only the PR listing and the board pages", async () => {
    github = fakeGitHub({
      pulls: [pull(702, { body: "Closes #602" }), pull(703, { base: "mirror/upstream-main", body: "Closes #603\nUpstream PR: we-promise/sure#5196" })],
      items: Object.fromEntries([602, 603, 702, 703].map((n) => [n, { node_id: `N_${n}` }])),
      status: { 702: "In review", 602: "Done", 703: "Upstream", 603: "Upstream" },
      foreign: [{ repo: "we-promise/sure", number: 5196, status: "In review" }],
    });
    const { lines, exitCode } = await sweep();

    assert.equal(exitCode, 0);
    assert.deepEqual(issueReads(), []);
    assert.equal(adds(), 0);
    assert.equal(writes(), 0);
    assert.equal(boardPages(), 3, "six board items in pages of two");
    assert.equal(github.calls.length, 5, "the PR listing, the board's fields and three board pages");
    assert.match(lines.join("\n"), /Board read: 4 cards from this repository in 3 page\(s\), 3 point\(s\)\./);
    assert.match(lines.join("\n"), /4 already at or past their status/);
  });

  test("skips cards ahead of, at or held from their target, and moves the rest", async () => {
    github = fakeGitHub({
      pulls: [
        pull(701, { draft: true, body: "Closes #601" }),
        pull(711, { draft: true, body: "Closes #611" }),
        pull(721, { draft: true, body: "Closes #621" }),
      ],
      items: Object.fromEntries([601, 611, 621, 701, 711, 721].map((n) => [n, { node_id: `N_${n}` }])),
      // 701 one step ahead, 601 behind, 711 on the board with no status,
      // 611 Blocked, 621 at its target, 721 not on the board.
      status: { 701: "In review", 601: "Ready to build", 711: null, 611: "Blocked", 621: "In progress" },
    });
    await sweep();

    assert.deepEqual(issueReads().sort(), [601, 711, 721]);
    assert.equal(adds(), 3);
    assert.equal(writes(), 3);
    assert.deepEqual(github.status, { 701: "In review", 601: "In progress", 711: "In progress", 611: "Blocked", 621: "In progress", 721: "In progress" });
  });

  test("a closed issue named by an open PR and not on the board is not added", async () => {
    github = fakeGitHub({
      pulls: [pull(731, { body: "Closes #631" })],
      items: { 631: { node_id: "N_631", state: "closed" }, 731: { node_id: "N_731" } },
      status: { 731: "In review" },
    });
    const { lines } = await sweep();

    assert.equal(adds("N_631"), 0);
    assert.deepEqual(github.status, { 731: "In review" });
    assert.match(lines.join("\n"), /#631: closed, left as it is/);
  });

  test("a card that moves on after the board read is not moved back", async () => {
    github = fakeGitHub({
      pulls: [pull(741, { draft: true })],
      items: { 741: { node_id: "N_741" } },
      status: { 741: "Triage" },
      afterBoardRead: (status) => {
        status[741] = "In review";
      },
    });
    await sweep();

    assert.equal(writes(), 0);
    assert.deepEqual(github.status, { 741: "In review" });
  });

  test("a PR event or a manual run never reads the board", async () => {
    github = fakeGitHub({ items: { 432: { node_id: "PR_432" }, 424: { node_id: "I_424" } }, status: { 432: "Triage", 424: "In review" } });
    await runMain("pull_request", draftPr(""));
    await runMain("workflow_dispatch", {}, { INPUT_NUMBER: "424", INPUT_STATUS: "Triage" });

    assert.equal(boardPages(), 0);
    assert.deepEqual(github.status, { 432: "In progress", 424: "Triage" });
  });

  test("a failed board read falls back to reading each card", async () => {
    github = fakeGitHub({
      pulls: [pull(761, { draft: true, body: "Closes #661" }), pull(762, { draft: true })],
      items: Object.fromEntries([661, 761, 762].map((n) => [n, { node_id: `N_${n}` }])),
      // Seven board items in pages of two: page 3 fails.
      status: { 661: "Ready to build", 761: "In review", 762: "Triage" },
      foreign: [1, 2, 3].map((number) => ({ repo: "we-promise/sure", number, status: "Done" })),
      boardFailsAt: 3,
    });
    const { lines, exitCode } = await sweep();

    assert.equal(exitCode, 1, "the moves are made, but the run shows red");
    assert.deepEqual(github.status, { 661: "In progress", 761: "In review", 762: "In progress" });
    assert.deepEqual(issueReads().sort(), [661, 761, 762]);
    assert.match(lines.join("\n"), /Board read failed, reading each card instead: POST \/graphql -> 502: Bad Gateway$/m);
  });

  test("a board page that never answers also falls back", async () => {
    github = fakeGitHub({ pulls: [pull(763, { draft: true })], items: { 763: { node_id: "N_763" } }, status: { 763: "Triage" }, boardFailsAt: 1, boardFailure: "network" });
    const { lines, exitCode } = await sweep();

    assert.equal(exitCode, 1);
    assert.deepEqual(github.status, { 763: "In progress" });
    assert.match(lines.join("\n"), /Board read failed, reading each card instead: POST \/graphql: fetch failed/);
  });

  for (const [failure, reason] of [["reset", /terminated/], ["html", /JSON/]]) {
    test(`a board page whose body cannot be read (${failure}) also falls back`, async () => {
      github = fakeGitHub({ pulls: [pull(764, { draft: true })], items: { 764: { node_id: "N_764" } }, status: { 764: "Triage" }, boardFailsAt: 1, boardFailure: failure });
      const { lines, exitCode } = await sweep();

      assert.equal(exitCode, 1);
      assert.deepEqual(github.status, { 764: "In progress" });
      assert.match(lines.join("\n"), new RegExp(`Board read failed, reading each card instead: POST /graphql: .*${reason.source}`));
    });
  }

  test("a board page that hangs is given up after 30 seconds and falls back", async () => {
    github = fakeGitHub({ pulls: [pull(765, { draft: true })], items: { 765: { node_id: "N_765" } }, status: { 765: "Triage" }, boardFailsAt: 1, boardFailure: "hang" });
    mock.timers.enable({ apis: ["setTimeout"] });
    try {
      const running = sweep();
      let done = false;
      running.finally(() => { done = true; });
      // Let the requests before the board read answer, then pass 29.9 seconds:
      // the board page is still waiting. One more tenth gives it up.
      while (boardPages() === 0) await new Promise((r) => setImmediate(r));
      mock.timers.tick(29_900);
      await new Promise((r) => setImmediate(r));
      assert.equal(done, false, "still waiting before 30 seconds");
      mock.timers.tick(100);
      for (let i = 0; i < 20 && !done; i++) await new Promise((r) => setImmediate(r));
      assert.equal(done, true, "given up at 30 seconds");
      const { lines, exitCode } = await running;

      assert.equal(exitCode, 1);
      assert.deepEqual(github.status, { 765: "In progress" });
      assert.match(lines.join("\n"), /Board read failed, reading each card instead: POST \/graphql: .*(timed out|aborted)/i);
    } finally {
      mock.timers.reset();
    }
  });

  test("a card the token cannot read does not stop the board read", async () => {
    github = fakeGitHub({
      pulls: [pull(771, { draft: true, body: "Closes #671" })],
      items: Object.fromEntries([671, 771].map((n) => [n, { node_id: `N_${n}` }])),
      status: { 771: "In review", 671: "Ready to build" },
      // One served with null content, one as a null item, in pages of two.
      unreadable: [{ status: "Done" }, { wholeNode: true }, { type: "NOT_FOUND" }],
    });
    const { lines, exitCode } = await sweep();

    assert.equal(exitCode, 0);
    assert.deepEqual(issueReads(), [671]);
    assert.deepEqual(github.status, { 771: "In review", 671: "In progress" });
    assert.match(lines.join("\n"), /Board read: 2 cards from this repository in 3 page\(s\), 3 point\(s\); skipped 3 unreadable item\(s\): Resource not accessible by personal access token; Could not resolve to a node\./);
  });

  test("an error outside the item list fails the board read, even with data", async () => {
    github = fakeGitHub({
      pulls: [pull(781, { draft: true })],
      items: { 781: { node_id: "N_781" } },
      status: { 781: "In progress" },
      boardError: { type: "MAX_NODE_LIMIT_EXCEEDED", message: "Query too large", path: ["node"] },
    });
    const { lines, exitCode } = await sweep();

    assert.equal(exitCode, 1);
    assert.deepEqual(issueReads(), [781]);
    assert.match(lines.join("\n"), /Board read failed, reading each card instead: GraphQL: Query too large/);
  });

  test("only a FORBIDDEN or NOT_FOUND error on an item's content is skipped", async () => {
    for (const boardError of [
      { type: "INTERNAL", message: "Something went wrong", path: ["node", "items", "nodes", 0, "fieldValueByName"] },
      { type: "FORBIDDEN", message: "No access to the field", path: ["node", "items", "nodes", 0, "fieldValueByName"] },
      { type: "INTERNAL", message: "Content failed to load", path: ["node", "items", "nodes", 0, "content"] },
    ]) {
      github = fakeGitHub({ pulls: [pull(791, { draft: true })], items: { 791: { node_id: "N_791" } }, status: { 791: "In progress" }, boardError });
      const { lines, exitCode } = await sweep();

      assert.equal(exitCode, 1, boardError.type);
      assert.deepEqual(issueReads(), [791], boardError.type);
      assert.match(lines.join("\n"), new RegExp(`Board read failed, reading each card instead: GraphQL: ${boardError.message}`));
    }
  });

  for (const [boardShape, reason] of [["noData", "the board came back empty"], ["nullNode", "the board came back empty"], ["stuckCursor", "the board gave the same page cursor twice"]]) {
    test(`a board page with nothing to read on from (${boardShape}) also falls back`, async () => {
      github = fakeGitHub({ pulls: [pull(793, { draft: true })], items: { 793: { node_id: "N_793" } }, status: { 793: "Triage" }, boardShape });
      const { lines, exitCode } = await sweep();

      assert.equal(exitCode, 1);
      assert.deepEqual(github.status, { 793: "In progress" });
      assert.ok(lines.join("\n").includes(`Board read failed, reading each card instead: GraphQL: ${reason}`), lines.join("\n"));
    });
  }

  test("a programming error in the board read is not taken for a failed read", async () => {
    github = fakeGitHub({ pulls: [pull(792, { draft: true })], items: { 792: { node_id: "N_792" } }, status: { 792: "Triage" }, boardShape: "badRepo" });
    await assert.rejects(sweep(), TypeError);
    assert.equal(writes(), 0);
  });

  test("a card from another repository with the same number does not count", async () => {
    github = fakeGitHub({
      pulls: [pull(751, { draft: true })],
      items: { 751: { node_id: "N_751" } },
      foreign: [{ repo: "we-promise/sure", number: 751, status: "Done" }],
    });
    await sweep();

    assert.equal(writes(), 1);
    assert.deepEqual(github.status, { 751: "In progress" });
  });
});
