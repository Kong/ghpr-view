import { z } from "zod";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";

/**
 * Profiles and Team Ops over the local socket (contract v2.10 §5.1–§5.5).
 *
 * Two tools, no `ghpr_` prefix, matching the other fourteen: `list_profiles` and
 * `get_team_ops_summary`. Everything profile-scoped elsewhere reuses `profileIdSchema` and
 * `describeProfileFailure`, so a refusal is explained the same way on every tool.
 */

export interface ProfileSummaryPayload {
  id: string;
  name: string;
  kind: string;
  pinnedViewIDs: string[];
  memberCount?: number | null;
  createdAt?: string | null;
  updatedAt?: string | null;
}

export interface ProfilesPayload {
  /**
   * The file's `FNV1a` revision, as an exact decimal string.
   *
   * The wire writes it as a bare JSON number (a `UInt64`), and almost every hash exceeds `2^53`,
   * so a plain `JSON.parse` would round it — and a rounded revision no `profile_use` will ever
   * accept, defeating the compare-and-swap. `readResponse` rewrites this one structural number into
   * a string before parsing, so the value here is digit-for-digit what the app wrote.
   */
  revision: string;
  isReadOnly: boolean;
  activeProfileID: string;
  profiles: ProfileSummaryPayload[];
}

export interface TeamPayload {
  profileID: string;
  /** Exact decimal string; see `ProfilesPayload.revision`. */
  revision: string;
  markdown: string;
}

export interface ProfileTransportResponse {
  ok: boolean;
  profiles?: ProfilesPayload;
  team?: TeamPayload;
  error?: {
    code?: string;
    message?: string;
    /**
     * The revision a refused write was compared against (§5.3). Parsed as a number first (and thus
     * rounded); `coerceExactRevisions` overwrites it with the exact decimal string before any tool
     * reads it.
     */
    details?: { revision?: string | number };
  };
}

export type ProfileTransport = (
  request: Record<string, unknown>,
) => Promise<ProfileTransportResponse>;

export class ProfileToolError extends Error {
  constructor(
    message: string,
    readonly code: string = "internal_error",
    /**
     * Present only on `profile_revision_conflict`, so a caller can retry with it. An exact decimal
     * string: a 64-bit revision exceeds `2^53` and would lose digits as a `number`.
     */
    readonly revision?: string,
  ) {
    super(message);
  }
}

/** The next step for each refusal. A model can act on these; the bare message it cannot. */
const HINTS: Record<string, string> = {
  // Not profile-specific, but every surface needs them and the wording already existed in
  // `saved-views.ts`: one table means a new tool cannot ship without the sentences the older
  // ones have.
  unsupported_command: "The running PRDashboard predates this command; update the app.",
  data_unavailable:
    "PRDashboard has not collected this data yet; open the app and let it refresh.",
  profile_not_found:
    "Call list_profiles to see the ids this app knows, then use one of those.",
  profile_read_only:
    "Profiles were written by a newer PRDashboard, so this build only reads them; update the app to change profiles.",
  profile_invalid:
    "The profiles file failed validation; open Settings in PRDashboard to see what needs fixing.",
  profile_revision_conflict:
    "Profiles changed since this request was prepared; retry once with the revision from details.revision.",
};

/** Adds the actionable half to any profile refusal, keeping the app's own sentence first. */
export function describeProfileFailure(code: string, message: string): string {
  const hint = HINTS[code];
  return hint ? `${message} ${hint}` : message;
}

/** `profile_id` for every tool that maps to one of §5.2's seven scoped commands. */
export const profileIdSchema = z
  .string()
  .min(1)
  .optional()
  .describe(
    "Read as this profile id instead of the active one. Omit to follow the active profile.",
  );

function unwrap(response: ProfileTransportResponse): ProfileTransportResponse {
  if (response.ok) return response;
  const code = response.error?.code ?? "internal_error";
  const message = response.error?.message ?? "PRDashboard refused the request.";
  const revision = response.error?.details?.revision;
  throw new ProfileToolError(
    describeProfileFailure(code, message),
    code,
    typeof revision === "string" ? revision : undefined,
  );
}

/** A missing timestamp is null, never a fabricated date and never an empty string (§5.5). */
function stamp(value: string | null | undefined): string | null {
  return value ?? null;
}

function profileText(profile: ProfileSummaryPayload, active: string): string {
  const marker = profile.id === active ? "*" : " ";
  const updated = stamp(profile.updatedAt);
  return [
    `${marker} ${profile.id}`,
    profile.name,
    profile.kind,
    `${profile.pinnedViewIDs.length} pinned`,
    profile.memberCount == null ? "members unknown" : `${profile.memberCount} members`,
    // `—` in text, `null` in structuredContent: two audiences, two spellings, one fact.
    `updated ${updated ?? "—"}`,
  ].join("  ");
}

/**
 * The only JSON paths that carry a revision on the Local API wire. A revision anywhere else is a
 * schema the MCP does not understand, and reading it would mean guessing which 64-bit value it was.
 */
const EXACT_REVISION_PATHS = new Set([
  "profiles.revision",
  "team.revision",
  "error.details.revision",
]);

/** One structural `revision` found in the raw response, and where it was. */
export interface ExactRevision {
  path: string;
  /** The decimal token exactly as the app wrote it, never run through a JSON number parse. */
  digits: string;
}

/**
 * Reads every structural `revision` value out of a raw Local API response **without parsing it as a
 * number**, so all 64 bits survive.
 *
 * The wire writes the revision as a bare `UInt64` JSON number, and almost every `FNV1a` hash exceeds
 * `2^53` — the largest integer a JavaScript `Number` (a `double`) represents exactly. `JSON.parse`
 * would round it, producing a revision no `profile_use` accepts, so the compare-and-swap would fail
 * for a value the app itself reported correctly. The raw bytes do carry the exact digits; this
 * scanner reads them as text instead.
 *
 * It walks the JSON once, tracking string and escape state and a container/key stack, and records a
 * `revision` only where it appears as a **key's value** (never inside a string). A `"revision":123`
 * literal inside `team.markdown` — which the app can render verbatim — is inside a string, so it is
 * never mistaken for the field. The raw response is not modified.
 */
export function scanExactRevisions(text: string): ExactRevision[] {
  const found: ExactRevision[] = [];
  const stack: { kind: "root" | "object" | "array"; key: string | null; segment?: string }[] = [
    { kind: "root", key: null },
  ];
  const top = () => stack[stack.length - 1];
  const currentPath = (leaf: string): string => {
    const segments: string[] = [];
    for (let depth = 1; depth < stack.length; depth += 1) {
      const segment = stack[depth].segment;
      if (segment !== undefined) segments.push(segment);
    }
    segments.push(leaf);
    return segments.join(".");
  };

  let i = 0;
  const n = text.length;
  while (i < n) {
    const ch = text[i];
    if (ch === "{" || ch === "[") {
      stack.push({
        kind: ch === "{" ? "object" : "array",
        key: null,
        // The key that opened this container names its path segment.
        segment: top().key ?? undefined,
      });
      i += 1;
      continue;
    }
    if (ch === "}" || ch === "]") {
      stack.pop();
      top().key = null;
      i += 1;
      continue;
    }
    if (ch === ",") {
      top().key = null;
      i += 1;
      continue;
    }
    if (ch === ":" || ch === " " || ch === "\n" || ch === "\r" || ch === "\t") {
      i += 1;
      continue;
    }
    if (ch === '"') {
      // Read the whole string literal; a following `:` means it was a key, otherwise a value.
      let j = i + 1;
      let value = "";
      while (j < n) {
        if (text[j] === "\\") {
          value += text[j + 1] ?? "";
          j += 2;
          continue;
        }
        if (text[j] === '"') {
          j += 1;
          break;
        }
        value += text[j];
        j += 1;
      }
      let k = j;
      while (k < n && (text[k] === " " || text[k] === "\n" || text[k] === "\r" || text[k] === "\t")) {
        k += 1;
      }
      if (text[k] === ":") {
        top().key = value;
        i = k + 1;
      } else {
        // A string value under a `revision` key means the producer already chose a string form; the
        // MCP rejects that rather than guess (see `resolveExactRevision`).
        if (top().kind === "object" && top().key === "revision") {
          found.push({ path: currentPath("revision"), digits: value });
        }
        top().key = null;
        i = j;
      }
      continue;
    }
    if ((ch >= "0" && ch <= "9") || ch === "-") {
      let j = i;
      if (text[j] === "-") j += 1;
      while (j < n && text[j] >= "0" && text[j] <= "9") j += 1;
      if (top().kind === "object" && top().key === "revision") {
        found.push({ path: currentPath("revision"), digits: text.slice(i, j) });
      }
      top().key = null;
      i = j;
      continue;
    }
    i += 1;
  }
  return found;
}

/**
 * Resolves the single exact revision a response carries, or throws a clear refusal.
 *
 * Exactly one revision is expected on these responses (`profiles_list`, `profile_use`, `team_*`), and
 * it must sit at one of `EXACT_REVISION_PATHS`. Zero, more than one, a non-decimal token, or an
 * unexpected path all mean the MCP cannot state the revision the app would accept — so it fails
 * rather than fall back to a rounded number that would silently break every write.
 */
export function resolveExactRevision(text: string): string {
  const found = scanExactRevisions(text);
  if (found.length === 0) {
    throw new ProfileToolError(
      "The PRDashboard response did not include a revision, so this request cannot be prepared safely.",
      "invalid_response",
    );
  }
  if (found.length > 1) {
    throw new ProfileToolError(
      `The PRDashboard response carried ${found.length} revisions; refusing to guess which one to use.`,
      "invalid_response",
    );
  }
  const [only] = found;
  if (!EXACT_REVISION_PATHS.has(only.path)) {
    throw new ProfileToolError(
      "The PRDashboard response put a revision at an unexpected place; this MCP does not know how to read it safely.",
      "invalid_response",
    );
  }
  if (!/^\d+$/.test(only.digits)) {
    throw new ProfileToolError(
      "The PRDashboard reported a revision that is not a plain decimal integer.",
      "invalid_response",
    );
  }
  return only.digits;
}

/**
 * Replaces the rounded revision a `JSON.parse` produced with the exact decimal string read from the
 * raw bytes, at each place a profile/team/conflict response actually carries one.
 *
 * A success response fills at most one of `profiles`/`team`, and a conflict fills `error.details`.
 * The numbers under those keys are exactly the ones `JSON.parse` already rounded, so each is
 * overwritten with the scanner's digit-for-digit token. A revision-bearing payload whose token is
 * missing, an unexpected revision path, or more than one revision all fail loudly: the MCP refuses
 * rather than print a number no `profile_use` would accept.
 */
export function coerceExactRevisions(
  response: ProfileTransportResponse,
  text: string,
): ProfileTransportResponse {
  const found = scanExactRevisions(text);
  if (found.length > 1) {
    // Every Local API response fills at most one revision-bearing payload, so more than one means a
    // shape this MCP does not understand. Guessing which to use is how a wrong revision reaches a
    // write; refuse instead.
    throw new ProfileToolError(
      `The PRDashboard response carried ${found.length} revisions; refusing to guess which one to use.`,
      "invalid_response",
    );
  }
  const byPath = new Map<string, string>();
  for (const revision of found) {
    if (!EXACT_REVISION_PATHS.has(revision.path)) {
      throw new ProfileToolError(
        "The PRDashboard response put a revision at an unexpected place; this MCP does not know how to read it safely.",
        "invalid_response",
      );
    }
    if (byPath.has(revision.path)) {
      throw new ProfileToolError(
        "The PRDashboard response carried a revision twice; refusing to guess which one to use.",
        "invalid_response",
      );
    }
    if (!/^\d+$/.test(revision.digits)) {
      throw new ProfileToolError(
        "The PRDashboard reported a revision that is not a plain decimal integer.",
        "invalid_response",
      );
    }
    byPath.set(revision.path, revision.digits);
  }

  const take = (path: string): string => {
    const digits = byPath.get(path);
    if (digits === undefined) {
      throw new ProfileToolError(
        "The PRDashboard response did not include the revision this request needs, so it cannot be prepared safely (this app may predate exact-revision reporting; update it).",
        "invalid_response",
      );
    }
    return digits;
  };

  let consumed = 0;
  if (response.profiles) {
    response.profiles.revision = take("profiles.revision");
    consumed += 1;
  }
  if (response.team) {
    response.team.revision = take("team.revision");
    consumed += 1;
  }
  if (response.error?.details && "revision" in response.error.details) {
    response.error.details.revision = take("error.details.revision");
    consumed += 1;
  }
  if (byPath.size > consumed) {
    throw new ProfileToolError(
      "The PRDashboard response carried a revision where this MCP did not expect one.",
      "invalid_response",
    );
  }
  return response;
}

/**
 * Registers the two Profile/Team Ops tools. The transport is injected exactly as it is for Saved
 * Views, so tests answer without a socket and the bundle stays a single generated artifact.
 */
export function registerProfileTools(server: McpServer, transport: ProfileTransport): void {
  server.registerTool(
    "list_profiles",
    {
      title: "List profiles",
      description:
        "List the profiles PRDashboard holds, which one is active, and the revision any write " +
        "must be prepared against. A profile whose timestamp was never recorded reports null, " +
        "which means unknown \u2014 not an old date. `is_read_only` means a newer app wrote the file " +
        "and this build will refuse every change.",
      inputSchema: {},
      annotations: { title: "List profiles", readOnlyHint: true, openWorldHint: false },
    },
    async () => {
      const response = unwrap(await transport({ command: "profiles_list" }));
      const payload = response.profiles;
      if (!payload) throw new ProfileToolError("The answer did not include any profiles.");
      const structuredContent = {
        revision: payload.revision,
        is_read_only: payload.isReadOnly,
        active_profile_id: payload.activeProfileID,
        profiles: payload.profiles.map((profile) => ({
          id: profile.id,
          name: profile.name,
          kind: profile.kind,
          pinned_view_ids: profile.pinnedViewIDs,
          member_count: profile.memberCount ?? null,
          created_at: stamp(profile.createdAt),
          updated_at: stamp(profile.updatedAt),
        })),
      };
      const header = `revision ${payload.revision} · active ${payload.activeProfileID} · ${
        payload.isReadOnly ? "read-only" : "read-write"
      }`;
      const text =
        payload.profiles.length === 0
          ? `${header}\nNo profiles.`
          : [header, ...payload.profiles.map((profile) => profileText(profile, payload.activeProfileID))].join("\n");
      return {
        content: [{ type: "text" as const, text }],
        structuredContent,
      };
    },
  );

  server.registerTool(
    "get_team_ops_summary",
    {
      title: "Get Team Ops summary",
      description:
        "Team review load, bottlenecks and standup numbers for the active profile, rendered by " +
        "PRDashboard itself. A number the app could not collect is reported as unknown rather " +
        "than as zero, so read the summary's own wording instead of counting rows.",
      inputSchema: {},
      annotations: { title: "Get Team Ops summary", readOnlyHint: true, openWorldHint: false },
    },
    async () => {
      const response = unwrap(await transport({ command: "team_bottlenecks" }));
      const team = response.team;
      if (!team) throw new ProfileToolError("The answer did not include a Team Ops summary.");
      return {
        content: [{ type: "text" as const, text: team.markdown }],
        structuredContent: {
          profile_id: team.profileID,
          revision: team.revision,
          markdown: team.markdown,
        },
      };
    },
  );
}
