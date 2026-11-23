// SPDX-License-Identifier: UNLICENSED
// The smoke command: one profile deployed on the network it is given, then the post-deploy check and the reconciler on
// what it deployed. It is a test deployment and no more: it plays the council and the attester with the network's own
// accounts, as the test fixture does, so it is for a local or a staging chain and never for a stack that will hold value.
import { writeFileSync } from "node:fs";

import type { NetworkConnection } from "hardhat/types/network";

import { PROFILES } from "../../ignition/profiles.js";
import { deployProfile } from "../../test/nodejs/fixtures.js";
import { checkCommand, reconcileCommand, type Env } from "./commands.js";
import type { StackFile } from "./stack.js";

type Print = (line: string) => void;

/**
 * `npm run smoke`: deploys the profile `PROFILE` names (`full` when it is not set) through the Ignition modules, in the
 * order of the README's runbook; writes the stack file an operator would keep to the path `STACK` names; then runs
 * `check` and `reconcile` on that file. The network needs 24 funded accounts. Exits with 0 when both pass, 1 when
 * either reports a line, 2 when its input cannot be used.
 */
export async function smokeCommand(env: Env, connection: NetworkConnection, print: Print): Promise<number> {
  const name = env.PROFILE === undefined || env.PROFILE === "" ? "full" : env.PROFILE;
  if (!Object.hasOwn(PROFILES, name)) {
    print(`error: PROFILE must be one of ${Object.keys(PROFILES).join(", ")}`);
    return 2;
  }
  if (env.STACK === undefined || env.STACK === "") {
    print("error: STACK is not set: it names the file to write");
    return 2;
  }
  const s = await deployProfile(connection, PROFILES[name as keyof typeof PROFILES]);
  const file: StackFile = {
    profile: name,
    accounts: Object.fromEntries(Object.entries(s.wallets).map(([key, w]) => [key, w.account.address])),
    parameters: Object.fromEntries(Object.entries(s.parameters).map(([key, value]) => [key, typeof value === "bigint" ? value.toString() : value])),
    core: Object.fromEntries(Object.entries(s.components).map(([key, c]) => [key, c.address])),
    funds: Object.fromEntries(Object.entries(s.funds).map(([key, f]) => [key, { fund: f.fund.address, rule: f.rule.address, cap: f.cap.toString() }])),
    products: Object.fromEntries(s.deployed.map(({ product, contract }) => [product.key, contract.address])),
    legos: s.legos,
  };
  writeFileSync(env.STACK, JSON.stringify(file, null, 2));
  const products = Object.keys(file.products).length;
  print(`smoke: deployed ${name}: ${products} product${products === 1 ? "" : "s"}, written to ${env.STACK}`);
  const checked = await checkCommand({ STACK: env.STACK }, connection, print);
  const reconciled = await reconcileCommand({ STACK: env.STACK }, connection, print);
  return Math.max(checked, reconciled);
}
