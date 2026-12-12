import assert from "node:assert/strict";
import { test } from "node:test";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import {
  registerProfileTools,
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
          id: "team-kong",
          name: "Kong",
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
    return { ok: true, team: { profileID: "team-kong", revision: 12, markdown } };
  });
  try {
    const result = await client.callTool({ name: "get_team_ops_summary", arguments: {} });
    assert.deepEqual(sent, { command: "team_bottlenecks" });
    const text = (result.content as { type: string; text: string }[])[0].text;
    assert.equal(text, markdown, "the app's rendering is passed through untouched");
    const structured = result.structuredContent as { profile_id: string; revision: number };
    assert.equal(structured.profile_id, "team-kong");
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

    await client.callTool({ name: "list_views", arguments: { profile_id: "team-kong" } });
    assert.deepEqual(requests[1], { command: "views_list", profileID: "team-kong" });
  } finally {
    await close();
  }
});
