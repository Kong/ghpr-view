import { z } from "zod";
import { ResourceTemplate, type McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { describeProfileFailure, profileIdSchema } from "./profile.js";

// Saved Views tools. Like `import_review`, these are a thin shell around the app's local API: the
// app owns the evaluation, the truncation and the wording; these tools only choose the command,
// the arguments and the limit, then report what came back. Anything a tool recomputed here would
// be a second implementation that could disagree with the app it is describing.
//
// Two rules from the protocol contract show up in this file:
//   * unknown values arrive as the raw string the app holds, and are passed on unchanged;
//   * a null count means "not known", never zero, and is reported that way.

// Requests carry no `schemaVersion`: the app's own MCP dispatcher omits it too, and the response
// states it. Sending a field the app never sends would make the two halves disagree.
/** The MCP surface's own list default: leaving it to the socket would silently get 50. */
export const DEFAULT_LIMIT = 20;
const MAXIMUM_LIMIT = 50;

export interface SavedViewsErrorDetails {
  viewID?: string;
  repository?: string;
  number?: number;
  milestone?: string;
  cachedAt?: string;
  stale?: boolean;
}

export interface SavedViewsResponse {
  ok: boolean;
  schemaVersion?: number;
  error?: { code?: string; message?: string; details?: SavedViewsErrorDetails };
  views?: { views: SavedViewSummary[] };
  viewQuery?: SavedViewQueryResult;
  milestone?: SavedViewMilestone;
  search?: SavedViewSearch;
  digest?: { markdown: string; generatedAt: string; template: string };
}

export interface SavedViewSummary {
  id: string;
  name: string;
  kind: string;
  scope: string;
  isPinned: boolean;
  isHidden: boolean;
  /** null: this round could not confirm which PRs belong to the view. */
  totalCount?: number | null;
  blockedCount?: number | null;
  readyCount?: number | null;
  lastSyncedAt?: string;
}

export interface SavedViewItem {
  repository: string;
  number: number;
  title: string;
  authorLogin?: string;
  url?: string;
  /** The raw stage string: a value this build does not know is passed on unchanged. */
  stage?: string;
  primaryActor?: string;
  blockers?: { kind: string; isBlocking: boolean; severity: number; count?: number; since?: string }[];
  updatedAt?: string;
  detail?: SavedViewDetail;
}

export interface SavedViewDetail {
  checks?: { items: { name: string; status: string; url?: string }[]; total?: number | null; truncated?: boolean | null };
  threads?: { items: { path: string; summary: string; url?: string }[]; total?: number | null; truncated?: boolean | null };
  /** Non-empty means a source could not be read: "no checks" may mean "we could not look". */
  incompleteSources?: string[];
}

export interface SavedViewQueryResult {
  view: SavedViewSummary;
  generatedAt: string;
  items: SavedViewItem[];
  viewTotalCount: number;
  matchedCount: number;
  truncated: boolean;
  incompleteSources: string[];
}

export interface SavedViewMilestone {
  generatedAt: string;
  repository?: string | null;
  title?: string | null;
  dueOn?: string | null;
  mergedCount?: number | null;
  openCount?: number | null;
  closedUnmergedCount?: number | null;
  /** When the counts were read. Absent on responses from an older app. */
  fetchedAt?: string | null;
  /** Whether those counts are past their display window. null/absent: unknown, not fresh. */
  stale?: boolean | null;
  /**
   * true: the app knows which PRs belong to this view. false: it does not. Absent: an older app that
   * predates the field, which is equally unknown — so `stageCounts`, `risks` and `blockingPrs` being
   * empty is never evidence that there are none.
   */
  membershipKnown?: boolean | null;
  stageCounts: Record<string, number>;
  risks: { kind: string; severity: number; count?: number }[];
  blockingPrs: SavedViewItem[];
  incompleteSources: string[];
}

export interface SavedViewSearch {
  generatedAt: string;
  matchedCount: number;
  items: SavedViewItem[];
  scope: string;
  cacheComplete: boolean;
  cachedAt?: string;
}

export type SavedViewsTransport = (request: Record<string, unknown>) => Promise<SavedViewsResponse>;

export class SavedViewsToolError extends Error {
  constructor(message: string, readonly code: string = "internal_error") {
    super(message);
  }
}

/** The Swift `SavedViewMCPError` sentences, verbatim: one wording, two implementations. */
export function missingMilestoneTarget(tool: string): SavedViewsToolError {
  return new SavedViewsToolError(`${tool} requires 'view_id', or 'repo' with 'milestone_title'.`, "invalid_request");
}

/** Turns a refused answer into an error a model can act on, keeping the app's own wording. */
function unwrap(response: SavedViewsResponse): SavedViewsResponse {
  if (response.ok) return response;
  const code = response.error?.code ?? "internal_error";
  const message = response.error?.message ?? "PRDashboard refused the request.";
  // One hint table for every refusal a tool can meet, profile-related or not: the sentences used
  // to live here, and a second copy is how two tools end up explaining the same failure two ways.
  throw new SavedViewsToolError(describeProfileFailure(code, message), code);
}

/** A limit above the maximum is clamped, not refused: the app's own dispatcher clamps too. */
function clampLimit(value: number | undefined): number {
  if (value === undefined) return DEFAULT_LIMIT;
  return Math.min(Math.max(Math.trunc(value), 1), MAXIMUM_LIMIT);
}

const limitSchema = (what: string) =>
  z.number().int().min(1).optional().describe(`${what} Defaults to ${DEFAULT_LIMIT}; anything above ${MAXIMUM_LIMIT} is cut to ${MAXIMUM_LIMIT}.`);

function summaryText(view: SavedViewSummary): string {
  const counts =
    view.totalCount == null
      ? "counts unknown"
      : `${view.totalCount} PRs, ${view.blockedCount == null ? "blocked unknown" : `${view.blockedCount} blocked`}`;
  return `${view.id}  ${view.name}  ${view.kind}  ${counts}`;
}

function itemText(item: SavedViewItem): string {
  const link = item.url ? `${item.repository}#${item.number} ${item.url}` : `${item.repository}#${item.number}`;
  const blockers = (item.blockers ?? [])
    .filter((blocker) => blocker.isBlocking)
    .map((blocker) => blocker.kind)
    .join(", ");
  const stage = item.stage ?? "unknown";
  return `${link}  ${item.title}  [${stage}]${blockers ? `  ${blockers}` : ""}`;
}

export interface SavedViewsTools {
  server: McpServer;
  transport: SavedViewsTransport;
}

/**
 * Registers the six Saved Views tools. Every one of them sends exactly one local API request; the
 * `transport` is injected so tests (and the fixture replay) can answer without a socket.
 */
export function registerSavedViewsTools(server: McpServer, transport: SavedViewsTransport): void {
  server.registerTool(
    "list_views",
    {
      title: "List Saved Views",
      description:
        "List the Saved Views configured in PRDashboard with their PR and blocked counts. A view " +
        "whose membership could not be confirmed this round reports null counts, which means " +
        "unknown \u2014 not zero.",
      inputSchema: {
        kind: z.enum(["all", "builtin", "search", "milestone"]).optional().describe("Filter by view kind."),
        profile_id: profileIdSchema,
      },
      annotations: { title: "List Saved Views", readOnlyHint: true, openWorldHint: false },
    },
    async (input: { kind?: string; profile_id?: string }) => {
      const response = unwrap(
        await transport({
          command: "views_list",
          ...(input.kind ? { viewKind: input.kind } : {}),
          ...(input.profile_id ? { profileID: input.profile_id } : {}),
        }),
      );
      const views = response.views?.views ?? [];
      const structuredContent = {
        views: views.map((view) => ({
          id: view.id,
          name: view.name,
          kind: view.kind,
          scope: view.scope,
          is_pinned: view.isPinned,
          is_hidden: view.isHidden,
          // The app omits these keys rather than sending null, so `?? null` is what keeps the
          // documented "unknown is null" true at runtime; without it a missing count arrives as an
          // absent property, which a consumer reads as "this build has no such field".
          total_count: view.totalCount ?? null,
          blocked_count: view.blockedCount ?? null,
          ready_count: view.readyCount ?? null,
          last_synced_at: view.lastSyncedAt ?? null,
        })),
      };
      return {
        content: [
          {
            type: "text" as const,
            text: views.length === 0 ? "No Saved Views." : views.map(summaryText).join("\n"),
          },
        ],
        structuredContent,
      };
    },
  );

  server.registerTool(
    "query_view",
    {
      title: "Query a Saved View",
      description:
        "List the PRs in one Saved View, evaluated with that view's own rules. Counts separate " +
        "the whole view from the filtered result; `truncated` refers to the filtered result. " +
        "Stages and turns are the raw values the app holds.",
      inputSchema: {
        view_id: z.string().min(1).describe("Saved View id, as returned by list_views."),
        limit: limitSchema("Maximum PRs to return."),
        filters: z.array(z.string()).optional().describe("Blocker kinds to keep, e.g. ['ci_failed']."),
        profile_id: profileIdSchema,
      },
      annotations: { title: "Query a Saved View", readOnlyHint: true, openWorldHint: false },
    },
    async (input: { view_id: string; limit?: number; filters?: string[]; profile_id?: string }) => {
      const response = unwrap(
        await transport({
          command: "view_query",
          viewID: input.view_id,
          ...(input.profile_id ? { profileID: input.profile_id } : {}),
          // Lists are always compact: `full` is only for a single named PR, and the app refuses
          // a list that asks for it.
          detailLevel: "compact",
          limit: clampLimit(input.limit),
          ...(input.filters && input.filters.length > 0 ? { filters: input.filters } : {}),
        }),
      );
      const result = response.viewQuery;
      if (!result) throw new SavedViewsToolError("The answer did not include a view query.");
      const structuredContent = {
        view_id: result.view.id,
        view_name: result.view.name,
        generated_at: result.generatedAt,
        view_total_count: result.viewTotalCount ?? null,
        matched_count: result.matchedCount,
        truncated: result.truncated,
        incomplete_sources: result.incompleteSources,
        items: result.items.map(toItemOutput),
      };
      const header =
        `${result.view.name}: ${result.items.length} of ${result.matchedCount} shown ` +
        `(view holds ${result.viewTotalCount})`;
      return {
        content: [
          {
            type: "text" as const,
            text: [header, ...result.items.map(itemText)].join("\n"),
          },
        ],
        structuredContent,
      };
    },
  );

  server.registerTool(
    "get_milestone_status",
    {
      title: "Get milestone status",
      description:
        "Progress and risks for a milestone Saved View. Counts and risks cover every PR in the " +
        "view; `limit` only decides how many blocking entries are listed. A count that was not " +
        "collected is null, and no percentage is shown without both sides: `merged_count` and " +
        "`open_count` are the two sides of that percentage, so either one missing means no progress " +
        "claim, not zero progress. " +
        "When `membership_known` is false or null the app has not determined this view's PRs: " +
        "`risks`, `stage_counts` and `blocking_prs` carry no claim in that case and must not be read " +
        "as \"none\". `counts_read_at` is when the counts were read; `counts_stale` true means that " +
        "reading is past its display window, and null means the age is unknown, not fresh. " +
        "`closed_unmerged_count` is work that was abandoned rather than shipped, and its being " +
        "absent means that count was not collected, not that nothing was abandoned. " +
        "`incomplete_sources` names the sources this answer could not read; an empty list is only " +
        "meaningful together with a known membership, and must not be read as \"this answer is complete\".",
      inputSchema: {
        view_id: z.string().min(1).optional().describe("Milestone Saved View id."),
        repo: z.string().min(1).optional().describe("OWNER/NAME for a milestone no view tracks."),
        milestone_title: z.string().min(1).optional().describe("Milestone title, used with repo."),
        include_merged: z.boolean().optional().describe("Include merged PRs in the blocking list."),
        limit: limitSchema("Maximum blocking PRs to list."),
        profile_id: profileIdSchema,
      },
      annotations: { title: "Get milestone status", readOnlyHint: true, openWorldHint: false },
    },
    async (input: {
      view_id?: string;
      repo?: string;
      milestone_title?: string;
      include_merged?: boolean;
      limit?: number;
      profile_id?: string;
    }) => {
      if (!input.view_id && !(input.repo && input.milestone_title)) {
        throw missingMilestoneTarget("get_milestone_status");
      }
      const response = unwrap(
        await transport({
          command: "milestone_summary",
          ...(input.profile_id ? { profileID: input.profile_id } : {}),
          ...(input.view_id ? { viewID: input.view_id } : {}),
          ...(input.repo ? { repository: input.repo } : {}),
          ...(input.milestone_title ? { milestone: input.milestone_title } : {}),
          includeMerged: input.include_merged ?? false,
          limit: clampLimit(input.limit),
        }),
      );
      const milestone = response.milestone;
      if (!milestone) throw new SavedViewsToolError("The answer did not include a milestone.");
      const structuredContent = {
        generated_at: milestone.generatedAt,
        repository: milestone.repository ?? null,
        title: milestone.title ?? null,
        due_on: milestone.dueOn ?? null,
        merged_count: milestone.mergedCount ?? null,
        open_count: milestone.openCount ?? null,
        closed_unmerged_count: milestone.closedUnmergedCount ?? null,
        stage_counts: milestone.stageCounts,
        risks: milestone.risks.map((risk) => ({ kind: risk.kind, severity: risk.severity, count: risk.count ?? null })),
        blocking_prs: milestone.blockingPrs.map(toItemOutput),
        incomplete_sources: milestone.incompleteSources,
        // The reading time travels with the numbers, and unknown stays null rather than becoming a
        // fresh-looking timestamp or a false "not stale".
        counts_read_at: milestone.fetchedAt ?? null,
        counts_stale: milestone.stale ?? null,
        membership_known: milestone.membershipKnown ?? null,
      };
      const name = [milestone.repository, milestone.title].filter(Boolean).join(" ") || "milestone unknown";
      const progress =
        milestone.mergedCount !== null && milestone.mergedCount !== undefined
          ? `${milestone.mergedCount} merged`
          : "merged count unknown";
      // An old reading says so; a fresh one says nothing extra, because the timestamp is evidence
      // of age, not decoration. A missing timestamp never hides the counts.
      const reading =
        milestone.stale === true && milestone.fetchedAt ? `  (counts read ${milestone.fetchedAt})` : "";
      // `!== true`, not `=== false`: an older app sends no flag, and no flag is unknown — the state
      // that most needs saying, because empty lists look like a complete answer.
      const membershipUnknown = milestone.membershipKnown !== true;
      const nothingToShow = milestone.risks.length === 0 && milestone.blockingPrs.length === 0;
      return {
        content: [
          {
            type: "text" as const,
            text: [
              `${name}  ${progress}${reading}`,
              ...(membershipUnknown
                ? ["Membership unknown: this answer does not claim a complete member list."]
                : []),
              // The gap list is about the PR details, not the counts, and with no member list there
              // is nothing for those details to be complete against — printing seven gaps under the
              // unknown line would only repeat it.
              ...(!membershipUnknown && milestone.incompleteSources.length > 0
                ? [`PR details incomplete: ${milestone.incompleteSources.join(", ")}`]
                : []),
              // Only a known membership with empty lists may report that there are none.
              ...(!membershipUnknown && nothingToShow ? ["No risks or blocking pull requests."] : []),
              ...milestone.risks.map((risk) => `- ${risk.kind}: ${risk.count ?? "?"}`),
              ...milestone.blockingPrs.map(itemText),
            ].join("\n"),
          },
        ],
        structuredContent,
      };
    },
  );

  server.registerTool(
    "search_prs",
    {
      title: "Search pull requests",
      description:
        "Search pull requests by a query string. `cache_only` reads the local cache; " +
        "`live_github` asks GitHub and fails rather than answering with stale cache.",
      inputSchema: {
        query: z.string().min(1).describe("Query string, e.g. 'is:open review-requested:@me'."),
        scope: z.enum(["cache_only", "live_github"]).optional().describe("Where to look (default cache_only)."),
        limit: limitSchema("Maximum results."),
        profile_id: profileIdSchema,
      },
      annotations: { title: "Search pull requests", readOnlyHint: true, openWorldHint: true },
    },
    async (input: { query: string; scope?: string; limit?: number; profile_id?: string }) => {
      const response = unwrap(
        await transport({
          command: "prs_search",
          ...(input.profile_id ? { profileID: input.profile_id } : {}),
          query: input.query,
          scope: input.scope ?? "cache_only",
          limit: clampLimit(input.limit),
        }),
      );
      const search = response.search;
      if (!search) throw new SavedViewsToolError("The answer did not include search results.");
      const structuredContent = {
        generated_at: search.generatedAt,
        matched_count: search.matchedCount,
        scope: search.scope,
        cache_complete: search.cacheComplete,
        cached_at: search.cachedAt ?? null,
        items: search.items.map(toItemOutput),
      };
      const header =
        `${search.matchedCount} matched (${search.scope}${search.cacheComplete ? "" : ", cache incomplete"})`;
      return {
        content: [{ type: "text" as const, text: [header, ...search.items.map(itemText)].join("\n") }],
        structuredContent,
      };
    },
  );

  server.registerTool(
    "get_pr_blockers",
    {
      title: "Get one pull request's blockers",
      description:
        "Why one PR cannot merge, evaluated with the rules of the Saved View it belongs to. " +
        "Checks and threads are capped at 20 and 10 with summaries cut at 200 characters. A list " +
        "with a null total could not be read at all \u2014 that is not the same as empty.",
      inputSchema: {
        view_id: z.string().min(1).describe("Saved View the PR belongs to."),
        repository: z.string().min(1).describe("OWNER/NAME."),
        number: z.number().int().positive().describe("PR number."),
        profile_id: profileIdSchema,
      },
      annotations: { title: "Get one pull request's blockers", readOnlyHint: true, openWorldHint: false },
    },
    async (input: { view_id: string; repository: string; number: number; profile_id?: string }) => {
      const response = unwrap(
        await transport({
          command: "view_query",
          viewID: input.view_id,
          ...(input.profile_id ? { profileID: input.profile_id } : {}),
          repository: input.repository,
          number: input.number,
          detailLevel: "full",
          limit: 1,
        }),
      );
      const repository = input.repository.toLowerCase();
      const item = response.viewQuery?.items.find(
        (candidate) => candidate.repository.toLowerCase() === repository && candidate.number === input.number,
      );
      if (!item) {
        throw new SavedViewsToolError(
          `${input.repository}#${input.number} is not in view ${input.view_id}.`,
          "not_found",
        );
      }
      const detail = item.detail;
      const structuredContent = {
        ...toItemOutput(item),
        checks: {
          items: detail?.checks?.items ?? [],
          total: detail?.checks?.total ?? null,
          truncated: detail?.checks?.truncated ?? null,
        },
        threads: {
          items: detail?.threads?.items ?? [],
          total: detail?.threads?.total ?? null,
          truncated: detail?.threads?.truncated ?? null,
        },
        incomplete_sources: detail?.incompleteSources ?? [],
      };
      const lines = [
        itemText(item),
        `checks: ${detail?.checks?.total == null ? "unknown" : `${detail.checks.total}`}`,
        `threads: ${detail?.threads?.total == null ? "unknown" : `${detail.threads.total}`}`,
      ];
      // The path may be empty on the wire — the thread exists, its file is unknown. The
      // substitution belongs here, in the text: putting a placeholder in the data would hand a
      // consumer a directory named "(file unknown)".
      for (const thread of detail?.threads?.items ?? []) {
        const where = thread.path === "" ? "(file unknown)" : thread.path;
        lines.push(`- ${where}: ${thread.summary}`);
      }
      return { content: [{ type: "text" as const, text: lines.join("\n") }], structuredContent };
    },
  );

  server.registerTool(
    "get_digest",
    {
      title: "Get a Saved View digest",
      description:
        "A standup or release digest for one Saved View, rendered by the app from data that is " +
        "filtered but not truncated. The markdown is printed exactly as the app produced it.",
      inputSchema: {
        view_id: z.string().min(1).describe("Saved View id."),
        template: z.enum(["release", "standup"]).optional().describe("Digest template (default release)."),
        include_merged: z.boolean().optional().describe("Include the merged-in-the-last-24h section."),
        limit: limitSchema("Maximum items per group."),
        profile_id: profileIdSchema,
      },
      annotations: { title: "Get a Saved View digest", readOnlyHint: true, openWorldHint: false },
    },
    async (input: {
      view_id: string;
      template?: string;
      include_merged?: boolean;
      limit?: number;
      profile_id?: string;
    }) => {
      const response = unwrap(
        await transport({
          command: "view_digest",
          viewID: input.view_id,
          ...(input.profile_id ? { profileID: input.profile_id } : {}),
          template: input.template ?? "release",
          includeMerged: input.include_merged ?? false,
          limit: clampLimit(input.limit),
        }),
      );
      const digest = response.digest;
      if (!digest) throw new SavedViewsToolError("The answer did not include a digest.");
      return {
        content: [{ type: "text" as const, text: digest.markdown }],
        structuredContent: {
          markdown: digest.markdown,
          generated_at: digest.generatedAt,
          template: digest.template,
        },
      };
    },
  );
}

/**
 * The three resources the contract keeps. They are convenience entry points, not the only way in:
 * a client that reads `ghpr://milestones/{id}/digest` gets exactly the bytes `get_digest` returns,
 * because both go through the same request and the app does the rendering.
 */
export function registerSavedViewsResources(
  server: McpServer,
  transport: SavedViewsTransport,
): void {
  server.registerResource(
    "views",
    "ghpr://views",
    { title: "Saved Views", description: "Every Saved View with its counts, as JSON.", mimeType: "application/json" },
    async (uri) => {
      const response = unwrap(await transport({ command: "views_list" }));
      return {
        contents: [
          {
            uri: uri.href,
            mimeType: "application/json",
            text: JSON.stringify({ views: response.views?.views ?? [] }, null, 2),
          },
        ],
      };
    },
  );

  server.registerResource(
    "view",
    new ResourceTemplate("ghpr://views/{id}", { list: undefined }),
    { title: "One Saved View", description: "The PRs in one Saved View, evaluated with its rules.", mimeType: "application/json" },
    async (uri, variables) => {
      const viewID = String(variables.id);
      const response = unwrap(
        await transport({
          command: "view_query",
          viewID,
          detailLevel: "compact",
          limit: DEFAULT_LIMIT,
        }),
      );
      return {
        contents: [{ uri: uri.href, mimeType: "application/json", text: JSON.stringify(response.viewQuery ?? null, null, 2) }],
      };
    },
  );

  server.registerResource(
    "milestone-digest",
    new ResourceTemplate("ghpr://milestones/{id}/digest", { list: undefined }),
    {
      title: "Milestone digest",
      description: "The release digest for one Saved View, rendered by the app.",
      mimeType: "text/markdown",
    },
    async (uri, variables) => {
      const viewID = String(variables.id);
      const response = unwrap(
        await transport({ command: "view_digest", viewID, template: "release", includeMerged: false, limit: DEFAULT_LIMIT }),
      );
      const digest = response.digest;
      if (!digest) throw new SavedViewsToolError("The answer did not include a digest.");
      // Byte-identical to the tool: one renderer, and it lives in the app.
      return { contents: [{ uri: uri.href, mimeType: "text/markdown", text: digest.markdown }] };
    },
  );
}

function toItemOutput(item: SavedViewItem) {
  return {
    repository: item.repository,
    number: item.number,
    title: item.title,
    author: item.authorLogin ?? null,
    url: item.url ?? null,
    stage: item.stage ?? null,
    primary_actor: item.primaryActor ?? null,
    blockers: (item.blockers ?? []).map((blocker) => ({
      kind: blocker.kind,
      is_blocking: blocker.isBlocking,
      severity: blocker.severity,
      count: blocker.count ?? null,
    })),
    updated_at: item.updatedAt ?? null,
  };
}
