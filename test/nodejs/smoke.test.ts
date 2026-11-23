// SPDX-License-Identifier: UNLICENSED
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it } from "node:test";

import { network } from "hardhat";

import { PROFILES } from "../../ignition/profiles.js";
import { smokeCommand } from "../../scripts/lib/smoke.js";
import { parseStackFile } from "../../scripts/lib/stack.js";

describe("the smoke command", async function () {
  const directory = mkdtempSync(join(tmpdir(), "smoke-"));

  async function ran(env: Record<string, string | undefined>) {
    const lines: string[] = [];
    const code = await smokeCommand(env, await network.create(), (line) => lines.push(line));
    return { code, lines };
  }

  it("deploys the profile PROFILE names, writes its stack file, and passes the check and the reconciler", async function () {
    const path = join(directory, "token.json");
    const { code, lines } = await ran({ PROFILE: "token", STACK: path });
    assert.equal(code, 0, lines.join("\n"));
    const file = parseStackFile(readFileSync(path, "utf8"));
    assert.equal(file.profile, "token");
    assert.deepEqual(Object.keys(file.products), PROFILES.token.products.map((product) => product.key));
    assert.ok(lines.some((line) => /^smoke: deployed token: 1 product/.test(line)), lines.join("\n"));
    assert.ok(lines.includes("check: the stack is as its profile says"), lines.join("\n"));
    assert.ok(lines.includes("reconcile: nothing to report"), lines.join("\n"));
  });

  it("deploys the widest profile when PROFILE is not set", async function () {
    const path = join(directory, "full.json");
    const { code, lines } = await ran({ STACK: path });
    assert.equal(code, 0, lines.join("\n"));
    assert.equal(parseStackFile(readFileSync(path, "utf8")).profile, "full");
  });

  it("refuses a profile it does not know, and a run with no file to write", async function () {
    assert.deepEqual(await ran({ PROFILE: "nope", STACK: join(directory, "x.json") }), { code: 2, lines: ["error: PROFILE must be one of " + Object.keys(PROFILES).join(", ")] });
    assert.deepEqual(await ran({ PROFILE: "token" }), { code: 2, lines: ["error: STACK is not set: it names the file to write"] });
  });
});
