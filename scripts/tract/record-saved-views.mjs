// Records tract evidence for contracts/saved-views.tract.yaml by calling the
// real Saved Views MCP tool handlers with the shared app fixture.
//
// Recorders emit raw boundary facts only: inputs, requests, responses, and the
// rendered text. The contract decides whether the behavior is acceptable.
import path from "node:path";
import { createRequire } from "node:module";
import { readFileSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { scope } from "./emitter.mjs";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
process.chdir(root);
if (!process.env.TRACT_EVIDENCE) process.env.TRACT_EVIDENCE = "build/tract/saved-views.jsonl";

const require = createRequire(path.join(root, "mcp-ghpr/package.json"));
const tsx = await import(pathToFileURL(require.resolve("tsx/esm/api")).href);
tsx.register();
const { registerSavedViewsTools } = await import(
  pathToFileURL(path.join(root, "mcp-ghpr/src/saved-views.ts")).href
);

const fixture = JSON.parse(readFileSync(path.join(root, "mcp-ghpr/fixtures/saved-views-calls.json"), "utf8"));

function fixtureResponse(name) {
  return JSON.parse(fixture.calls.find((entry) => entry.name === name).response);
}

function registerTools(transport) {
  const handlers = new Map();
  const server = {
    registerTool(name, _config, handler) {
      handlers.set(name, handler);
    },
    registerResource() {},
  };
  registerSavedViewsTools(server, transport);
  return handlers;
}

function recordMilestoneMissingTarget() {
  async function observe(emit) {
    emit("scenario.begin", { name: "milestone_missing_target" });
    emit("milestone.input", { repo: "SampleOrg/sampleorg" });
    async function rejectTransport(request) {
      emit("transport.request", request);
      throw new Error("transport must not be called");
    }
    const handlers = registerTools(rejectTransport);
    try {
      await handlers.get("get_milestone_status")({ repo: "SampleOrg/sampleorg" });
    } catch (error) {
      emit("tool.error", {
        ...(typeof error?.code === "string" ? { code: error.code } : {}),
        ...(typeof error?.message === "string" ? { message: error.message } : {}),
      });
    }
  }
  return scope("ghpr.saved_views.mcp", observe);
}

function recordListViewsUnknownCounts() {
  async function observe(emit) {
    emit("scenario.begin", { name: "list_views_unknown_counts" });
    const response = fixtureResponse("list-views");
    async function transport(request) {
      emit("transport.request", request);
      return response;
    }
    const handlers = registerTools(transport);
    const result = await handlers.get("list_views")({});
    for (const view of result.structuredContent.views) {
      emit("view.snapshot", {
        id: view.id,
        total_count: view.total_count,
        blocked_count: view.blocked_count,
        ready_count: view.ready_count,
      });
    }
    emit("list_views.text", { body: result.content[0].text });
  }
  return scope("ghpr.saved_views.mcp", observe);
}

function recordQueryLimitClamp() {
  async function observe(emit) {
    emit("scenario.begin", { name: "query_limit_clamp" });
    const input = { view_id: "release-3-10", limit: 100 };
    emit("query.input", input);
    const response = fixtureResponse("query-view");
    async function transport(request) {
      emit("transport.request", request);
      return response;
    }
    const handlers = registerTools(transport);
    await handlers.get("query_view")(input);
  }
  return scope("ghpr.saved_views.mcp", observe);
}

function recordAppRefusal() {
  async function observe(emit) {
    emit("scenario.begin", { name: "app_refusal" });
    const handlers = registerTools(async () => ({
      ok: false,
      error: { code: "unsupported_command", message: "Unsupported command: views_list" },
    }));
    try {
      await handlers.get("list_views")({});
    } catch (error) {
      emit("tool.error", {
        ...(typeof error?.code === "string" ? { code: error.code } : {}),
        ...(typeof error?.message === "string" ? { message: error.message } : {}),
      });
    }
  }
  return scope("ghpr.saved_views.mcp", observe);
}

await recordMilestoneMissingTarget();
await recordListViewsUnknownCounts();
await recordQueryLimitClamp();
await recordAppRefusal();
