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
  revision: number;
  isReadOnly: boolean;
  activeProfileID: string;
  profiles: ProfileSummaryPayload[];
}

export interface TeamPayload {
  profileID: string;
  revision: number;
  markdown: string;
}

export interface ProfileTransportResponse {
  ok: boolean;
  profiles?: ProfilesPayload;
  team?: TeamPayload;
  error?: {
    code?: string;
    message?: string;
    /** The revision a refused write was compared against (§5.3). */
    details?: { revision?: number };
  };
}

export type ProfileTransport = (
  request: Record<string, unknown>,
) => Promise<ProfileTransportResponse>;

export class ProfileToolError extends Error {
  constructor(
    message: string,
    readonly code: string = "internal_error",
    /** Present only on `profile_revision_conflict`, so a caller can retry with it. */
    readonly revision?: number,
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
  throw new ProfileToolError(
    describeProfileFailure(code, message),
    code,
    response.error?.details?.revision,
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
