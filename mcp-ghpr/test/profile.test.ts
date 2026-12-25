import assert from "node:assert/strict";
import { createServer } from "node:net";
import { join } from "node:path";
import { test } from "node:test";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { StdioClientTransport } from "@modelcontextprotocol/sdk/client/stdio.js";
import {
  coerceExactRevisions,
  registerProfileTools,
  scanExactRevisions,
  type ProfileTransport,
  type ProfileTransportResponse,
} from "../src/profile.ts";
import {
  registerSavedViewsTools,
  type SavedViewsResponse,
  type SavedViewsTransport,
} from "../src/saved-views.ts";

// The profile and Team Ops surface (contract v2.10 §5.1–§5.5). What these tests protect:
//   * the tool sends the documented command and nothing else;
//   * `profile_id` reaches the wire only when a caller asked for it, so an old call is unchanged;
//   * a missing timestamp stays null instead of becoming a date;
//   * every refusal code carries a next step a model can act on.

async function withProfileTools(
  transport: ProfileTransport,
): Promise<{ client: Client; close: () => Promise<void> }> {
  const server = new McpServer({ name: "test-server", version: "0.0.0" });
  registerProfileTools(server, transport);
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

async function withSavedViewTools(
  transport: SavedViewsTransport,
): Promise<{ client: Client; close: () => Promise<void> }> {
  const server = new McpServer({ name: "test-server", version: "0.0.0" });
  registerSavedViewsTools(server, transport);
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

function profilesAnswer(overrides: Partial<ProfileTransportResponse> = {}): ProfileTransportResponse {
  return {
    ok: true,
    profiles: {
      revision: 7,
      isReadOnly: false,
      activeProfileID: "personal-default",
      profiles: [
        {
          id: "personal-default",
          name: "Personal",
          kind: "personal",
          pinnedViewIDs: ["builtin-all"],
          memberCount: 0,
          // The app omits a timestamp it never recorded; both spellings must reach null.
          updatedAt: null,
        },
        {
          id: "team-sampleorg",
          name: "SampleOrg",
          kind: "team",
          pinnedViewIDs: [],
          memberCount: 12,
          createdAt: "2026-12-10T09:00:00Z",
          updatedAt: "2026-12-11T09:00:00Z",
        },
      ],
    },
    ...overrides,
  };
}

test("list_profiles sends profiles_list and reports an unknown timestamp as null", async () => {
  let sent: Record<string, unknown> | undefined;
  const { client, close } = await withProfileTools(async (request) => {
    sent = request;
    return profilesAnswer();
  });
  try {
    const result = await client.callTool({ name: "list_profiles", arguments: {} });
    assert.deepEqual(sent, { command: "profiles_list" });
    const structured = result.structuredContent as {
      revision: number;
      active_profile_id: string;
      is_read_only: boolean;
      profiles: { id: string; created_at: string | null; updated_at: string | null }[];
    };
    assert.equal(structured.revision, 7);
    assert.equal(structured.active_profile_id, "personal-default");
    assert.equal(structured.is_read_only, false);
    assert.equal(structured.profiles[0].updated_at, null, "an unknown timestamp must stay null");
    assert.equal(structured.profiles[0].created_at, null);
    assert.equal(structured.profiles[1].updated_at, "2026-12-11T09:00:00Z");
    // The text form is where a person reads it, so it carries the dash instead of `null`.
    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.match(text, /updated —/);
    assert.match(text, /^\* personal-default/m, "the active profile is marked");
  } finally {
    await close();
  }
});

test("get_team_ops_summary asks for the Team Ops report and prints the app's own markdown", async () => {
  let sent: Record<string, unknown> | undefined;
  const markdown = "## Cards\nactive: 4\nblocked: unknown\n";
  const { client, close } = await withProfileTools(async (request) => {
    sent = request;
    return { ok: true, team: { profileID: "team-sampleorg", revision: 12, markdown } };
  });
  try {
    const result = await client.callTool({ name: "get_team_ops_summary", arguments: {} });
    assert.deepEqual(sent, { command: "team_bottlenecks" });
    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.equal(text, markdown, "the app's rendering is passed through untouched");
    const structured = result.structuredContent as { profile_id: string; revision: number };
    assert.equal(structured.profile_id, "team-sampleorg");
    assert.equal(structured.revision, 12);
  } finally {
    await close();
  }
});

const refusalCases: { code: string; expects: RegExp }[] = [
  { code: "profile_not_found", expects: /list_profiles/ },
  { code: "profile_read_only", expects: /update the app/i },
  { code: "profile_invalid", expects: /Settings/ },
  { code: "profile_revision_conflict", expects: /retry once/i },
  { code: "data_unavailable", expects: /has not collected this data yet/ },
];

test("every profile refusal explains what to do next", async () => {
  for (const { code, expects } of refusalCases) {
    const { client, close } = await withProfileTools(async () => ({
      ok: false,
      error: { code, message: "PRDashboard refused the request.", details: { revision: 9 } },
    }));
    try {
      const result = await client.callTool({ name: "list_profiles", arguments: {} });
      assert.equal(result.isError, true, `${code} should be an error`);
      const text = (result.content as { type: string; text: string }[])[0].text;
      // The app's sentence stays first: a wrapper that replaces it hides what went wrong.
      assert.match(text, /PRDashboard refused the request\./);
      assert.match(text, expects, `${code} has no actionable hint`);
    } finally {
      await close();
    }
  }
});

test("a Saved View refusal now carries the same profile hints", async () => {
  const { client, close } = await withSavedViewTools(async () => ({
    ok: false,
    error: { code: "profile_read_only", message: "Profiles are read-only." },
  }) as SavedViewsResponse);
  try {
    const result = await client.callTool({ name: "list_views", arguments: {} });
    assert.equal(result.isError, true);
    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.match(text, /update the app/i);
  } finally {
    await close();
  }
});

test("profile_id reaches the wire only when a caller names one", async () => {
  const requests: Record<string, unknown>[] = [];
  const transport: SavedViewsTransport = async (request) => {
    requests.push(request);
    return {
      ok: true,
      views: { revision: 1, isReadOnly: false, activeProfileID: "personal-default", views: [] },
    } as unknown as SavedViewsResponse;
  };
  const { client, close } = await withSavedViewTools(transport);
  try {
    await client.callTool({ name: "list_views", arguments: {} });
    // A caller that says nothing must send nothing: an added key would change the bytes on the
    // wire for every existing client (§6.1 #20).
    assert.deepEqual(requests[0], { command: "views_list" });

    await client.callTool({ name: "list_views", arguments: { profile_id: "team-sampleorg" } });
    assert.deepEqual(requests[1], { command: "views_list", profileID: "team-sampleorg" });
  } finally {
    await close();
  }
});

// A real `FNV1a` hash exceeds `2^53`, so a plain `JSON.parse` rounds it. These tests protect the
// exact-decimal path: the digits must survive from the raw response, through `coerceExactRevisions`,
// to both the printed text and `structuredContent` — otherwise `profile use --revision` never matches.

/** `2^53 + 1`: the smallest integer a `double` cannot represent exactly. */
const ABOVE_SAFE = "9007199254740993";
/** `2^64 - 1`: the largest `UInt64`, a plausible `FNV1a` value and an extreme boundary. */
const UINT64_MAX = "18446744073709551615";

test("scanExactRevisions finds the structural revision at each documented path", () => {
  assert.deepEqual(scanExactRevisions(`{"profiles":{"revision":${UINT64_MAX}}}`), [
    { path: "profiles.revision", digits: UINT64_MAX },
  ]);
  assert.deepEqual(scanExactRevisions(`{"team":{"profileID":"t","revision":${ABOVE_SAFE},"markdown":"x"}}`), [
    { path: "team.revision", digits: ABOVE_SAFE },
  ]);
  assert.deepEqual(
    scanExactRevisions(`{"error":{"code":"profile_revision_conflict","details":{"revision":${ABOVE_SAFE}}}}`),
    [{ path: "error.details.revision", digits: ABOVE_SAFE }],
  );
});

test("a revision literal inside team.markdown is never mistaken for the field", () => {
  // The app renders arbitrary markdown, which can itself quote JSON. A scanner that ignores string
  // boundaries would rewrite this text; that is the failure this case pins.
  const markdown = 'see {"revision":123} and "revision": 456 in the diff';
  const raw = `{"ok":true,"schemaVersion":2,"team":{"profileID":"team-sampleorg","revision":${UINT64_MAX},"markdown":${JSON.stringify(markdown)}}}`;
  const found = scanExactRevisions(raw);
  assert.deepEqual(found, [{ path: "team.revision", digits: UINT64_MAX }]);
  const coerced = coerceExactRevisions(JSON.parse(raw) as ProfileTransportResponse, raw);
  assert.equal(coerced.team?.markdown, markdown, "the markdown is passed through untouched");
  assert.equal(coerced.team?.revision, UINT64_MAX);
});

test("coerceExactRevisions replaces the rounded number with every exact digit", () => {
  for (const revision of [ABOVE_SAFE, UINT64_MAX]) {
    const raw = `{"ok":true,"schemaVersion":2,"team":{"profileID":"t","revision":${revision},"markdown":"m"}}`;
    // Sanity: a plain parse really has lost the value, else this test proves nothing.
    assert.notEqual(String((JSON.parse(raw) as { team: { revision: number } }).team.revision), revision);
    const coerced = coerceExactRevisions(JSON.parse(raw) as ProfileTransportResponse, raw);
    assert.equal(coerced.team?.revision, revision, "the exact decimal survives");
  }
});

test("coerceExactRevisions carries the conflict revision on error.details", () => {
  const raw = `{"ok":false,"schemaVersion":2,"error":{"code":"profile_revision_conflict","message":"m","details":{"revision":${UINT64_MAX}}}}`;
  const coerced = coerceExactRevisions(JSON.parse(raw) as ProfileTransportResponse, raw);
  assert.equal(coerced.error?.details?.revision, UINT64_MAX);
});

test("a revision-bearing response with no exact token fails instead of rounding", () => {
  // A payload that says it has a revision but whose bytes do not carry the number (e.g. an older
  // producer, or a shape this MCP does not understand) must refuse, never print a rounded value.
  const raw = `{"ok":true,"schemaVersion":2,"profiles":{"revision":null,"isReadOnly":false,"activeProfileID":"p","profiles":[]}}`;
  assert.throws(
    () => coerceExactRevisions(JSON.parse(raw) as ProfileTransportResponse, raw),
    /did not include the revision/,
  );
});

test("a revision at an unexpected path fails instead of being used", () => {
  const raw = `{"ok":true,"schemaVersion":2,"views":{"revision":${ABOVE_SAFE}}}`;
  assert.throws(
    () => coerceExactRevisions(JSON.parse(raw) as ProfileTransportResponse, raw),
    /unexpected place/,
  );
});

test("two structural revisions fail instead of guessing one", () => {
  const raw = `{"ok":true,"schemaVersion":2,"profiles":{"revision":${ABOVE_SAFE}},"team":{"profileID":"t","revision":${ABOVE_SAFE},"markdown":"m"}}`;
  assert.throws(
    () => coerceExactRevisions(JSON.parse(raw) as ProfileTransportResponse, raw),
    /a revision twice|carried 2/,
  );
});

test("the real process keeps the exact revision from a real socket through to the tool output", async () => {
  // End-to-end across the language boundary the bug lived on: the app writes a bare 64-bit number,
  // Node parses it, and the tool must still print every digit. `UINT64_MAX` is the extreme; a real
  // FNV1a hash is in the same `> 2^53` regime. The fake socket speaks the app's exact wire shape.
  const socketPath = `/tmp/ghpr-mcp-rev-${process.pid}-${Math.floor(Math.random() * 1e6)}.sock`;
  const listResponse = `{"ok":true,"schemaVersion":2,"profiles":{"revision":${UINT64_MAX},"isReadOnly":false,"activeProfileID":"personal-default","profiles":[{"id":"personal-default","name":"Personal","kind":"personal","pinnedViewIDs":[],"memberCount":0}]}}`;
  const teamResponse = `{"ok":true,"schemaVersion":2,"team":{"profileID":"personal-default","revision":${UINT64_MAX},"markdown":"## Cards\\nactive: 4\\n"}}`;

  const server = createServer((socket) => {
    let buffer = "";
    socket.on("data", (chunk) => {
      buffer += chunk.toString("utf8");
      const newline = buffer.indexOf("\n");
      if (newline === -1) return;
      const request = JSON.parse(buffer.slice(0, newline)) as { command: string };
      const response = request.command === "profiles_list" ? listResponse : teamResponse;
      socket.end(response + "\n");
    });
  });
  await new Promise<void>((resolve) => server.listen(socketPath, resolve));

  const transport = new StdioClientTransport({
    command: process.execPath,
    args: [join(import.meta.dirname, "..", "dist", "index.js")],
    env: { ...process.env, GHPR_SOCKET_PATH: socketPath } as Record<string, string>,
    stderr: "pipe",
  });
  const client = new Client({ name: "revision-e2e", version: "0.0.0" });
  await client.connect(transport);
  try {
    const listed = await client.callTool({ name: "list_profiles", arguments: {} });
    assert.equal(listed.isError, undefined);
    const listStructured = listed.structuredContent as { revision: string };
    assert.equal(listStructured.revision, UINT64_MAX, "structuredContent keeps every digit");
    const listText = (listed.content as { type: string; text: string }[])[0].text;
    assert.match(listText, new RegExp(`revision ${UINT64_MAX}`), "the printed header keeps every digit");

    const team = await client.callTool({ name: "get_team_ops_summary", arguments: {} });
    const teamStructured = team.structuredContent as { revision: string };
    assert.equal(teamStructured.revision, UINT64_MAX);
  } finally {
    await client.close();
    await new Promise<void>((resolve) => server.close(() => resolve()));
  }
});
