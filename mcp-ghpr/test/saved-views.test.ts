import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createServer } from "node:net";
import { join } from "node:path";
import { test } from "node:test";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import {
  registerSavedViewsResources,
  registerSavedViewsTools,
  SavedViewsToolError,
  type SavedViewsResponse,
  type SavedViewsTransport,
} from "../src/saved-views.ts";

// One fixture file, two implementations: the Swift side writes it and fails a test when the app
// stops producing it; this side fails when a tool stops sending it. Neither can drift silently.

interface FixtureCall {
  name: string;
  tool: string;
  arguments: Record<string, unknown>;
  request: string;
  response: string;
}

interface Fixture {
  contractVersion: number;
  calls: FixtureCall[];
}

function fixtures(): Fixture {
  const path = join(import.meta.dirname, "..", "fixtures", "saved-views-calls.json");
  return JSON.parse(readFileSync(path, "utf8")) as Fixture;
}

async function withTools(
  transport: SavedViewsTransport,
): Promise<{ client: Client; close: () => Promise<void> }> {
  const server = new McpServer({ name: "test-server", version: "0.0.0" });
  registerSavedViewsTools(server, transport);
  registerSavedViewsResources(server, transport);
  const client = new Client({ name: "test-client", version: "0.0.0" });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  await Promise.all([server.connect(serverTransport), client.connect(clientTransport)]);
  return {
    client,
    close: async () => {
      await client.close();
      await server.close();
    },
  };
}

test("every call sends the request the shared fixture pins", async () => {
  const { calls } = fixtures();
  const tools = new Set(calls.map((call) => call.tool));
  assert.equal(tools.size, 6, "the fixture should cover every Saved Views tool");
  // Shortest call plus at least one call that sets a non-default argument, per tool.
  for (const tool of tools) {
    assert.ok(
      calls.filter((call) => call.tool === tool).length >= 2,
      `${tool} has no non-default fixture call, so ignoring an argument would go unnoticed`,
    );
  }

  for (const call of calls) {
    const expected = JSON.parse(call.request) as Record<string, unknown>;
    let sent: Record<string, unknown> | undefined;
    const { client, close } = await withTools(async (request) => {
      sent = request;
      return JSON.parse(call.response) as SavedViewsResponse;
    });
    try {
      await client.callTool({ name: call.tool, arguments: call.arguments });
    } finally {
      await close();
    }
    assert.deepEqual(sent, expected, `${call.name} sent a request the app does not expect`);
  }
});

test("every tool answers from the fixture's response", async () => {
  const { calls } = fixtures();
  // The first call for each tool is its shortest form.
  const byTool = new Map<string, FixtureCall>();
  for (const call of calls) if (!byTool.has(call.tool)) byTool.set(call.tool, call);

  const list = byTool.get("list_views")!;
  {
    const { client, close } = await withTools(async () => JSON.parse(list.response));
    try {
      const result = await client.callTool({ name: "list_views", arguments: list.arguments });
      const views = (result.structuredContent as { views: { id: string; total_count: number | null }[] }).views;
      assert.equal(views.length, 2);
      assert.equal(views[0].id, "release-3-10");
      assert.equal(views[1].id, "release-3-11");
      // The fixture's view has a known membership, so its counts are numbers, not null.
      assert.equal(views[0].total_count, 3);
      // The milestone view has none, so its counts are absent rather than zero.
      assert.equal(views[1].total_count, null);
    } finally {
      await close();
    }
  }

  const blockers = byTool.get("get_pr_blockers")!;
  {
    const { client, close } = await withTools(async () => JSON.parse(blockers.response));
    try {
      const result = await client.callTool({ name: "get_pr_blockers", arguments: blockers.arguments });
      const content = result.structuredContent as {
        number: number;
        checks: { total: number | null };
        threads: { items: { path: string }[]; total: number | null };
      };
      assert.equal(content.number, 7, "the named PR is the one answered for");
      assert.equal(content.checks.total, 1);
      assert.deepEqual(content.threads.items.map((thread) => thread.path), ["a.swift"]);
      assert.equal(content.threads.total, 1);
    } finally {
      await close();
    }
  }

  const digest = byTool.get("get_digest")!;
  {
    const fixtureResponse = JSON.parse(digest.response) as SavedViewsResponse;
    const { client, close } = await withTools(async () => fixtureResponse);
    try {
      const result = await client.callTool({ name: "get_digest", arguments: digest.arguments });
      const text = (result.content as { type: string; text: string }[])[0].text;
      // The app rendered it; this side must not add a line or re-wrap it.
      assert.equal(text, fixtureResponse.digest!.markdown);
    } finally {
      await close();
    }
  }
});

test("an unreadable source arrives as unknown rather than empty", async () => {
  const response: SavedViewsResponse = {
    ok: true,
    schemaVersion: 2,
    viewQuery: {
      view: {
        id: "v",
        name: "Mine",
        kind: "search",
        scope: "personal",
        isPinned: false,
        isHidden: false,
        totalCount: 1,
        blockedCount: 1,
        readyCount: 0,
      },
      generatedAt: "2026-12-09T02:00:00Z",
      items: [
        {
          repository: "SampleOrg/sampleorg",
          number: 7,
          title: "Fix 7",
          stage: "blocked",
          primaryActor: "me",
          detail: {
            checks: { items: [], total: null, truncated: null },
            threads: { items: [], total: null, truncated: null },
            incompleteSources: ["ci", "reviewThreads"],
          },
        },
      ],
      viewTotalCount: 1,
      matchedCount: 1,
      truncated: false,
      incompleteSources: ["ci", "reviewThreads"],
    },
  };
  const { client, close } = await withTools(async () => response);
  try {
    const result = await client.callTool({
      name: "get_pr_blockers",
      arguments: { view_id: "v", repository: "sampleorg/SAMPLEORG", number: 7 },
    });
    assert.notEqual(result.isError, true, "repository casing must not hide the selected row");
    const content = result.structuredContent as {
      checks: { total: number | null };
      threads: { total: number | null };
      incomplete_sources: string[];
    };
    assert.equal(content.checks.total, null, "an unread source must not report zero checks");
    assert.equal(content.threads.total, null);
    assert.deepEqual(content.incomplete_sources, ["ci", "reviewThreads"]);
    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.match(text, /checks: unknown/);
  } finally {
    await close();
  }
});

test("a command the running app does not know is reported as an update problem", async () => {
  const response: SavedViewsResponse = {
    ok: false,
    error: { code: "unsupported_command", message: "Unsupported command: views_list" },
  };
  const { client, close } = await withTools(async () => response);
  try {
    // The MCP runtime turns a thrown tool error into an error result rather than a rejection,
    // so this asserts on what a client actually receives.
    const result = await client.callTool({ name: "list_views", arguments: {} });
    assert.equal(result.isError, true);
    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.match(text, /Unsupported command: views_list/);
    assert.match(text, /update the app/i);
  } finally {
    await close();
  }
});

test("unknown stages are passed on unchanged", async () => {
  const response: SavedViewsResponse = {
    ok: true,
    viewQuery: {
      view: {
        id: "v",
        name: "Mine",
        kind: "search",
        scope: "personal",
        isPinned: false,
        isHidden: false,
        totalCount: 1,
        blockedCount: 0,
        readyCount: 0,
      },
      generatedAt: "2026-12-09T02:00:00Z",
      items: [{ repository: "SampleOrg/sampleorg", number: 3, title: "Fix 3", stage: "queued_v9", primaryActor: "nobody" }],
      viewTotalCount: 1,
      matchedCount: 1,
      truncated: false,
      incompleteSources: [],
    },
  };
  const { client, close } = await withTools(async () => response);
  try {
    const result = await client.callTool({ name: "query_view", arguments: { view_id: "v" } });
    const content = result.structuredContent as {
      items: { stage: string | null; primary_actor: string | null }[];
    };
    // No folding into a known default: the reader decides what an unrecognised stage means.
    assert.equal(content.items[0].stage, "queued_v9");
    assert.equal(content.items[0].primary_actor, "nobody");
  } finally {
    await close();
  }
});

test("the real process answers through a real socket", async () => {
  const { calls } = fixtures();
  const byCommand = new Map<string, FixtureCall>();
  for (const call of calls) {
    const request = JSON.parse(call.request) as { command: string };
    byCommand.set(request.command, call);
  }

  // A Unix socket path must stay short: the OS limit is well under the temp dir's length.
  const socketPath = `/tmp/ghpr-mcp-${process.pid}-${Math.floor(Math.random() * 1e6)}.sock`;
  const seen: Record<string, unknown>[] = [];

  const server = createServer((socket) => {
    let buffer = "";
    socket.on("data", (chunk) => {
      buffer += chunk.toString("utf8");
      const newline = buffer.indexOf("\n");
      if (newline === -1) return;
      const request = JSON.parse(buffer.slice(0, newline)) as { command: string };
      seen.push(request);
      const call = byCommand.get(request.command);
      if (!call) {
        socket.end(JSON.stringify({ schemaVersion: 2, ok: false, error: { code: "unsupported_command", message: `Unsupported command: ${request.command}` } }) + "\n");
        return;
      }
      socket.end(call.response.trimEnd() + "\n");
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, resolve));

  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [join(import.meta.dirname, "..", "dist", "index.js")],
    env: { ...process.env, GHPR_SOCKET_PATH: socketPath } as Record<string, string>,
    stderr: "pipe",
  });
  const client = new Client({ name: "fixture-client", version: "0.0.0" });
  await client.connect(transport);

  try {
    const listed = await client.callTool({ name: "list_views", arguments: {} });
    assert.equal(listed.isError, undefined);
    const views = (listed.structuredContent as { views: { id: string }[] }).views;
    assert.deepEqual(views.map((view) => view.id), ["release-3-10", "release-3-11"]);

    const digestCall = byCommand.get("view_digest")!;
    const digest = await client.callTool({ name: "get_digest", arguments: digestCall.arguments });
    const text = (digest.content as { type: string; text: string }[])[0].text;
    assert.equal(text, (JSON.parse(digestCall.response) as SavedViewsResponse).digest!.markdown);

    // The process sent exactly what the app expects, not a near miss that happened to work.
    const expected = JSON.parse(digestCall.request);
    assert.deepEqual(seen.find((request) => request.command === "view_digest"), expected);
  } finally {
    await client.close();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
});

function callFor(name: string): FixtureCall {
  const found = fixtures().calls.find((call) => call.name === name);
  assert.ok(found, `missing fixture call ${name}`);
  return found;
}

test("a milestone can be named by repo and title, and says why it cannot be answered", async () => {
  const fixtureCall = callFor("milestone-ad-hoc");
  const response = JSON.parse(fixtureCall.response) as SavedViewsResponse;
  assert.equal(response.ok, false, "an ad hoc milestone without collected data must be refused");

  const { client, close } = await withTools(async () => response);
  try {
    const result = await client.callTool({
      name: "get_milestone_status",
      arguments: fixtureCall.arguments,
    });
    assert.equal(result.isError, true);
    const text = (result.content as { type: string; text: string }[])[0].text;
    // Explicitly unavailable, not an empty milestone.
    assert.match(text, /data_unavailable|has not collected/);
  } finally {
    await close();
  }
});

test("a milestone whose membership is unknown keeps its counts and says so", async () => {
  const fixtureCall = callFor("milestone-membership-unknown");
  const { client, close } = await withTools(async () => JSON.parse(fixtureCall.response) as SavedViewsResponse);
  try {
    const result = await client.callTool({
      name: "get_milestone_status",
      arguments: fixtureCall.arguments,
    });
    assert.equal(result.isError, undefined, "counts that were read are the answer, not an error");
    const structured = result.structuredContent as {
      merged_count: number | null;
      open_count: number | null;
      membership_known: boolean | null;
      blocking_prs: unknown[];
      risks: unknown[];
    };
    // Three separate facts, asserted separately: unknown is not zero, and it does not swallow the
    // counts that were read.
    assert.equal(structured.membership_known, false);
    assert.equal(structured.merged_count, 4);
    assert.equal(structured.open_count, 2);
    assert.deepEqual(structured.blocking_prs, []);

    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.match(text, /Membership unknown/, text);
    assert.match(text, /4 merged/, "the counts are still printed");
    // The empty lists are "not looked at", never "none".
    assert.doesNotMatch(text, /No risks or blocking pull requests/, text);
    // The fixture now carries the real gap set — every source — and none of it is printed here,
    // because with no member list those details have nothing to be complete against.
    assert.equal((structured as { incomplete_sources: string[] }).incomplete_sources.length, 7);
    assert.doesNotMatch(text, /PR details incomplete/, text);
  } finally {
    await close();
  }
});

test("only a known membership may report that a milestone has nothing blocking", async () => {
  const fixtureCall = callFor("milestone-by-view");
  const known = JSON.parse(fixtureCall.response) as SavedViewsResponse;
  const unknown = JSON.parse(callFor("milestone-membership-unknown").response) as SavedViewsResponse;

  const withMembership = (source: SavedViewsResponse, membershipKnown: boolean | undefined) => {
    const copy = JSON.parse(JSON.stringify(source)) as SavedViewsResponse;
    const milestone = copy.milestone!;
    milestone.risks = [];
    milestone.blockingPrs = [];
    if (membershipKnown === undefined) delete milestone.membershipKnown;
    else milestone.membershipKnown = membershipKnown;
    return copy;
  };

  const textFor = async (response: SavedViewsResponse) => {
    const { client, close } = await withTools(async () => response);
    try {
      const result = await client.callTool({ name: "get_milestone_status", arguments: fixtureCall.arguments });
      return (result.content as { type: string; text: string }[])[0].text;
    } finally {
      await close();
    }
  };

  const knownText = await textFor(withMembership(known, true));
  assert.match(knownText, /No risks or blocking pull requests/);
  // The mirror of the loop below: without this, making the unknown sentence unconditional would
  // print it beside "No risks or blocking pull requests" and stay green.
  assert.doesNotMatch(knownText, /Membership unknown/, "a known membership is not unknown");
  // Absent is unknown, exactly like false: an older app must not be read as "looked and found none".
  for (const value of [false, undefined] as (boolean | undefined)[]) {
    const text = await textFor(withMembership(known, value));
    assert.doesNotMatch(text, /No risks or blocking pull requests/, text);
    assert.match(text, /Membership unknown/, text);
  }
});

test("a thread with no path stays in the answer, with the placeholder only in the text", async () => {
  const fixtureCall = callFor("get-pr-blockers");
  const response = JSON.parse(fixtureCall.response) as {
    viewQuery: { items: { detail?: { threads?: { items: { path: string; summary: string }[]; total?: number | null } } }[] };
  };
  const threads = response.viewQuery.items[0].detail?.threads;
  assert.ok(threads && threads.items.length === 1, "the fixture answers one thread");
  threads.items[0].path = "";

  const { client, close } = await withTools(async () => response as unknown as SavedViewsResponse);
  try {
    const result = await client.callTool({ name: "get_pr_blockers", arguments: fixtureCall.arguments });
    const structured = result.structuredContent as { threads: { items: { path: string }[]; total: number | null } };
    // The data says "no path" by saying nothing; it must not hand a consumer a directory name.
    assert.deepEqual(structured.threads.items.map((thread) => thread.path), [""]);
    assert.equal(structured.threads.total, 1, "the thread is still a thread");

    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.match(text, /- \(file unknown\): rename this/, text);
  } finally {
    await close();
  }
});

test("a known membership names the detail sources it could not read, and a complete one stays quiet", async () => {
  const fixtureCall = callFor("milestone-by-view");
  const base = JSON.parse(fixtureCall.response) as SavedViewsResponse;

  const textFor = async (gaps: string[]) => {
    const copy = JSON.parse(JSON.stringify(base)) as SavedViewsResponse;
    copy.milestone!.incompleteSources = gaps;
    const { client, close } = await withTools(async () => copy);
    try {
      const result = await client.callTool({ name: "get_milestone_status", arguments: fixtureCall.arguments });
      return (result.content as { type: string; text: string }[])[0].text;
    } finally {
      await close();
    }
  };

  const gapped = await textFor(["ci", "reviews"]);
  assert.match(gapped, /PR details incomplete: ci, reviews/);
  // Same mirror as the Swift cell: gaps must not smuggle in the unknown sentence.
  assert.doesNotMatch(gapped, /Membership unknown/, gapped);
  const complete = await textFor([]);
  assert.doesNotMatch(complete, /PR details incomplete/, "nothing missing, nothing to report");
  assert.doesNotMatch(complete, /Membership unknown/, complete);
});

test("an old reading says when it was read, and a missing time hides only the time", async () => {
  const fixtureCall = callFor("milestone-by-view");
  const base = JSON.parse(fixtureCall.response) as SavedViewsResponse;

  const textFor = async (source: SavedViewsResponse) => {
    const { client, close } = await withTools(async () => source);
    try {
      const result = await client.callTool({ name: "get_milestone_status", arguments: fixtureCall.arguments });
      return {
        text: (result.content as { type: string; text: string }[])[0].text,
        structured: result.structuredContent as { counts_read_at: string | null; counts_stale: boolean | null },
      };
    } finally {
      await close();
    }
  };

  const stale = JSON.parse(JSON.stringify(base)) as SavedViewsResponse;
  stale.milestone!.stale = true;
  stale.milestone!.fetchedAt = "2026-12-09T01:00:00Z";
  const old = await textFor(stale);
  assert.match(old.text, /\(counts read 2026-12-09T01:00:00Z\)/, old.text);
  assert.equal(old.structured.counts_stale, true);
  assert.equal(old.structured.counts_read_at, "2026-12-09T01:00:00Z");

  const fresh = JSON.parse(JSON.stringify(base)) as SavedViewsResponse;
  fresh.milestone!.stale = false;
  fresh.milestone!.fetchedAt = "2026-12-09T01:00:00Z";
  assert.doesNotMatch((await textFor(fresh)).text, /counts read/);

  // No time at all: the counts stay, and the unknown time is null rather than "fresh".
  const noTime = JSON.parse(JSON.stringify(base)) as SavedViewsResponse;
  delete noTime.milestone!.fetchedAt;
  delete noTime.milestone!.stale;
  const absent = await textFor(noTime);
  assert.equal(absent.structured.counts_stale, null);
  assert.equal(absent.structured.counts_read_at, null);
  assert.match(absent.text, /17 merged/, "an unknown reading time never hides the counts");
});

test("every field whose absence would let a reader conclude something false is named in the description", async () => {
  // get_milestone_status declares no outputSchema, so this description is the only place a model can
  // learn what the fields mean. A field missing here is not a formatting gap: it is the one position
  // where "empty means nobody looked" could be stated, left empty.
  //
  // The list is deliberately narrow. A key belongs here only if its absence — or its empty value with
  // no explanation — produces an affirmative sentence a reader would act on. `due_on` missing is only
  // a missing field; `risks: []` with nothing said reads as "this milestone has no risks".
  const silentMeansWrong: Record<string, string> = {
    merged_count: "an absent count reads as no merge progress to report",
    open_count: "an absent count reads as no open work",
    membership_known: 'empty risks, stage counts and blocking PRs read as "none of those exist"',
    risks: "an absent risk list reads as no risks",
    stage_counts: "absent stage counts read as no PRs in any stage",
    blocking_prs: "an absent list reads as nothing blocking",
    counts_read_at: "an old reading reads as a fresh one",
    counts_stale: "a stale reading reads as a fresh one",
    closed_unmerged_count: "an absent count reads as nothing was abandoned",
    incomplete_sources: "an empty completeness list reads as \"this answer is complete\"",
  };

  // Every other key the answer carries, each harmless on its own: nothing a reader could conclude
  // wrongly from one of them going missing. Spelling them out is the point — a new field must be
  // placed in one of the two lists, so the test asks the question before a reviewer has to.
  const harmless: Record<string, string> = {
    generated_at: "the time the answer was built; nothing is concluded from it",
    repository: "naming, not a claim",
    title: "naming, not a claim",
    due_on: "absent is a missing field, not a false conclusion",
  };

  const fixtureCall = callFor("milestone-by-view");
  const { client, close } = await withTools(async () => JSON.parse(fixtureCall.response) as SavedViewsResponse);
  try {
    const tools = await client.listTools();
    const tool = tools.tools.find((candidate) => candidate.name === "get_milestone_status");
    assert.ok(tool, "the tool is registered");
    const description = tool.description ?? "";

    const result = await client.callTool({ name: "get_milestone_status", arguments: fixtureCall.arguments });
    const structured = result.structuredContent as Record<string, unknown>;

    for (const [key, wrongConclusion] of Object.entries(silentMeansWrong)) {
      assert.ok(key in structured, `${key} is no longer returned; the list below is out of date`);
      assert.ok(
        description.includes(key),
        `\`${key}\` is returned but never explained: without it, ${wrongConclusion}`,
      );
    }

    // The list above can only catch a key being removed from it. Classifying every key catches the
    // other direction, which is how this hole appeared in the first place: a field that is newly
    // returned and belongs to neither list.
    const classified = new Set([...Object.keys(silentMeansWrong), ...Object.keys(harmless)]);
    const unclassified = Object.keys(structured).filter((key) => !classified.has(key));
    assert.deepEqual(
      unclassified,
      [],
      "a returned field must be classified: either its absence would let a reader conclude something " +
        "false (add it above with that conclusion), or it is harmless on its own (add it to `harmless`)",
    );
  } finally {
    await close();
  }
});

test("a milestone with neither a view nor a repo and title is refused before any request", async () => {
  let sent = 0;
  const { client, close } = await withTools(async () => {
    sent += 1;
    throw new Error("should not reach the socket");
  });
  try {
    const result = await client.callTool({ name: "get_milestone_status", arguments: { repo: "SampleOrg/sampleorg" } });
    assert.equal(result.isError, true);
    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.match(text, /requires 'view_id', or 'repo' with 'milestone_title'/);
    assert.equal(sent, 0);
  } finally {
    await close();
  }
});

test("a limit above the maximum is cut, not refused", async () => {
  const overCap = callFor("query-view-over-cap");
  const request = JSON.parse(overCap.request) as { limit: number };
  assert.equal(request.limit, 50);
  // The fixture call asks for 100; a validation error here would mean the two surfaces disagree.
  const { client, close } = await withTools(async () => JSON.parse(overCap.response));
  try {
    const result = await client.callTool({ name: "query_view", arguments: overCap.arguments });
    assert.equal(result.isError, undefined);
  } finally {
    await close();
  }
});

test("the three resources answer from the same app data as the tools", async () => {
  const digestCall = callFor("get-digest");
  const digestMarkdown = (JSON.parse(digestCall.response) as SavedViewsResponse).digest!.markdown;
  const listCall = callFor("list-views");
  const viewCall = callFor("query-view");

  const { client, close } = await withTools(async (request) => {
    const command = request.command as string;
    const source = command === "views_list" ? listCall : command === "view_digest" ? digestCall : viewCall;
    return JSON.parse(source.response) as SavedViewsResponse;
  });
  try {
    // Concrete resources and templates are listed separately by the protocol.
    const resources = await client.listResources();
    assert.deepEqual(resources.resources.map((resource) => resource.uri), ["ghpr://views"]);
    const templates = await client.listResourceTemplates();
    assert.deepEqual(
      templates.resourceTemplates.map((template) => template.uriTemplate).sort(),
      ["ghpr://milestones/{id}/digest", "ghpr://views/{id}"],
    );

    const views = await client.readResource({ uri: "ghpr://views" });
    const parsed = JSON.parse((views.contents[0] as { text: string }).text) as { views: { id: string }[] };
    assert.deepEqual(parsed.views.map((view) => view.id), ["release-3-10", "release-3-11"]);

    const digest = await client.readResource({ uri: "ghpr://milestones/release-3-10/digest" });
    // Byte-identical to the tool answer: the App renders once.
    assert.equal((digest.contents[0] as { text: string }).text, digestMarkdown);
  } finally {
    await close();
  }
});


test("list_views renders omitted counts as unknown and preserves real zero", async () => {
  const base = { name: "View", kind: "search", scope: "personal", isPinned: false, isHidden: false };
  const response: SavedViewsResponse = { ok: true, views: { views: [
    { ...base, id: "unknown" },
    { ...base, id: "partial", totalCount: 3 },
    { ...base, id: "empty", totalCount: 0, blockedCount: 0 },
  ] } };
  const { client, close } = await withTools(async () => response);
  try {
    const result = await client.callTool({ name: "list_views", arguments: {} });
    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.match(text, /unknown  View  search  counts unknown/);
    assert.match(text, /partial  View  search  3 PRs, blocked unknown/);
    assert.match(text, /empty  View  search  0 PRs, 0 blocked/);
    assert.doesNotMatch(text, /undefined/);
  } finally {
    await close();
  }
});
