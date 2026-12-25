// Minimal tract-evidence/0.1 collector adapted from xiaocang/tract v1.3.3
// examples/emitters/typescript/tract.ts (MIT). Set TRACT_EVIDENCE to a JSONL
// path before calling scope(). When unset, scope() runs the callback without
// writing evidence.
import fs from "node:fs";
import path from "node:path";
import { randomUUID } from "node:crypto";

let file = "";
let run = "";
let seq = 0;
let initialized = false;

function init() {
  if (initialized) return;
  initialized = true;
  file = process.env.TRACT_EVIDENCE || "";
  if (!file) return;
  run = randomUUID();
  fs.mkdirSync(path.dirname(file), { recursive: true });
  fs.writeFileSync(file, "", { mode: 0o600 }); // truncate stale evidence once
  fs.appendFileSync(
    file,
    JSON.stringify({ type: "meta", spec: "tract-evidence/0.1", run_id: run, sdk: "ghpr-tract/0.1", ts: Date.now() }) + "\n"
  );
}

function src(depth = 2) {
  const stack = new Error().stack?.split("\n")[depth + 1]?.trim() || "";
  const open = stack.lastIndexOf(" (");
  const func = open >= 0 ? stack.slice(0, open).replace(/^at /, "") : "";
  const loc = (open >= 0 ? stack.slice(open + 2, -1) : stack.replace(/^at /, "")).replace(/^file:\/\//, "");
  const match = loc.match(/^(.*):(\d+):(\d+)$/);
  if (!match) return {};
  const f = path.relative(process.cwd(), match[1]).split(path.sep).join("/");
  if (!f || f.startsWith("..")) return {};
  return { file: f, line: Number(match[2]), func };
}

function snapshot(value) {
  const kind = typeof value;
  if (kind === "number") {
    if (!Number.isFinite(value)) throw new TypeError("non-finite number in event data");
    return value;
  }
  if (kind === "undefined" || kind === "function" || kind === "symbol" || kind === "bigint") {
    throw new TypeError(`unsupported ${kind} in event data`);
  }
  if (value === null || kind !== "object") return value;
  if (typeof value.toJSON === "function") throw new TypeError("toJSON in event data would replace the recorded value");
  if (Array.isArray(value)) return value.map((_, i) => snapshot(value[i]));
  const copy = Object.create(null);
  for (const [key, inner] of Object.entries(value)) copy[key] = snapshot(inner);
  return copy;
}

function write(record) {
  if (!file) return;
  fs.appendFileSync(file, JSON.stringify(record) + "\n");
}

function id() {
  seq += 1;
  return `${run}-${seq}`;
}

const inert = () => ({ id: "", emit: () => {}, finish: () => {} });

export function scope(name, fn) {
  init();
  if (!file) return fn(() => {}, inert);
  const root = id();
  const trace = run;
  let n = 1;
  let broken = false;
  let closed = false;
  let pending = 0;
  write({ type: "event", id: root, trace_id: trace, scope_id: root, seq: n, name, kind: "scope", src: src(2) });

  const record = (event, data, parent) => {
    try {
      if (data != null && (typeof data !== "object" || Array.isArray(data))) {
        throw new TypeError("event data must be an object or null");
      }
      const line = { type: "event", id: id(), trace_id: trace, scope_id: root, seq: ++n, name: event, kind: "emit", data: data == null ? data : snapshot(data), src: src(3) };
      if (parent !== undefined) line.parent_id = parent;
      write(line);
    } catch (error) {
      broken = true;
      throw error;
    }
  };

  const emit = (event, data) => {
    if (!closed) record(event, data);
  };

  const spawn = (spawnName) => {
    if (closed) return inert();
    const launch = id();
    try {
      write({ type: "event", id: launch, trace_id: trace, scope_id: root, seq: ++n, name: spawnName, kind: "spawn", src: src(2) });
    } catch (error) {
      broken = true;
      throw error;
    }
    pending += 1;
    let finished = false;
    return {
      id: launch,
      emit: (event, data) => {
        if (!closed) record(event, data, launch);
      },
      finish: () => {
        if (finished || closed) return;
        finished = true;
        pending -= 1;
      },
    };
  };

  const close = (complete) => {
    if (closed) return;
    closed = true;
    write({ type: "close", trace_id: trace, scope_id: root, complete: complete && !broken && pending === 0, pending_async: pending });
  };

  try {
    const result = fn(emit, spawn);
    if (result && typeof result.then === "function") {
      return Promise.resolve(result).then(
        (value) => {
          close(true);
          return value;
        },
        (error) => {
          close(false);
          throw error;
        }
      );
    }
    close(true);
    return result;
  } catch (error) {
    close(false);
    throw error;
  }
}
