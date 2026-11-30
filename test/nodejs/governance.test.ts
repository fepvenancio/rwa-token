// SPDX-License-Identifier: UNLICENSED
import assert from "node:assert/strict";
import { describe, it } from "node:test";

import { network } from "hardhat";
import { encodeFunctionData, getAddress, isAddressEqual, keccak256, toHex, zeroAddress, zeroHash, type Abi, type Address, type Hex } from "viem";

import { ROLES, RULE_ORDER } from "../../ignition/modules/roles.js";
import { assertHandedOver, deployStack, revertOf, type Stack } from "./fixtures.js";

const IMPLEMENTATION_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc";
const ATTEST = { HOOK: 1, RULE: 2, IMPLEMENTATION: 3 } as const;

/** Everything here goes through the real TimelockController: governance proposes and executes, the guardian cancels. */
describe("governance through the timelock", async function () {
  const connection = await network.create();
  const { viem, networkHelpers } = connection;
  const stack = () => deployStack(connection);

  let saltCounter = 0;
  async function schedule(s: Stack, target: Address, data: Hex) {
    const governance = s.wallets.governance.account;
    const delay = await s.timelock.read.getMinDelay();
    const args = [target, 0n, data, zeroHash, keccak256(toHex(`op-${saltCounter++}`))] as const;
    await s.timelock.write.schedule([...args, delay], { account: governance });
    return {
      id: await s.timelock.read.hashOperation(args),
      execute: () => s.timelock.write.execute(args, { account: governance }),
      delay,
    };
  }
  const attest = async (s: Stack, target: Address, kind: number) => {
    const code = await s.publicClient.getCode({ address: target });
    await s.registry.write.attest([keccak256(code!), kind, "ipfs://review"], { account: s.wallets.attester.account });
  };
  const implementationOf = async (s: Stack, proxy: Address) =>
    getAddress(`0x${(await s.publicClient.getStorageAt({ address: proxy, slot: IMPLEMENTATION_SLOT }))!.slice(26)}`);
  const upgradeCall = (s: Stack, implementation: Address) =>
    encodeFunctionData({ abi: s.token.abi, functionName: "upgradeToAndCall", args: [implementation, "0x"] });

  it("an upgrade to an attested implementation waits out the delay, then lands", async function () {
    const s = await networkHelpers.loadFixture(stack);
    // UUPS `__self` makes every implementation deployment its own codehash, so this one needs its own attestation.
    const next = await viem.deployContract("IntentToken");
    await attest(s, next.address, ATTEST.IMPLEMENTATION);
    const op = await schedule(s, s.token.address, upgradeCall(s, next.address));

    await viem.assertions.revertWithCustomError(op.execute(), s.timelock, "TimelockUnexpectedOperationState");
    await networkHelpers.time.increase(op.delay - 2n);
    await viem.assertions.revertWithCustomError(op.execute(), s.timelock, "TimelockUnexpectedOperationState");
    await networkHelpers.time.increase(2n);
    await op.execute();
    assert.equal(await implementationOf(s, s.token.address), getAddress(next.address));
  });

  it("an upgrade to an unattested build of the same source is refused at execution", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const before = await implementationOf(s, s.token.address);
    const rogue = await viem.deployContract("IntentToken"); // identical source, never reviewed
    const op = await schedule(s, s.token.address, upgradeCall(s, rogue.address));
    await networkHelpers.time.increase(op.delay);
    const failure = await revertOf(op.execute(), [...s.timelock.abi, ...s.token.abi] as Abi);
    assert.deepEqual(failure, { errorName: "PolicyGated_NotAttested", args: [getAddress(rogue.address), ATTEST.IMPLEMENTATION] });
    assert.equal(await implementationOf(s, s.token.address), before);
  });

  it("an upgrade to another template's attested implementation is refused at execution", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const before = await implementationOf(s, s.token.address);
    // The council attested the vault implementations for the vaults. Offered to the token proxy, one of them used to be
    // accepted: balances survived, `decimals()` changed and the vault entry points broke.
    const vaultImplementation = s.implementations.vault4626.address;
    assert.equal(await s.registry.read.isAttested([vaultImplementation, ATTEST.IMPLEMENTATION]), true);
    const op = await schedule(s, s.token.address, upgradeCall(s, vaultImplementation));
    await networkHelpers.time.increase(op.delay);
    const failure = await revertOf(op.execute(), [...s.timelock.abi, ...s.token.abi] as Abi);
    assert.deepEqual(failure, {
      errorName: "Templated_WrongTemplate",
      args: [getAddress(vaultImplementation), keccak256(toHex("IntentToken")), keccak256(toHex("Gated4626Vault"))],
    });
    assert.equal(await implementationOf(s, s.token.address), before);
  });

  it("nobody but the timelock can upgrade, swap the hook or change the rules directly", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const governance = s.wallets.governance.account;
    await viem.assertions.revertWithCustomError(
      s.token.write.upgradeToAndCall([s.implementations.token.address, "0x"], { account: governance }),
      s.token,
      "AccessControlUnauthorizedAccount",
    );
    await viem.assertions.revertWithCustomError(
      s.token.write.installPolicy([s.hook.address, "0x"], { account: governance }),
      s.token,
      "AccessControlUnauthorizedAccount",
    );
    // The token's rules answer to the token's own admin, the timelock, not to the governance multisig.
    await viem.assertions.revertWithCustomError(
      s.hook.write.setRules([s.token.address, [s.rules.credentialRule.address]], { account: governance }),
      s.hook,
      "ComplianceHook_NotTokenAdmin",
    );
  });

  it("the guardian cancels a pending operation but can neither propose nor execute", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const guardian = s.wallets.guardian.account;
    const next = await viem.deployContract("IntentToken");
    await attest(s, next.address, ATTEST.IMPLEMENTATION);
    const op = await schedule(s, s.token.address, upgradeCall(s, next.address));

    await viem.assertions.emitWithArgs(s.timelock.write.cancel([op.id], { account: guardian }), s.timelock, "Cancelled", [op.id]);
    await networkHelpers.time.increase(op.delay);
    await viem.assertions.revertWithCustomError(op.execute(), s.timelock, "TimelockUnexpectedOperationState");

    const args = [s.token.address, 0n, upgradeCall(s, next.address), zeroHash, zeroHash] as const;
    await viem.assertions.revertWithCustomError(
      s.timelock.write.schedule([...args, op.delay], { account: guardian }),
      s.timelock,
      "AccessControlUnauthorizedAccount",
    );
    await viem.assertions.revertWithCustomError(
      s.timelock.write.execute(args, { account: guardian }),
      s.timelock,
      "AccessControlUnauthorizedAccount",
    );
  });

  it("the guardian pauses at once; only the timelock unpauses, after the delay", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const guardian = s.wallets.guardian.account;
    await s.token.write.pause({ account: guardian });
    await s.executor.write.pause({ account: guardian });
    await s.dvpExecutor.write.pause({ account: guardian });
    await viem.assertions.revertWithCustomError(
      s.token.write.unpause({ account: guardian }),
      s.token,
      "AccessControlUnauthorizedAccount",
    );

    const unpause = (abi: Abi) => encodeFunctionData({ abi, functionName: "unpause" });
    const token = await schedule(s, s.token.address, unpause(s.token.abi as Abi));
    const executor = await schedule(s, s.executor.address, unpause(s.executor.abi as Abi));
    const dvpExecutor = await schedule(s, s.dvpExecutor.address, unpause(s.dvpExecutor.abi as Abi));
    await networkHelpers.time.increase(token.delay);
    await token.execute();
    await executor.execute();
    await dvpExecutor.execute();
    assert.equal(await s.token.read.paused(), false);
    assert.equal(await s.executor.read.paused(), false);
    assert.equal(await s.dvpExecutor.read.paused(), false);
  });

  it("a hook swap and a rule-set change take effect only when the timelock executes them", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const { credentialRule, holderRestrictionRule } = s.rules;
    const replacement = await viem.deployContract("ComplianceHook", [s.registry.address]);
    // Same registry as the installed hook, so the same codehash: the council's attestation of the hook already covers it.
    // Only the timelock can install it, and only after the delay. The replacement needs the token's rules first.
    assert.equal(await s.registry.read.isAttested([replacement.address, ATTEST.HOOK]), true);
    const replacementRules = await schedule(
      s,
      replacement.address,
      encodeFunctionData({
        abi: replacement.abi,
        functionName: "setRules",
        args: [s.token.address, [credentialRule.address, holderRestrictionRule.address]],
      }),
    );
    const swap = await schedule(
      s,
      s.token.address,
      encodeFunctionData({ abi: s.token.abi, functionName: "installPolicy", args: [replacement.address, "0x"] }),
    );
    const rules = await schedule(
      s,
      s.hook.address,
      encodeFunctionData({ abi: s.hook.abi, functionName: "setRules", args: [s.vault4626.address, [credentialRule.address]] }),
    );

    await networkHelpers.time.increase(swap.delay - 1n);
    assert.equal(getAddress(await s.token.read.policy()), getAddress(s.hook.address));
    assert.equal((await s.hook.read.rules([s.vault4626.address])).length, RULE_ORDER.fund.length);
    await networkHelpers.time.increase(1n);
    await replacementRules.execute();
    await viem.assertions.emitWithArgs(swap.execute(), s.token, "PolicyChanged", [
      getAddress(s.hook.address),
      getAddress(replacement.address),
    ]);
    await rules.execute();
    assert.deepEqual(await s.hook.read.rules([s.vault4626.address]), [getAddress(credentialRule.address)]);
  });

  it("after hand-over only the operations account can place a new token, at once, on the attested hook with exactly its rules", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const implementation = s.implementations.token.address;
    const predicted = await s.proxyDeployer.read.predict(["NEW", implementation]);
    const rules = [s.rules.credentialRule.address];
    const initData = encodeFunctionData({
      abi: s.token.abi,
      functionName: "initialize",
      args: ["New Token", "NEW", 18, s.timelock.address, s.wallets.guardian.account.address, s.registry.address, s.hook.address, rules],
    });

    await viem.assertions.revertWithCustomErrorWithArgs(
      s.proxyDeployer.write.deploy(["NEW", implementation, initData, s.hook.address, rules], { account: s.wallets.deployer.account }),
      s.proxyDeployer,
      "OwnableUnauthorizedAccount",
      [getAddress(s.wallets.deployer.account.address)],
    );
    await s.proxyDeployer.write.deploy(["NEW", implementation, initData, s.hook.address, rules], { account: s.wallets.operations.account });
    const token = await viem.getContractAt("IntentToken", predicted);
    assert.ok(isAddressEqual(await token.read.policy(), s.hook.address));
    assert.deepEqual(await s.hook.read.rules([predicted]), rules.map((rule) => getAddress(rule)));
    assert.equal(await token.read.hasRole([ROLES.DEFAULT_ADMIN, s.timelock.address]), true);
  });

  it("the timelock is self-administered: governance changes the guardian only through it", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const timelock = s.timelock.address;
    assert.equal(await s.timelock.read.hasRole([ROLES.DEFAULT_ADMIN, timelock]), true);
    const governance = s.wallets.governance.account;
    const newGuardian = s.wallets.recovery.account.address;
    await viem.assertions.revertWithCustomError(
      s.token.write.grantRole([await s.token.read.GUARDIAN_ROLE(), newGuardian], { account: governance }),
      s.token,
      "AccessControlUnauthorizedAccount",
    );
    const op = await schedule(
      s,
      s.token.address,
      encodeFunctionData({
        abi: s.token.abi,
        functionName: "grantRole",
        args: [await s.token.read.GUARDIAN_ROLE(), newGuardian],
      }),
    );
    await networkHelpers.time.increase(op.delay);
    await op.execute();
    assert.equal(await s.token.read.hasRole([await s.token.read.GUARDIAN_ROLE(), newGuardian]), true);
  });

  /** Schedules a batch on the recovery timelock (governance proposes; no one can cancel). */
  async function scheduleRecovery(s: Stack, calls: { target: Address; data: Hex }[]) {
    const governance = s.wallets.governance.account;
    const delay = await s.recoveryTimelock.read.getMinDelay();
    const targets = calls.map((c) => c.target);
    const values = calls.map(() => 0n);
    const payloads = calls.map((c) => c.data);
    const salt = keccak256(toHex(`recovery-${saltCounter++}`));
    await s.recoveryTimelock.write.scheduleBatch([targets, values, payloads, zeroHash, salt, delay], { account: governance });
    return {
      id: await s.recoveryTimelock.read.hashOperationBatch([targets, values, payloads, zeroHash, salt]),
      execute: () => s.recoveryTimelock.write.executeBatch([targets, values, payloads, zeroHash, salt], { account: governance }),
      delay,
    };
  }
  const call = (target: { address: Address; abi: unknown }, functionName: string, args: readonly unknown[] = []) => ({
    target: target.address,
    data: encodeFunctionData({ abi: target.abi as Abi, functionName, args } as never),
  });

  it("M-1: the guardian vetoes the main-timelock unpause; the recovery timelock still unpauses after the delay", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const guardian = s.wallets.guardian.account;
    await s.token.write.pause({ account: guardian });

    const viaMain = await schedule(s, s.token.address, encodeFunctionData({ abi: s.token.abi, functionName: "unpause" }));
    await s.timelock.write.cancel([viaMain.id], { account: guardian }); // the veto

    const viaRecovery = await scheduleRecovery(s, [call(s.token, "unpause")]);
    await viem.assertions.revertWithCustomError(
      s.recoveryTimelock.write.cancel([viaRecovery.id], { account: guardian }),
      s.recoveryTimelock,
      "AccessControlUnauthorizedAccount",
    );
    await viem.assertions.revertWithCustomError(viaRecovery.execute(), s.recoveryTimelock, "TimelockUnexpectedOperationState");
    await networkHelpers.time.increase(viaRecovery.delay);
    await viaRecovery.execute();
    assert.equal(await s.token.read.paused(), false);
  });

  it("the recovery timelock keeps the one-hour floor: governance cannot schedule its delay away", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const op = await scheduleRecovery(s, [call(s.recoveryTimelock, "updateDelay", [3_599n])]);
    await networkHelpers.time.increase(op.delay);
    await viem.assertions.revertWithCustomError(op.execute(), s.recoveryTimelock, "GovernanceTimelock_DelayBelowFloor");
    assert.equal(await s.recoveryTimelock.read.getMinDelay(), op.delay);
  });

  it("a recovery timelock that runs other code fails the post-deploy check", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const plain = await viem.deployContract("TimelockController", [3_600n, [], [], s.wallets.governance.account.address]);
    await assert.rejects(assertHandedOver({ ...s, recoveryTimelock: plain as never }), /is not a GovernanceTimelock/);
  });

  it("anyone holding RECOVERY_ROLE on the recovery timelock fails the post-deploy check", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const operator = s.wallets.operator.account.address;
    const op = await scheduleRecovery(s, [call(s.recoveryTimelock, "grantRole", [ROLES.RECOVERY, operator])]);
    await networkHelpers.time.increase(op.delay);
    await op.execute();
    await assert.rejects(assertHandedOver(s), /holds RECOVERY_ROLE on the recovery timelock/);
  });

  it("M-1: one recovery batch strips the guardian everywhere, including its cancel right on the main timelock", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const guardian = s.wallets.guardian.account;
    await s.token.write.pause({ account: guardian });
    await s.executor.write.pause({ account: guardian });
    await s.dvpExecutor.write.pause({ account: guardian });

    const removal = await scheduleRecovery(s, [
      call(s.token, "unpause"),
      call(s.executor, "unpause"),
      call(s.dvpExecutor, "unpause"),
      call(s.token, "revokeRole", [ROLES.GUARDIAN, guardian.address]),
      call(s.vault4626, "revokeRole", [ROLES.GUARDIAN, guardian.address]),
      call(s.vault7540, "revokeRole", [ROLES.GUARDIAN, guardian.address]),
      call(s.executor, "revokeRole", [ROLES.GUARDIAN, guardian.address]),
      call(s.dvpExecutor, "revokeRole", [ROLES.GUARDIAN, guardian.address]),
      call(s.timelock, "revokeRole", [ROLES.CANCELLER, guardian.address]),
    ]);
    await networkHelpers.time.increase(removal.delay);
    await removal.execute();

    for (const c of [s.token, s.vault4626, s.vault7540, s.executor, s.dvpExecutor]) {
      assert.equal(await c.read.hasRole([ROLES.GUARDIAN, guardian.address]), false, `guardian kept on ${c.address}`);
    }
    assert.equal(await s.timelock.read.hasRole([ROLES.CANCELLER, guardian.address]), false);
    assert.equal(await s.token.read.paused(), false);
    assert.equal(await s.executor.read.paused(), false);
    assert.equal(await s.dvpExecutor.read.paused(), false);
    const next = await schedule(s, s.token.address, encodeFunctionData({ abi: s.token.abi, functionName: "unpause" }));
    await viem.assertions.revertWithCustomError(
      s.timelock.write.cancel([next.id], { account: guardian }),
      s.timelock,
      "AccessControlUnauthorizedAccount",
    );
  });

  it("M-1: the recovery timelock cannot grant roles, change hooks, upgrade, or propose on the main timelock", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const recovery = s.recoveryTimelock.address;
    const forbidden = [
      call(s.token, "grantRole", [ROLES.MINTER, recovery]),
      call(s.token, "revokeRole", [ROLES.AGENT, s.wallets.agent.account.address]),
      call(s.token, "installPolicy", [s.hook.address, "0x"]),
      call(s.token, "upgradeToAndCall", [s.implementations.token.address, "0x"]),
      call(s.executor, "grantRole", [ROLES.OPERATOR, recovery]),
      call(s.dvpExecutor, "grantRole", [ROLES.OPERATOR, recovery]),
      call(s.timelock, "grantRole", [ROLES.CANCELLER, recovery]),
      call(s.timelock, "revokeRole", [ROLES.PROPOSER, s.wallets.governance.account.address]),
      call(s.timelock, "schedule", [s.token.address, 0n, "0x", zeroHash, zeroHash, 7n * 86_400n]),
    ];
    for (const f of forbidden) {
      const op = await scheduleRecovery(s, [f]);
      await networkHelpers.time.increase(op.delay);
      const failure = await revertOf(op.execute(), [...s.recoveryTimelock.abi, ...s.token.abi, ...s.timelock.abi] as Abi);
      assert.equal(failure?.errorName, "AccessControlUnauthorizedAccount", `allowed: ${f.data.slice(0, 10)}`);
    }
  });

  it("an EXECUTOR_ROLE on the timelock held by the zero address, which opens execution to anyone, fails the post-deploy check", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const executorRole = await s.timelock.read.EXECUTOR_ROLE();
    const op = await schedule(
      s,
      s.timelock.address,
      encodeFunctionData({ abi: s.timelock.abi, functionName: "grantRole", args: [executorRole, zeroAddress] }),
    );
    await networkHelpers.time.increase(op.delay);
    await op.execute();
    await assert.rejects(assertHandedOver(s), /the zero address holds EXECUTOR_ROLE on the timelock/);
  });

  it("a PROPOSER_ROLE on the timelock held by any known account but governance fails the post-deploy check", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const proposerRole = await s.timelock.read.PROPOSER_ROLE();
    const operator = s.wallets.operator.account.address;
    const op = await schedule(
      s,
      s.timelock.address,
      encodeFunctionData({ abi: s.timelock.abi, functionName: "grantRole", args: [proposerRole, operator] }),
    );
    await networkHelpers.time.increase(op.delay);
    await op.execute();
    await assert.rejects(assertHandedOver(s), new RegExp(`${operator} holds PROPOSER_ROLE on the timelock`));
  });

  it("an EXECUTOR_ROLE granted on the intent token to any account but the two executors fails the post-deploy check", async function () {
    const s = await networkHelpers.loadFixture(stack);
    await assertHandedOver(s); // the stack as deployed passes
    const operator = s.wallets.operator.account.address;
    const op = await schedule(
      s,
      s.token.address,
      encodeFunctionData({ abi: s.token.abi, functionName: "grantRole", args: [ROLES.EXECUTOR, operator] }),
    );
    await networkHelpers.time.increase(op.delay);
    await op.execute();
    assert.equal(await s.token.read.hasRole([ROLES.EXECUTOR, operator]), true);
    await assert.rejects(assertHandedOver(s), /holds EXECUTOR_ROLE on the intent token/);
  });
  /** A lien rule beside a minimum position lets a pledgor leave one free unit so no seizure passes; beside the rule that
   * refuses plain transfers, every seizure fails. The check refuses both pairs, whatever the profile lists. */
  it("a token listing the lien agent's rule beside MinPositionRule or ExecutedOnlyRule fails the post-deploy check", async function () {
    const s = await networkHelpers.loadFixture(stack);
    const agent = await viem.deployContract("LienAgent", []);
    const lienRule = await agent.read.RULE();
    await attest(s, lienRule, ATTEST.RULE);
    let executedOnly = s.rules.executedOnlyRule?.address;
    if (executedOnly === undefined) {
      executedOnly = (await viem.deployContract("ExecutedOnlyRule", [])).address;
      await attest(s, executedOnly, ATTEST.RULE);
    }
    await networkHelpers.impersonateAccount(s.timelock.address);
    await networkHelpers.setBalance(s.timelock.address, 10n ** 18n);
    const rules = await s.hook.read.rules([s.token.address]);
    assert.ok(rules.some((rule) => isAddressEqual(rule, s.rules.minPositionRule!.address)));

    await s.hook.write.setRules([s.token.address, [...rules, lienRule]], { account: s.timelock.address });
    await assert.rejects(assertHandedOver(s), new RegExp(`token ${s.token.address} lists EncumbranceRule beside MinPositionRule`, "i"));

    await s.hook.write.setRules([s.token.address, [s.rules.credentialRule.address, executedOnly, lienRule]], { account: s.timelock.address });
    await assert.rejects(assertHandedOver(s), new RegExp(`token ${s.token.address} lists EncumbranceRule beside ExecutedOnlyRule`, "i"));
  });
});
