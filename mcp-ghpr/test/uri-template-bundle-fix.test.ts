import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { fixUriTemplateSource } from "../scripts/uri-template-bundle-fix.mjs";

const uriTemplateSource = fileURLToPath(
  new URL("../node_modules/@modelcontextprotocol/sdk/dist/esm/shared/uriTemplate.js", import.meta.url),
);

test("the bundled URI-template parser preserves explode suffix semantics without partial replace", async () => {
  const source = await readFile(uriTemplateSource, "utf8");
  const patched = fixUriTemplateSource(source, uriTemplateSource);
  const imported = await import(`data:text/javascript;base64,${Buffer.from(patched).toString("base64")}`);
  const template = new imported.UriTemplate("/views{?tag*}");

  assert.deepEqual(template.variableNames, ["tag"]);
  assert.equal(template.expand({ tag: ["one", "two"] }), "/views?tag=one,two");
  assert.deepEqual(template.match("/views?tag=one,two"), { tag: ["one", "two"] });
  assert.doesNotMatch(patched, /name\.replace\(['"]\*['"],\s*['"]['"]\)/);
});
