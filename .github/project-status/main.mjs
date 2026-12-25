#!/usr/bin/env node
// Moves cards on the project board for the event that started this run, or,
// with --sweep, for every open PR. Decisions are in logic.mjs; this file only
// reads GitHub and writes the board. See docs/project-status.md.
//
// Writes go through PROJECT_TOKEN: the Actions token cannot write to a
// user-owned project. Setting a project field triggers no workflow, and this
// script never comments, labels or pushes, so it cannot start Gatekeeper
// (main.yml) or itself.

import fs from "node:fs";

import { STATUSES, citedIds, decide, isHeld, rank, shouldMove } from "./logic.mjs";

const env = process.env;
const API = "https://api.github.com";
const repo = env.GITHUB_REPOSITORY;
const owner = repo.split("/")[0];
const EPIC_LABEL = "type:epic";

const summary = [];
function log(line) {
  console.log(line);
  summary.push(line);
}

// A failed request, or GitHub answering with an error: what the sweep's board
// read may fall back from. Anything else is a fault in this script.
class GitHubError extends Error {}

// Only ever api.github.com: the tokens must not go anywhere else, whatever
// URL a paging header or a future caller supplies.
// A request, its body included, is given up after REQUEST_TIMEOUT_MS, so a
// hung connection fails like any other instead of holding the job.
const REQUEST_TIMEOUT_MS = 30_000;

async function call(token, method, path, body) {
  const url = path.startsWith("http") ? path : `${API}${path}`;
  if (!url.startsWith(`${API}/`)) throw new Error(`Refusing to send a token to ${url}`);
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(new Error(`timed out after ${REQUEST_TIMEOUT_MS / 1000}s`)), REQUEST_TIMEOUT_MS);
  try {
    const res = await fetch(url, {
      method,
      headers: {
        authorization: `Bearer ${token}`,
        accept: "application/vnd.github+json",
        "x-github-api-version": "2022-11-28",
        ...(body ? { "content-type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      signal: abort.signal,
    });
    if (!res.ok) throw new GitHubError(`${method} ${path} -> ${res.status}: ${(await res.text()).slice(0, 300)}`);
    return { data: await res.json(), link: res.headers.get("link") };
  } catch (error) {
    // The connection failing, the body breaking off or not being JSON, or the
    // timeout: all GitHub's side, so the board read can fall back from them.
    if (error instanceof GitHubError) throw error;
    throw new GitHubError(`${method} ${path}: ${error.message}`);
  } finally {
    clearTimeout(timer);
  }
}

const read = async (path) => (await call(env.GITHUB_TOKEN, "GET", path)).data;

async function readAll(path) {
  const out = [];
  let url = `${path}${path.includes("?") ? "&" : "?"}per_page=100`;
  while (url) {
    const { data, link } = await call(env.GITHUB_TOKEN, "GET", url);
    out.push(...data);
    url = link?.split(",").find((p) => p.includes('rel="next"'))?.match(/<([^>]+)>/)?.[1] ?? null;
  }
  return out;
}

async function gql(query, variables) {
  const { data } = await call(env.PROJECT_TOKEN, "POST", "/graphql", { query, variables });
  if (data.errors?.length) throw new GitHubError(`GraphQL: ${data.errors.map((e) => e.message).join("; ")}`);
  return data.data;
}

async function loadBoard() {
  const data = await gql(
    `query($login: String!, $number: Int!) {
      repositoryOwner(login: $login) {
        ... on ProjectV2Owner {
          projectV2(number: $number) {
            id
            title
            field(name: "Status") { ... on ProjectV2SingleSelectField { id options { id name } } }
          }
        }
      }
    }`,
    { login: owner, number: Number(env.PROJECT_NUMBER) },
  );
  const board = data.repositoryOwner?.projectV2;
  if (!board) throw new Error(`No project #${env.PROJECT_NUMBER} owned by ${owner}. Check vars.PROJECT_NUMBER.`);
  if (!board.field?.id) throw new Error(`Project "${board.title}" has no single-select field named "Status".`);
  return board;
}

// The item for a piece of content, added to the board if it is not on it
// yet (adding an item that is already there returns the existing one).
async function itemFor(board, contentId) {
  const added = await gql(
    `mutation($project: ID!, $content: ID!) {
      addProjectV2ItemById(input: { projectId: $project, contentId: $content }) { item { id } }
    }`,
    { project: board.id, content: contentId },
  );
  const id = added.addProjectV2ItemById.item.id;
  const current = await gql(
    `query($id: ID!) {
      node(id: $id) {
        ... on ProjectV2Item { fieldValueByName(name: "Status") { ... on ProjectV2ItemFieldSingleSelectValue { name } } }
      }
    }`,
    { id },
  );
  return { id, status: current.node?.fieldValueByName?.name ?? null };
}

async function setStatus(board, itemId, optionId) {
  await gql(
    `mutation($project: ID!, $item: ID!, $field: ID!, $option: String!) {
      updateProjectV2ItemFieldValue(input: {
        projectId: $project, itemId: $item, fieldId: $field, value: { singleSelectOptionId: $option }
      }) { projectV2Item { id } }
    }`,
    { project: board.id, item: itemId, field: board.field.id, option: optionId },
  );
}

// The board's Status for each of this repository's issues and PRs on it, by
// number (null for a card with no status). The board can hold other
// repositories' items, whose numbers mean something else here, and items the
// token cannot read: GitHub returns those with null content and a FORBIDDEN or
// NOT_FOUND error at that content's path, and they are skipped. Any other
// error fails the read, as does an answer with no board in it or a page cursor
// that comes round again.
async function boardStatuses(board) {
  const statuses = new Map();
  let cursor = null;
  let pages = 0;
  let cost = 0;
  const skipped = [];
  const cursors = new Set();
  do {
    const { data: res } = await call(env.PROJECT_TOKEN, "POST", "/graphql", {
      query: `query($project: ID!, $cursor: String) {
        rateLimit { cost }
        node(id: $project) {
          ... on ProjectV2 {
            items(first: 100, after: $cursor) {
              pageInfo { hasNextPage endCursor }
              nodes {
                content {
                  ... on Issue { number repository { nameWithOwner } }
                  ... on PullRequest { number repository { nameWithOwner } }
                }
                fieldValueByName(name: "Status") { ... on ProjectV2ItemFieldSingleSelectValue { name } }
              }
            }
          }
        }
      }`,
      variables: { project: board.id, cursor },
    });
    const unreadable = (e) => ["FORBIDDEN", "NOT_FOUND"].includes(e.type) && e.path?.[0] === "node" && e.path[1] === "items" && e.path[2] === "nodes" && e.path[4] === "content";
    const errors = res.errors ?? [];
    const fatal = errors.filter((e) => !unreadable(e));
    if (fatal.length) throw new GitHubError(`GraphQL: ${fatal.map((e) => e.message).join("; ")}`);
    skipped.push(...errors.map((e) => e.message));
    const data = res.data;
    if (!data?.node?.items) throw new GitHubError("GraphQL: the board came back empty");
    const { pageInfo, nodes } = data.node.items;
    for (const node of nodes) {
      if (node?.content?.repository?.nameWithOwner?.toLowerCase() !== repo.toLowerCase()) continue;
      statuses.set(node.content.number, node.fieldValueByName?.name ?? null);
    }
    pages += 1;
    cost += data.rateLimit?.cost ?? 0;
    cursor = pageInfo.hasNextPage ? pageInfo.endCursor : null;
    if (cursors.has(cursor)) throw new GitHubError("GraphQL: the board gave the same page cursor twice");
    cursors.add(cursor);
  } while (cursor);
  const unread = skipped.length ? `; skipped ${skipped.length} unreadable item(s): ${[...new Set(skipped)].join("; ")}` : "";
  log(`Board read: ${statuses.size} cards from this repository in ${pages} page(s), ${cost} point(s)${unread}.`);
  return statuses;
}

// Every open PR, read as if it had just been edited. It reaches the PRs no
// pull_request run moves: pre-flights (their up/* heads lack this workflow),
// PRs with a merge conflict (GitHub runs no pull_request workflow for them)
// and PRs from forks (their runs get no secrets). An item named by several
// PRs is moved once, to the furthest status any of them asks for.
async function sweepMoves(ctx) {
  const pulls = await readAll(`/repos/${repo}/pulls?state=open`);
  const furthest = new Map();
  for (const pr of pulls) {
    for (const move of decide("pull_request", { action: "edited", pull_request: pr }, ctx)) {
      if (rank(move.status) > rank(furthest.get(move.number)?.status)) furthest.set(move.number, move);
    }
  }
  return [...furthest.values()];
}

async function main() {
  if (!env.PROJECT_TOKEN || !env.PROJECT_NUMBER) {
    log("Not configured: set secrets.PROJECT_TOKEN and vars.PROJECT_NUMBER (docs/project-status.md). Nothing moved.");
    return;
  }

  const eventName = env.GITHUB_EVENT_NAME;
  const event = JSON.parse(fs.readFileSync(env.GITHUB_EVENT_PATH, "utf8"));
  const ctx = {
    repo,
    upstreamRepo: "we-promise/sure",
    mirrorBase: "mirror/upstream-main",
    // Until GATEKEEPER_LOGINS is set, Gatekeeper is taken to post as the
    // repository owner, as it does today.
    gatekeepers: (env.GATEKEEPER_LOGINS || owner).split(/[\s,]+/).filter(Boolean),
  };
  if (eventName === "workflow_dispatch") event.inputs = { number: env.INPUT_NUMBER, status: env.INPUT_STATUS };

  // A reply to a review needs the issue's earlier comments; nothing else does.
  if (eventName === "issue_comment" && !event.issue.pull_request && citedIds(event.comment.body).size) {
    ctx.comments = await readAll(`/repos/${repo}/issues/${event.issue.number}/comments`);
  }

  const sweep = process.argv.includes("--sweep");
  const moves = sweep ? await sweepMoves(ctx) : decide(eventName, event, ctx);
  if (!moves.length) {
    log("Nothing to move for this event.");
    return;
  }

  const board = await loadBoard();
  // The sweep skips a card the board read shows needs no move. It never
  // writes from this snapshot: a card it shows out of place, or not on the
  // board, gets the same checks and fresh status read as an event's move.
  // If GitHub fails the board read, every move takes that per-card path
  // instead, and the run still fails so the broken read shows.
  let snapshot = new Map();
  let failed = false;
  if (sweep) {
    try {
      snapshot = await boardStatuses(board);
    } catch (error) {
      if (!(error instanceof GitHubError)) throw error;
      failed = true;
      log(`Board read failed, reading each card instead: ${error.message}`);
    }
  }
  let inPlace = 0;
  for (const { number, status, force = false } of moves) {
    try {
      const option = board.field.options.find((o) => o.name.toLowerCase() === status.toLowerCase());
      if (!option) {
        throw new Error(`"${board.title}" has no Status option "${status}". Its options: ${board.field.options.map((o) => o.name).join(", ")}. Expected: ${STATUSES.join(", ")}.`);
      }

      if (snapshot.has(number) && !shouldMove(snapshot.get(number), option.name, { force })) {
        inPlace += 1;
        continue;
      }

      const item = await read(`/repos/${repo}/issues/${number}`);
      const labels = item.labels.map((l) => l.name);
      if (!force && item.state !== "open") {
        log(`#${number}: closed, left as it is.`);
        continue;
      }
      if (!force && labels.includes(EPIC_LABEL)) {
        log(`#${number}: an epic, left as it is (its progress comes from its sub-issues).`);
        continue;
      }

      const card = await itemFor(board, item.node_id);
      if (!shouldMove(card.status, option.name, { force })) {
        if (isHeld(card.status)) log(`#${number}: at ${card.status}, held there; a manual run moves it.`);
        else log(`#${number}: already at ${card.status}, not moved back to ${option.name}.`);
        continue;
      }
      await setStatus(board, card.id, option.id);
      log(`#${number}: ${card.status ?? "no status"} → ${option.name}.`);
    } catch (error) {
      failed = true;
      log(`#${number}: failed, ${error.message}`);
    }
  }
  if (inPlace) log(`${inPlace} already at or past their status, or held, on the board read; not read again.`);
  if (failed) process.exitCode = 1;
}

try {
  await main();
} finally {
  if (env.GITHUB_STEP_SUMMARY && summary.length) fs.appendFileSync(env.GITHUB_STEP_SUMMARY, `${summary.join("\n\n")}\n`);
}
