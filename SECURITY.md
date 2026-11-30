# Security and audit preparation

Proprietary code (see [`LICENSE`](LICENSE)). Report suspected vulnerabilities privately to the repository owner,
Filipe Venancio; do not open public issues.

This file collects what an external auditor receives, so the audit scope is not reconstructed from git history. Each
item links to where it is maintained; this file only indexes and summarises.

## 1. Audit package

| Item | Where |
|---|---|
| Brief: architecture, rules, phase scope | [`CLAUDE.md`](CLAUDE.md) |
| Security model: roles, delays, invariants | [`README.md` → Security model](README.md#security-model) |
| Deployment runbook, including the council procedure | [`README.md` → Deployment runbook](README.md#deployment-runbook) |
| Deviations from the brief | [`README.md` → Deviations from the brief](README.md#deviations-from-the-brief) |
| Decision log, owner decisions, review validations | [`PLAN.md`](PLAN.md) |
| Static-analysis suppressions and their reasons | §4 below |
| Mutation-testing results | §5 below |
| Findings that contradict reasonable assumptions | §3 below |
| Reference build for the audited tag | GitHub release `release-build-<tag>.tar.gz` (from `.github/workflows/release.yml`): `manifest.json` plus build-info for in-scope sources only; no tests, mocks or OZ-rooted jobs |

**Audited revision:** a `v*` tag. Its reference build is reproducible from the source at that tag
(`npm ci && npm run verify:reproducible`) and must match the published archive.

## 2. Scope

In scope, everything under `contracts/`, which holds no test and no mock: the tests are in `test/solidity/` and the mocks in `test/mocks/`:

| Area | Contracts |
|---|---|
| Base | `base/PolicyGatedCoreUpgradeable` (the roles, guardian and recovery, pause, hook pointer, registry and upgrade checks every template shares), `base/PolicyGatedERC20Upgradeable` (the fungible base over it) |
| Templates | `tokens/GatedToken`, `tokens/IntentToken`, `tokens/Gated721` (the ERC-721 template, on the core alone), `tokens/Gated1155` (the ERC-1155 template, on the core alone), `vaults/GatedVaultBase` (what both vaults share: the issuer's mint and burn refused, and the third-party payer and receiver check), `vaults/Gated4626Vault`, `vaults/Gated7540Vault`, and each vault's second contract with what the pair shares: `vaults/Gated7540Settlement` and `vaults/Gated7540Common`, `vaults/Gated4626Management` and `vaults/Gated4626Common` (a second contract is created by its vault implementation's constructor; that codehash pins the address, and the post-deploy check compares the code with the release) |
| Mixin | `mixins/IntentSettledUpgradeable` |
| Policy | `hooks/ComplianceHook` (one per deployment, shared by every token), `hooks/BaseRule`, `hooks/rules/{Credential,MinPosition,HolderRestriction,SettlementWindow,FundHolders,SupplyCap,ExecutedOnly}Rule` |
| Credentials | `identity/CredentialRegistry` (immutable, not a proxy, not attested; the `CredentialRule` codehash covers its address, not its code) |
| Fund | `fund/Fund` (not a proxy, not attested; the `FundHoldersRule` codehash covers its address, not its code) |
| Governance | `governance/PolicyRegistry`, `governance/GovernanceTimelock` (the main timelock: OZ `TimelockController` plus a revoke-`CANCELLER_ROLE`-only `RECOVERY_ROLE`) |
| Settlement | `intents/IntentExecutor`, `intents/DvPExecutor` (neither is a proxy, and neither is attested: each token authorises an executor by granting it `EXECUTOR_ROLE`), `intents/OrderSettlement` (not a proxy, not attested, and with no role on any token: makers give it allowances and sign orders), `intents/SignedEntry` (immutable, no roles: a vault judges it as any other payer), `intents/SignedExit` (immutable, no roles: it moves a holder's shares on that holder's signature and permit, and claims for a controller that made it an operator) |
| Deployment | `deploy/ProxyDeployer`, `deploy/TokenProxy` |
| Portfolio | `portfolio/Portfolio`, `portfolio/ERC4626Adapter`, `portfolio/Gated4626Adapter` (a feeder class's position in its master fund), `portfolio/GuardedAccount` (immutable, attested as `PORTFOLIO` and `ADAPTER`), `portfolio/ERC20CallValidator`, `portfolio/ERC4626CallValidator` (attested as `VALIDATOR`) |
| Pricing | `nav/NavDesk` (immutable, not attested: it acts by the `SETTLER_ROLE` it holds), `nav/FeeModel` (immutable, attested as `FEE_MODEL`) |
| Distribution | `distribution/Distributor` (immutable, one per token, not attested: it holds its own funding and asks the token for roles) |
| Escrow | `escrow/LienVault` (immutable, no role table and no role on any token, not attested: it holds pledged tokens under liens, and asks a token for its `AGENT_ROLE` at call time for `recover` alone) |
| Interfaces | `interfaces/*` (frozen; ERC-165 ids, event topics and reason codes pinned by `test/solidity/InterfaceFreeze.t.sol`; the owner has reopened them on instruction several times, and `InterfaceFreeze.t.sol` dates most re-pins, up to 2026-11-13 for ERC-8473. The latest, of 2026-11-19, are `IFund` and `ICredentialRegistry` for entities and `IDistributor` for `claimBatch`, which the test pins without a dated note. An interface added since then for a new contract is pinned there too; they are frozen again) |

Also in scope: `ignition/modules/{Core,CoreHandover,CoreParts,PartsHandover,Fund,Legos,Product,FundOpen,roles}.ts`,
`ignition/parts.ts` and `ignition/profiles.ts`, which carry the deployment order, the parts a core deploys and their hand-over,
role grants, the hand-over to the timelock and each product's rule list.

Out of scope: OpenZeppelin 5.3.0 (the newest release whose files used here need no Cancun opcode; `@openzeppelin/contracts`, `-upgradeable`; `TimelockController` is the base of `GovernanceTimelock`, which both timelocks are),
the KYC attesters' off-chain verification, and test mocks.

Build: solc 0.8.30, `evmVersion: paris`, optimizer 200 runs, no metadata hash, the same in Hardhat and forge.

## 3. Things that differ from what you might assume

1. **A token's address is fixed by its symbol, not by its configuration.** CREATE2 over `ERC1967Proxy(impl, initData)`
   would make the address depend on `initData` (admin, guardian, hook, rules), so changing any of them would move the
   token. `ProxyDeployer` instead CREATE2s `TokenProxy(impl, "")` with salt `keccak256(symbol)`, so the address depends
   only on the deployer, the symbol and the implementation, and the council can compute it off-chain. `deploy`:
   - is owner-only. The address does not cover the init data, so anyone else could otherwise occupy it with their own
     admin. Ownership moves to the operations account in `CoreHandover`, so a product launches without a timelock delay;
   - refuses, before it creates the proxy, an implementation that its registry (fixed at construction) has not attested
     as `IMPLEMENTATION` (`ProxyDeployer_ImplementationNotAttested`). The token cannot check this itself: its
     initialiser is the implementation's own code;
   - initialises in the same transaction (the token installs its rule list on the shared hook in its initialiser);
   - checks that the token names the deployer's registry (`ProxyDeployer_RegistryMismatch`), that the hook is installed,
     that it holds exactly the rules the deployer expected for the new token (`ProxyDeployer_RulesMismatch`), and the
     symbol;
   - allows each symbol once.

   A reverted deploy leaves no proxy and does not use up the symbol. Tests: `test/solidity/deploy/ProxyDeployer.t.sol`,
   `test/nodejs/deployment.test.ts`.
2. **`TokenProxy` is created with empty init data.** OZ 5.3.0's `ERC1967Proxy` accepts that (later releases refuse it
   unless a subclass allows it), and a proxy left open could be initialised by anyone first. Here, `ProxyDeployer`
   initialises in the same transaction that creates the
   proxy, so no uninitialised `TokenProxy` of this system exists after any transaction. A `TokenProxy` deployed by any
   other route is not one of this system's tokens. Pinned by tests:
   - a failed `initialize` leaves no code at the address;
   - re-initialising a deployed token reverts.
3. **A hook's attestation covers its code, not any token's rule list.**
   - The hook's only immutable is `REGISTRY`, inside the attested codehash. One attestation of one hook covers every
     token of the deployment, and a second instance on the same registry shares that codehash.
   - Each token's ordered rule list is storage, keyed by token. A contract can set the list of its own address and of no
     other (a token does it in its initialiser); anyone else needs that token's `DEFAULT_ADMIN_ROLE`, asked live.
   - Controls:
     - each rule is attested on its own and re-checked by `setRules`;
     - after the initialiser, only the token's admin (the timelock) can change the list, and only the timelock can
       install another hook, which must name the token's own registry (`PolicyGated_HookRegistryMismatch`);
     - `ProxyDeployer` reverts unless the hook holds exactly the expected rules for the new token;
     - the post-deploy check asserts every token runs the one recorded hook and that its list equals the product's `rules`.
   - Tests: a second hook on the same registry is attested through the shared codehash, `Product` completes on it, and
     the post-deploy check refuses it; a hook on another registry is refused by the token before anything is created
     (`deployment.test.ts`).

Further limits recorded during review:

- **`canExecute` takes the account that would call, so the answer does not depend on who asks.** It says
  `NOT_EXECUTOR` first when that account lacks `EXECUTOR_ROLE`, then runs the checks `executeTransfer` runs, with that
  account as the rules' operator. An intent that names an executor pre-flights true only for that account: for any
  other, once the deadline and nonce checks pass, it returns `WRONG_EXECUTOR` (`intents.test.ts`).
- **The token does not enforce a stated consideration.** An intent can state what its signer is to receive
  (`considerationToken`, `considerationAmount`). The token hashes both fields into the digest the holder signs and reads
  them only to reject an intent that states a consideration without naming an executor
  (`CONSIDERATION_NEEDS_EXECUTOR`). Only the executor the intent names can enforce the payment, if its code does.
  `DvPExecutor` does. `IntentExecutor` moves one token and cannot enforce a payment, so it refuses an intent that
  states one, naming it or not, with `IntentExecutor_ConsiderationNotSupported(index)` before the token is called
  (`test_WhenTheIntentNamesTheIntentExecutorAndStatesAPayment_ItIsRefusedAndNothingMoves`). Without that, a signer who
  read a payment in the message and did not check which contract the `executor` field names would see the shares
  move without it. The token's `canExecute` does not see this refusal: it belongs to the executor.
- **What the DvP executor trusts, and what it does not** ([`DvPExecutor` page](docs/contracts/DvPExecutor.html)). An operator chooses
  which signed legs to pair, when to submit, and the token addresses, and cannot redirect value: each party's signature
  covers the other party, the amounts, both tokens and the executor, the mirror check ties the two together, and for an
  ERC-3009 cash leg the buyer's nonce commits to the whole securities intent and to the security token's address.
  The address matters. With the bare intent hash as the nonce, an operator could pair the buyer's authorization with a
  substituted security token that reports the genuine hash and delivers nothing
  (`test_WhenAnOperatorSubstitutesACounterfeitSecurityToken_TheAuthorizationIsRefused`). There is no on-chain allowlist
  of tokens: a party who signs a trade that names a counterfeit token loses to it. In the ERC-3009 form the buyer's
  wallet shows an opaque nonce and cannot show what the buyer receives.
- **DvP pre-flight limits.** It does not check `OPERATOR_ROLE`. For an
  ERC-3009 cash token it cannot check the buyer's signature or the token's pause and blocklist. Legs on tokens that share
  policy state, such as two classes of one fund, are each checked against the state before either has run, so a swap
  that the first leg turns into a new investor can pass pre-flight and fail on the second leg
  (`test_WhenTheFundIsAboveItsLoweredCap_ASwapOfTwoClassesPassesPreflightAndFailsOnTheSecondLeg`).
- **ERC-3009 is a Draft, and its token is outside the hook.** The executor was written against Circle's FiatToken v2.2,
  which has the `bytes` signature overload of `receiveWithAuthorization`; that overload has to be present on any token
  and chain it is used with. A blocklisted executor, buyer or seller, or a paused cash token, fails the whole trade. A
  fee-on-transfer cash token fails the trade: usually in the payout, with the cash token's own `ERC20InsufficientBalance`
  because the executor received less than it must pay, and with `DvPExecutor_CashNotConserved` when a stray balance
  in the executor covers the shortfall or the fee falls on the payout alone. Anything sent to the executor by mistake
  stays there: it has no sweep.
- **Pre-flight answers for the latest block; a write lands in the next one.** At a time boundary (lockup end, window
  close, intent deadline, intent `validAfter`) they can differ by one second (`time.test.ts`).
- **7540 operators are full delegates** (review L-5). Per ERC-7540, an approved operator can create requests that pull
  the owner's assets or shares under any controller, not only claim. Owners should approve only custodians they would
  trust with the assets. Pinned by `test_WhenAnOperatorRequestsUnderItsOwnController_ItIsAFullDelegatePerErc7540`.
- **Dust and the investor cap** (review L-1). A payer the policy accepts can deposit 1 wei into the 4626 vault for a credentialed, empty receiver
  and take a fund investor slot, and 1 wei sent to an exiting holder breaks an exact-balance exit.
  `MinPositionRule` closes the slot grab where it is listed with a non-zero minimum: a transfer or mint that would leave an account between 0
  and the minimum is refused (`BELOW_MIN_POSITION`), as is an exit that would leave such a remainder. It does not stop 1
  wei being sent to an existing holder at or above the minimum, and an exit of the old exact balance then reverts with
  `BELOW_MIN_POSITION`; the holder exits the current balance (`maxRedeem`). It is off by default (a
  minimum of 0), and a product sets none unless `Product` is given one. Where none is set, the mitigation is
  operational: the agent cleans up dust (forced transfer or burn) and monitoring watches slot usage. FORCED and an enforcement
  burn are exempt, so an agent can still leave a remainder.
- **The fund's investor cap is a ratchet** (review L-4). A new investor passes when `count < cap`, or when
  `count == cap` and the move empties the sender's only class (net zero). So above a lowered cap no new investor is
  admitted, net-zero moves included, until the count comes back down. Existing investors can still move among
  themselves and exit. Pinned by
  `FundHoldersRule.t.sol::test_WhenTheCountIsAboveALoweredCap_ANetZeroMoveIsStillRejected`.
- **The investor cap does not hold a place for an open 7540 request** (outside review, 3.2 and 3.3; accepted by the owner
  for the first version, decision P27). A full `requestRedeem` takes the investor out of the count while the shares wait
  unburned in the escrow, and `requestDeposit` reserves no place. So when the fund fills up meanwhile, a reject that returns
  the shares, or a deposit claim, is refused with `MAX_HOLDERS`. A claim probes a mint to the controller before it mints
  to the receiver, so naming a receiver the fund already counts does not get a new controller's claim through. The agent's recovery always works, and delivering to an
  account that holds nothing puts the count above the cap, where it stays until investors leave. The mitigation is
  operational: the agent rejects deposit requests near the cap, and a monitor alerts when `Fund.holderCount()` is
  above `Fund.holderCap()`. Whether a redeeming investor still counts as a holder is for counsel. Pinned by
  `FundIntegration.t.sol::test_WhenARejectedRedemptionReturnsSharesToAnInvestorWhoWasReplaced_TheFundCapAppliesAndRecoveryIsCounted`
  and `Gated7540Vault.t.sol::test_WhenACapFilledAfterSettlement_TheAgentDeliversTheStrandedShares`.
- **Dropping the fund rule from a class's list un-caps it silently.** The hook accepts any attested list, and nothing in it
  knows about the fund, so a list without `FundHoldersRule` stops the class from counting investors and from enforcing
  the cap (a fourth investor gets in at a full cap, and the fund's count does not know). Replacing the rule in the fund
  without updating the lists has the opposite effect: every class fails closed (`NOT_FUND_CLASS`) until its list names the
  new rule. `Fund.isClassIntact(token)` and `Fund.firstBrokenClass()` report both; the post-deploy check asserts none is
  broken, and monitoring should poll `firstBrokenClass()`. They detect, they do not prevent. A test drops the rule through
  the timelock and shows the cost (`fund.test.ts`, `FundIntegration_Integrity`).
- **Account-level answers are not movement answers.** `canSend` and `canReceive` take no amount and no kind. `canSend` is
  false for an address-frozen (`HolderRestrictionRule`) or a locked holder, although `forcedTransfer` still passes the rules for both and an enforcement burn
  passes for a locked one. `canReceive` is false for an account without an active credential that the token's policy accepts (a lapsed one included), an address-frozen account and a token that is not a fund class; the holder
  caps are not in it (ERC-7943 keeps quantitative rules out), so a new holder at a full cap reads true and the cap refuses
  the movement. The vaults' `maxDeposit` and `maxMint` and the 7540 request and deposit-claim checks probe a mint of a very large
  amount (`type(uint128).max`), and `maxRedeem` and the 7540 redemption claims a burn of nothing, so none of them reads a
  minimum position up to `type(uint128).max` as a block.
  A rule that bounded the size of a position (a supply cap, a maximum balance) would refuse the mint probe and zero
  `maxDeposit` and `maxMint`; none of the shipped rules does.
- **Money does not reach or leave a vault through someone the policy refuses** (`GatedVaultBase`). A payer other than the
  receiver or controller, a receiver of redemption cash other than the owner or controller, and on the 7540 a controller
  other than the shares' owner must pass the zero-amount enforcement probe (`GatedVault_ThirdPartyNotEligible`). So a
  custodian depositing for clients needs a credential. A holder paying itself is not judged, so a lapsed holder can
  leave, and a holder cannot name a lapsed address as controller to get round that. The `max*` views name one account,
  so they do not say any of this. The probe is judged when the money moves: nothing checks a payer's source of funds
  beyond its credential.
- **A token's own address is not judged by `CredentialRule`,** on either side. A 7540's escrow is that address, and a
  credential there could lapse or be blocked and stop every redemption. Stopping a vault stays with `pause()` and
  `HolderRestrictionRule`, and a freeze on the vault's own address stops its escrow. A vault whose asset is gated is an
  ordinary holder of that asset and needs a credential there. The cost: a holder can send a token to the token's own
  address by mistake, and the agent recovers it with `forcedTransfer`.
- **Credentials: the attester decides who may hold, and a lapse stops only receiving.** `CredentialRegistry` records what an
  attester says and verifies no KYC. A compromised attester key can credential any address for every token whose policy
  trusts that attester, with any bit the attester may assert. The limits are the attester's allowed bits, the token's
  attester bitmap and required bits (`setPolicy`), `validUntil`, and the guardian's `killAttester` (its holders become
  exit-only at once) and `blockSubject`. A holder whose credential lapsed, or whose attester was killed, can still send,
  burn and redeem and cannot receive; only a blocked or unknown holder cannot send. That is deliberate (a holder must be
  able to leave), so a lapse does not stop funds already held: the address freeze, the lockup and `forcedTransfer` do.
  An enforcement burn (`burn`, which the policy sees as FORCED) is not judged on the sender, so the issuer can burn
  from a blocked holder. The council attests `CredentialRule`, whose codehash covers the registry's address and not its code, so it
  reads the registry (code, admin, attester list) first. A core may read another core's registry
  (`credentials: "external"` in its profile): that registry's admin then decides who does KYC for the issuer's tokens, and
  its guardian can block their investors with no delay. The deployment names both, and the post-deploy check refuses the
  stack unless they hold those roles and neither the core's named accounts nor its timelocks hold another role there; it
  does not stop the admin granting a role later. Eligibility is an address's: the rule judges each address on its own record. Pinned by `CredentialRegistry.t.sol`,
  `CredentialRule.t.sol`, `test/nodejs/credentials.test.ts` and, for an external registry, `test/nodejs/products.test.ts`.
- **`claimBatch` pays what it can and says what it could not.** Anyone may submit many holders' lines at once. A holder
  already paid, one the token says may not receive, and one the asset refuses, as a gated cash token refuses an account it
  does not accept, are passed over with an event and the last two stay unclaimed; a wrong proof or a line above the
  funding reverts the batch. The payment is tried, and taken back in the books if the asset refuses it. An asset that
  burns all the gas it is given still fails the whole transaction, and the asset is whatever the maker and the checker
  agreed on. Pinned by `Distributor.t.sol::Distributor_ClaimBatch`.
- **`OrderSettlement` moves tokens under allowances, bounded by signed orders.** A maker that trades through it gives it
  an allowance, or approval for all of a multi-token's ids, and signs orders. The contract is immutable and moves a
  maker's tokens only as a signed order of that maker allows: to the other maker of the fill, never past the order's
  amount, never for less than its limit rounded up, not after a cancel or the deadline. Within that, the operator
  chooses which orders meet, in what amounts and at what price between the two limits; with no fee and no receiver but
  the makers, the difference goes to one of the makers and never to the operator. It holds no role on any token, so a
  token's policy judges each leg as a plain transfer between the two makers. Limits: a token that lists
  `ExecutedOnlyRule` cannot trade here, and a settlement window does not apply to it; what is filled is kept for an
  order's hash and what is cancelled for a maker's nonce, so two orders signed with one nonce both fill and one cancel
  stops both; an ERC-20 that keeps part of a transfer is refused, at the cost of two balance reads for each leg; and
  `canFill` checks no allowance, and no balance of a token that has no pre-flight of its own. Pinned by
  `OrderSettlement.t.sol`, with a fuzz over sequences of fills of one order.
- **`SignedExit` is trusted with more than it uses.** A controller makes it an operator on a 7540 so that anyone can
  deliver that controller's settled claims, and under ERC-7540 an operator is a full delegate: it could file requests
  and name any receiver. The contract is immutable and offers one function without a signature, `claimFor`, which
  claims in full with the controller as receiver, and its tests pin that it files nothing and pays nobody else. With the holder's signature it does one more thing on a 7540: an exit signed as synchronous reaches the vault's three-argument `redeem`, which there is a claim, so it pays settled redemption cash to the receiver the holder signed, whom the vault still judges. A
  holder that does not want that trust does not make it an operator and claims for itself. An exit needs the holder's
  signature for where the cash goes and the least it accepts, so whoever submits it can change neither; the receiver
  still has to pass the vault's own third-party check. A request names no minimum, as with a signed entry: the
  period's approved price is the protection. `claimFor` passes over a claim the vault refuses, so a controller the
  policy blocks keeps its claim with the vault until it is unblocked or the agent's `recoverClaimable` delivers it.
  A holder that already made the contract its operator on a 7540 needs no permit for a request: the vault spends no
  allowance for an operator, so the permit passed with such an exit goes unused. Nothing on the contract moves shares
  without a fresh signed `Exit`. Pinned by `SignedExit.t.sol`.
- **A nonce is one bit, and a signer's client chooses how they pack.** An intent's nonce, a signed entry's and a signed exit's are kept
  as bit `nonce & 0xff` of word `nonce >> 8`. Numbered one after the other, 256 nonces share a storage slot; chosen at
  random, each takes its own, as before. Nothing forces a client to number them, so the saving in state is the
  operator's to take. A cancelled nonce and a used one are the same bit.
- **A fund counts investors by the entity an attester names, and only as well as the attester names it.** A record may
  carry an entity, an opaque number in its attester's numbering, and a fund built over the registry counts every holding
  address with the same attester and number as one investor. Four limits follow. The number is public, so it shows that
  two addresses are one investor, though not which; an investor that wants no such link keeps entity zero and takes a
  place for each address. The count follows the registry only when someone calls `Fund.rekey(address)`, which anyone
  may: until then an address linked after it started holding is still counted apart, which errs on the strict side, and
  one unlinked after is still counted with its entity, which a monitor on `CredentialSet` must catch; `rekey` can put
  the count above the cap, where nobody new is admitted. An entity belongs to one attester's numbering, so the same
  investor verified by two attesters is two investors. An attester, or whoever holds its key, that gives an address the
  entity of an investor already counted gets that address admitted to a full fund without the count rising: naming
  entities is part of the trust already placed in an attester, and killing the attester does not undo the links it wrote.
  And only the fund's count uses it: the guardian blocks
  addresses, not entities, and a minimum position is still judged address by address. A fund built with no registry
  counts addresses, as does one built before a registry had entities; the constructor refuses a registry that does not
  answer the current interface. The decision on a sender reads the key the fund counted it under, never the registry, so
  a pre-flight agrees with the write while a `rekey` is outstanding. Pinned by `FundEntities.t.sol`, with the invariant
  `invariant_TheCountIsTheInvestorsAmongTheCountedAddresses`.
- **A pause blocks mint as well.** Only FORCED movements pass: `forcedTransfer`, the issuer's `burn`, and the 7540 vault's `recoverRedeemRequest` and `recoverClaimable`. Enforcement during a pause is `forcedTransfer`
  to a quarantine account (holding an active credential the token's policy accepts, never address-frozen: the freeze on a receiver applies to FORCED), or
  `burn`. So a stolen `BURNER_ROLE` or `AGENT_ROLE` key can destroy or move holdings while the token is paused, and the pause is no defence against it: the guardian revokes the role, with no delay (`revokeRole` accepts it for `MINTER_ROLE`, `BURNER_ROLE` and `AGENT_ROLE`, and for no other role). The post-deploy check also refuses those roles on anything but a Safe of two signers or more. A stolen guardian key can take those roles from every token until the timelock grants them again, which stops minting and enforcement for the delay, as its pause stops transfers. The ERC-3643 reference token's agents can also mint while paused
  (checked 2026-10-23; the ERC-3643 text itself was not checked).
- **`canTransfer` can say yes where the write reverts.** ERC-7943 forbids `canTransfer` to fail on a balance check, so an
  amount above the balance reads true when the hook accepts it and nothing is frozen on the sender, and the write reverts with the base's `ERC20InsufficientBalance`. While
  part of the balance is frozen, an amount above the unfrozen balance reads false: the standard asks `canTransfer` to
  validate the unfrozen amount, but does not say which rule wins above the balance, and this follows the draft ERC's
  reference, so a one-unit freeze flips the answer. `canTransferWithReason` and `canExecute` make no exception and say
  no with `INSUFFICIENT_UNFROZEN`. An integrator that wants to know whether a movement will succeed should call those.
- **An enforcement burn is the `burn` function, not the burner's account.** `burn` reaches the policy as FORCED, and a
  holder's own burn (a vault redemption) as BURN, whoever the holder is: no check reads the operator's role. A burner
  that also invests redeems under its own lockup, minimum and freeze like anyone else (until 2026-11-13 it passed its
  own lockup and minimum). `burn` takes tokens from an address-frozen or locked account and during a pause, as
  `forcedTransfer` does (owner decision of 2026-11-13, replacing RD4).
- **A policy that cannot be asked rejects, and its revert data is lost.** The token asks its policy through one bounded
  static call that copies one word. A policy that reverts, runs out of gas, answers fewer than 32 bytes or has no code
  reads `CHECK_UNAVAILABLE`: `canSend`, `canReceive` and `canTransfer` return false and never revert, and a movement
  reverts with `ERC8473PolicyRejected(CHECK_UNAVAILABLE)`, not with whatever the policy reverted with. A rule that
  reverts inside the hook therefore shows up as that one code; the trace has the cause.
- **ERC-8473 (uRWA Policy) is a draft, and two readings of it are ours.** The tokens and the hook take its names, ids
  and requirements as its pull request stood on 2026-11-13; a change to the draft can move them. `wantsAfterTransfer()`
  takes no token and may not read the caller, so the shared hook answers true for every caller and every movement pays
  the `afterTransfer` call, which returns at once for a token none of whose rules wants it. The draft says a policy keeps
  no movement-derived state from an earlier installation; the fund's investor count is kept on purpose, and
  `FundHoldersRule.onInstall` refuses to go live unless the previous policy listed the rule, or the class has no supply
  and the fund has not registered it yet. A hook replacement that lists the rule on both sides therefore keeps the
  count; one that dropped it in between cannot bring it back. The hook tells every rule before it stores a list from the installation's data, so
  installing the same hook again with the rule added is refused too. `setRules` tells every rule it adds the same way
  (2026-11-19; until then it called no rule), so a list that dropped the rule cannot take it back. The rule accepts a previous list that held another rule of the same fund, which is how a fund's rule is
  replaced on a class with holders. What is left is a limit, not a gap: a registered class that drops the rule stays
  un-capped for good, emptied or not, because holders that left it meanwhile are still in the fund's count and there
  is no recount (until 2026-11-29 an emptied class could take the rule back over that count). `Fund.isClassIntact`
  and `firstBrokenClass` show it, and the fund goes on counting the holders the class had when it dropped the rule.
- **`installPolicy` runs the new policy's code.** The token calls the policy's `onInstall` while holding its reentrancy
  guard, so the policy cannot move tokens or install another policy from there, and a revert undoes the installation.
  The policy is attested and the call is the timelock's.
- **A frozen remainder below the minimum makes `maxRedeem` overstate.** `maxRedeem` is the unfrozen balance, and the minimum
  judges the whole balance. A holder whose frozen amount is above zero and below the minimum cannot redeem all of
  `maxRedeem`: the frozen remainder would be left behind and the redemption reverts with `BELOW_MIN_POSITION`. The holder
  redeems less, or the agent lowers the frozen amount first. Pinned by `test_WhenAFrozenRemainderBelowTheMinimumWouldStay_RedeemingAllOfMaxRedeemReverts`.
- **A below-minimum 7540 claim reverts.** A request cannot know how many shares it will buy, so a fresh controller is not
  refused for size. If the shares claimed, added to what the receiver already holds, come to less than the minimum, the claim reverts with `BELOW_MIN_POSITION` and
  the claimable stays until the agent's `recoverClaimable` (an enforcement mint, exempt) delivers it, or the agent
  rejects the request while its period is open.
- **The 7540 escrow is pooled, and enforcement on it is per controller.** Pending redemptions are booked per
  controller, but their shares sit in one balance at the vault's own address. `forcedTransfer` out of that address may
  take only the shares above the booked total (`Gated7540Vault_ExceedsSurplus`): shares that reached the vault outside
  a request. `setFrozenTokens` on it reverts (`GatedVault_Unsupported`), since a frozen amount there could not name
  a controller. One controller's redemption is rejected, or moved with `recoverRedeemRequest`. Tooling
  that calls `setFrozenTokens` on the vault's address, or forces booked shares out of it, sees a revert. Pinned by
  `Gated7540VaultUnit_Escrow`.
- **The timelocks wait 24 hours by default, and each has a floor of 1 hour.** `GovernanceTimelock` refuses less
  than the floor at deployment and in `updateDelay` (`GovernanceTimelock_DelayBelowFloor`). The post-deploy check asserts
  at least 24 hours on both timelocks at hand-over. So the guardian has a day to cancel a bad change, and governance can
  later lower the main delay to 1 hour through a delayed operation. The recovery timelock is the same contract, and its
  powers only undo the guardian's. Pinned by `GovernanceTimelockUnitTest`.
- **The operations account places products without a delay.** It owns `ProxyDeployer`, because a launch only adds a proxy
  over attested code and touches nothing that exists. A stolen operations key can still place a token over an attested
  implementation with its own admin, and can use up a symbol. It cannot change an existing product, and such a token is
  not one the issuer published: holders and integrators should take addresses from the issuer's list. The post-deploy
  check (`scripts/lib/check.ts`) runs on every test deployment through the fixture's `assertHandedOver`, and against a
  live network with `npm run check`, which reads the addresses from a stack file the operator keeps; it sees only the
  products and the accounts that file lists, and no CI job runs it against a chain in production. Recovery from a stolen key is a new `ProxyDeployer`, which changes where later tokens land.
- **Revoking an attestation does not affect live tokens.** Attestation is checked at install and upgrade time only.
  The guardian pauses while the timelock removes the component.
- **`totalAssets` of the 7540 vault is indicative** (all shares at the last settlement's value); `preview*` revert, as
  ERC-7540 requires.
- **A `GuardedAccount` is the most dangerous lego in the stack.** It makes whatever calls its permissions allow. Default deny, one narrow validator per call and a timelock on every grant reduce that, and only a review of each permission set closes it. An `approve` gives the spender up to what it allows, and a validator's codehash covers its settings, not the target's behaviour. `ERC20CallValidator.MAX_PER_CALL` bounds one call and is no rate limit: `execute` takes a batch, so one transaction can make any number of transfers of that amount to the validator's one address, and so can many transactions. The money can only go to that address, which the timelock chose. A custodian that does not return money is an off-chain risk no contract covers.
- **A management fee on a 4626 needs an asset with at least six decimals,** and the post-deploy check refuses one with fewer. On a chain with no gas price the counting described below costs nothing.
- **A deposit into a 4626 with no shares writes off the fees owed that its portfolio no longer holds.** With no shares
  the portfolio holds the fee recipient's money and nobody else's, so a loss there is the recipient's, and left owed it
  would come out of the next deposit. Only a deposit that brings money and is open to its receiver writes it off
  (`FeesWrittenOff`); a deposit of nothing, a count or a collection does not, so a value that comes back first still pays. The reading is the portfolio's value at that moment: a recipient
  that leaves fees uncollected in an adapter of an emptied vault bears a fall there that a depositor arrives during, a
  temporary one included. The recipient avoids it by collecting when a vault empties.
- **Fees on a 4626 are charged on the counted value,** so a gain pays only once it has passed the rate limit, and a holder can drain idle money ahead of fees owed: `collectFees` pays what idle money allows, not while paused, and holders come first. A loss below the fees owed reads as zero. A fee model replaced with fees still owed pays them to the new model's recipient, so a timelock batch collects first.
- **A deposit into a 4626 buys at the counted value,** so while a gain waits behind the rate limit a depositor buys a
  part of it from the holders who earned it, as with a fund that books its income in steps. Pricing a deposit at the
  higher of the counted value and the reading would let a high or manipulated reading set what a depositor pays, which
  is what the limit is there to stop.
- **A 4626 never counts nothing while `1e6` share units remain.** Below about half par, after falls that each stayed
  under half, a redemption of all but a few share units would take all of the value counted; it pays one unit less, and
  `maxWithdraw` says so. A fee leaves one unit counted too. So a deposit never buys at a total of nothing, which would
  take what the portfolio still holds, and the only holder of an idle vault cannot close it. Fewer than `1e6` share
  units count as none, so an entry into such a vault prices at par. Pinned by
  `Gated4626VaultPortfolio.t.sol::Gated4626VaultPortfolio_CountedToNothing`, `Gated4626VaultPortfolio_FeeLeavesAUnit`
  and `Gated4626VaultPortfolio_DustSupply`.
- **The rate limit carries what each step leaves over.** Every count restarts the limit's clock; while the limit holds the
  value below a higher reading, what its step rounds off is kept and added to the next, so counts every block, and a
  deposit and a redemption in one transaction, lose nothing to rounding and store up nothing. A value that reads flat, a
  rate of zero, or a count that reaches the reading clears it. A deposit does not move the clock: the count it makes
  first has just restarted it, so its money earns nothing for time before it arrived
  (`Gated4626VaultPortfolio.t.sol::Gated4626VaultPortfolio_SmallVault`).
- **A management fee too small to pay a unit at each count is not paid.** Every count on a 4626 restarts the fee clock and the fee rounds down, so under one raw unit is lost per count, and only one count a block matters, as a second has no time to charge. For a dollar token with 6 decimals that is at most about 2.63 a year on 12-second blocks and 31.54 on 1-second ones. With 2 decimals it is a cent a block: anyone calling `accrue()` every 12 seconds keeps a fund of up to about 2.6 million at 1% a year from paying any management fee, at the cost of the gas. Holding the clock while the fee rounds to nothing is not the fix: the time would build up while the fund is small and be charged to whoever arrives next, in a run 8,219 on 10 million arriving after 1,000 raw units sat for 30 days, where 12 seconds of fee is 0.04. A product with a management fee on a low-decimal asset should take this into account. Pinned by `test_NewMoneyDoesNotPayForTimeBeforeItArrived` and `test_ACountThatRoundsToNoFeeStillRestartsTheClock`.
- **A performance fee too small to pay a unit at a count is not paid.** Once the hurdle is cleared and any catch-up is
  complete, the mark moves to the price after what a count actually charges, so a charge that rounds down moves it to the
  whole price, for the reason under "With no shares nothing is anyone's" below. Under one raw unit of fee is lost per count,
  the management fee's bound, and on a 4626 anyone can count. Inside a soft hurdle's catch-up a charge that rounds down
  changes nothing. Where each count's fee is under a unit, the vault pays none: 1,000 shares of a 6-decimal asset
  gaining one raw unit per count pay nothing, where one count of the whole gain takes 200. Leaving the mark instead was
  tried on 2026-11-29 and charges the gain to whoever holds the shares when it adds up. Pinned by
  `FeeModel.t.sol::test_WhenTheChargeRoundsToNoFeeTheMarkIsThePrice`,
  `test_AChargeInsideTheBandThatRoundsToNothingChangesNothing` and `test_TheLimit_GainsCountedOneUnitAtATimePayNoFee`.
- **A soft hurdle's catch-up is carried across counts.** The desk and the 4626 keep `paidSinceMark`, the performance fee
  paid since the mark last moved, so a count or a period that ends inside the catch-up leaves the mark and its clock where
  they were, and the count that completes it charges what one count would have, to within a unit of rounding. Without it,
  every count inside the band moved the mark to the hurdle and dropped the rest of the catch-up: on a 4626, where anyone can
  count, a soft hurdle worked as a hard one. A price that falls back keeps what was paid; the hurdle's growth meanwhile can
  leave nothing more due. A model swapped in keeps the mark and `paidSinceMark`. One mark per vault, so no investor-level
  equalisation: someone entering inside the band pays into the catch-up on their own gains. Pinned by
  `FeeModel.t.sol::FeeModel_CatchUp`, `NavDesk.t.sol::NavDesk_SoftHurdle` and
  `test_ASoftHurdleCarriesItsCatchUpAcrossCounts`.
- **A signed entry's minimum protects only on a 4626.** A 7540 request has no price yet, so `SignedEntry` refuses a request that names one, and the investor's protection is the period's approved price. A permit is not bound to one entry the way an ERC-3009 authorization is: a permit left unspent can pay for another entry of the same investor, which that investor also signed. A relayer can hold a signed entry back until its deadline, so a short deadline is the investor's control; `cancelEntry` needs a transaction.
- **A vault's asset is trusted to be a plain token.** Two things about it are outside the contracts.
  - *It may refuse an address.* A settlement pays the fee to the fee recipient and nets cash with the cash account, both
    by transfers the asset can refuse. If the asset's issuer blocks either address, every `settlePeriod` reverts, and
    investors of that period are not dealt until the timelock names another recipient (a new `FeeModel`) or another cash
    account (`NavDesk.setSettings`) and the proposal is made again. Nothing is lost. `refundRequest` returns requests
    that never settled. The same holds for a 4626's fee recipient in `collectFees`, which stops fees and nothing else.
    An issuer that uses an asset with a blocklist keeps those two addresses in good standing, and knows the path.
  - *It should not call anyone back when it moves.* An asset with transfer hooks, as ERC-777, gives the payer or the
    receiver control in the middle of a deposit or a payout. A review found one place where that mattered: a 4626
    with a portfolio credited a deposit to its counted value before it pulled the asset, so a count made from inside
    the pull wrote the deposit off again and the vault carried that money uncounted, to be bought into cheaply. It now
    credits last, after the money is in the portfolio
    (`Gated4626VaultPortfolio.t.sol::test_ACountFromInsideThePullLeavesTheDepositCounted`). No other path was found,
    and none is promised: an asset with hooks is not a supported asset.
- **Who holds `SETTLER_ROLE` sets the price.** The vault takes whatever `settlePeriod` is given, and the holder can name any
  cash account that approved the vault. So the role belongs to a `NavDesk`, where two people approve every price and a
  cooldown gives the guardian time to cancel. The timelock can grant it to anyone: that is delayed and visible, not
  prevented. The vault does not check the holder: a desk is not attested, so the vault could not tell one from any other
  account. `NavDesk.isWired()` shows it to monitors and the hand-over check pins it. The holder also names how many shares
  a settlement takes from the redemptions, which through a desk is worked out from the level the timelock set.
- **A redemption gate slows every exit.** The timelock sets the level on the desk, delayed and visible, and a low one keeps
  holders queued. The level is a share of what remains, so a fund winding down must set it to zero or the queue only
  shrinks by the same fraction each period. A holder cannot withdraw a carried part: the agent can hand it back. A holder
  who expects a gate can ask for more than they want, to get a bigger slice. That is the deterrent's limit, not a fault in
  the arithmetic.
- **A queued investor is out of a fund's count (P27).** Under a gate this lasts for as long as they queue.
- **A price is a claim.** `reportHash` proves which report was used, not that the money exists. A maker and a checker who
  collude can approve a wrong price, and whoever dealt in between keeps the difference when it is corrected. The cooldown,
  the guardian's cancel and the published hash make that harder and traceable.
- **A stuck period is a dealing suspension.** A loss, an outage, a pause or short cash can all stop settlement, and then new
  requests wait in the next period. After `maxReportAge` with nothing on the table, the agent can send requests in the
  closed period back through `NavDesk.refundRequest` and `recoverRequest`, one controller at a time. Beyond that a total
  loss is a wind-down, which the contracts do not recover from.
- **Rounding each claim leaves dust.** Each claim on a period's shares rounds down, so at most one share unit per investor per
  period stays in `unclaimedShares`, for good: 3.65m units for 1,000 investors dealing daily for 10 years, under a billionth
  of a basis point of 100m shares at 12 decimals. A controller whose whole request rounds to nothing keeps a claimable
  amount that buys nothing; `maxDeposit` and `maxRedeem` read 0 for it, as a claim of it would revert, and
  `recoverClaimable` clears it.
- **A controller that claims by the other side in tiny parts can use up one side first.** A claim given what is owed
  (`mint`, `withdraw`) rounds what it consumes of what was paid up, so many claims of one unit can bring what was paid to
  zero while something is still owed: with 3 paid and 10 owed, three claims of one unit leave 0 and 7. Only the
  controller can do it, and each such claim costs it more than its share. Nothing is lost: `maxMint` and `maxWithdraw`
  still read the 7 and a claim by that side delivers it, as does `recoverClaimable`. But `claimableDepositRequest`,
  `claimableRedeemRequest`, `maxDeposit` and `maxRedeem` read zero, so `SignedExit.claimFor` and the claims keeper pass
  that controller by.
- **A gated period leaves a few share units nobody owns.** What each controller carries into the next period rounds
  down, so the parts sum to a little less than the next book holds: under one share unit for each controller in the
  period. Those units are burned at the next full fill with the rest of the book, and the cash they are owed stays in the
  vault, claimable by no one. A share unit is a millionth of a raw unit of the asset at par, so this is smaller than the
  dust above.

- **An attester cannot block an address that has no record yet.** `setStatus` needs a record (`CredentialRegistry_NoRecord`),
  so an attester that signed a credential off-chain and wants it dead before the subject registers has two ways: the
  registry's guardian calls `blockSubject`, which works on an address with no record and makes any later registration read
  as blocked; or the attester writes the record itself with `set` and then `setStatus(BLOCKED)`, which shows the subject as
  active in between unless the two are one transaction.
- **A distributor trusts the amounts of a transfer.** `approve` pulls the total from the funder and does not compare its
  balance before and after, so an asset that keeps a fee on transfer would leave a distribution short, and its last
  claims would be paid from another distribution of the same asset or fail. A distribution's asset must move what it is
  asked to move. `sweep` with nothing left moves nothing and emits nothing.
- **A funder the asset will not pay is swept around, by the token's agent.** The distributor is immutable, so a funder that
  a blocklist or a gated asset refuses would leave the remainder there for good. After the expiry the token's
  `AGENT_ROLE` sends it to another account with `recoverSweep`, which marks everything claimed first, as `sweep` does
  (`Distributor.t.sol::Distributor_RecoverSweep`). The agent must not `forcedTransfer` a gated asset out of the
  distributor: the distribution's books would not know, and a later sweep could take another distribution's money.
- **A credential holds no country.** A record has qualification bits, a validity and a standing. A jurisdiction group is a
  bit (`Quals.US_PERSON`, `Quals.EEA`), which a token's `requireAny` and `forbidAny` already read, so an offering restriction
  needs no rule, and the attester publishes only what a policy needs. Whether an address with a credential is still personal
  data is for counsel.
- **A supply cap limits a stolen minter key, and only that.** `SupplyCapRule` judges `MINT`, so the agent's enforcement mint
  (`FORCED`) is exempt, and the timelock can raise the cap. On a token with no cap set it admits no mint. It is on tokens only,
  because it would refuse the mint a vault's `maxDeposit` probes with. Pinned by `SupplyCapRule.t.sol`.
- **What the hand-over check asks of a Safe.** It reads `getThreshold()` and wants at least 2. It does not read who the
  signers are, and a demo profile names every sensitive role as an exception, so a real deployment must state its own.
  A desk-less fund's settler sets any price alone: that is the `full` profile, for tests, and the check refuses it elsewhere
  unless the profile names it. Pinned by `test/nodejs/legos.test.ts`.
- **A distribution's root is a claim.** The contract proves a holder is in a tree two people approved, not that the tree is
  right: a wrong record date or a wrong amount is paid as approved, up to the funded total, and a claim above what is left
  is refused (`Distributor_OverFunding`). A holder who may not receive cannot claim, so the money waits for them until the
  expiry and then returns to the funder. Nothing pays a holder automatically, so a holder who never claims gets nothing.
  `Distributor.t.sol` pins each.
- **What a `Portfolio` trusts.** It sends money only to adapters attested as `ADAPTER` for this portfolio and this asset,
  and each risk's caps bound how much. An adapter's codehash covers its target's address and not the target's behaviour,
  so a bad target can lose what was allocated to it. The council reads the target before attesting, and that review is the
  only control on the target itself. The portfolio gives its vault an unlimited allowance at construction, so whoever can
  upgrade the vault (the timelock) could take the idle money; the delay makes that public. Pinned by
  `Portfolio.t.sol::test_ItStoresItsSettingsAndLetsTheVaultPullTheIdleMoney`.
- **A 4626's portfolio is replaced in one batch: `migrateTo`, then `setPortfolio`.** Nothing forces the batch, so a portfolio
  that has sent its money on gives no price from then on, and the vault holds its price and stops dealing until the plug.
  `setPortfolio` refuses while the old portfolio has an adapter on its list or holds anything, so a position that cannot be
  read, or that its target will not pay out, must be written off first, which leaves the vault exit-only. A replacement keeps the limit's clock, so the next count
  allows what it would have allowed anyway, at the rate the call names. Pinned by
  `Gated4626VaultPortfolio.t.sol::Gated4626VaultPortfolio_Replacement`.
- **A read of nothing stops a 4626, and a fall of more than half closes its deposits.** While the value net of fees reads nothing with `1e6` share
  units or more, `totalAssets()` reads zero, nothing is written down and deposits and withdrawals stop, so a holder
  cannot sell for nothing, nobody buys for nothing, and the value can come back under the limit. A write-off that leaves
  nothing is one too: there is nothing to redeem until money comes back. A low read that is not
  nothing counts at once, and recovers at `maxRate`. A count that finds the value fallen by more than half closes deposits
  for good, as a write-off does, and the views say so before that count, so a glitch nobody counts closes nothing. A read of
  nothing is not counted, so it closes nothing and `exitOnly()` reads false through it. A fall of half or less leaves
  deposits open at that price, and falls with a count between them do not add up: the council reads each target before it
  attests. During a read of nothing a donor can make it a low read, with one unit more than the fees
  owed, which writes the price down: a holder's 1,000 reads as 1, and stays there a year after the target gets its money back
  unless the timelock raises `maxRate`. It needs a target that reads nothing or very little while it is still fresh. The vault
  takes no deposit at that price, because deposits close at that count. A donation of half the counted value or more does
  not close them: in a run, 500 donated and 100,000 deposited took the holder's 1,000 to about 505 once the target had
  recovered, and left the depositor about 495 ahead. New money after a close needs a new vault. Pinned by
  `test_AReadOfNothingIsNotWrittenDownAndDealingStops`, `test_AValueBelowTheFeesOwedIsAlsoAReadOfNothing` and
  `Gated4626VaultPortfolio_LargeFall`.
- **With no shares nothing is anyone's.** A price struck on what is left would sit far above a mark at par, and the next count or period would charge a performance fee on the next investor's principal. So a 4626 counts zero and a desk proposes a value of zero, whatever is reported or sits in the portfolio, the next investor buys at par, and the mark restarts at par. What is left goes to them: on a 4626 under the limit, on a desk in the next price. A desk does not refuse to propose, because a stranger's donation could then stop the period. Fewer share units than one unit of the asset buys at par, `1e6`, count as none on both: between them they own less than that unit, and on a few of them the least value a desk could propose, or a count on a 4626, would price them up to a million times above par and move the mark where no later gain reaches it, so no performance fee would be charged again. That covers the dust a 7540's rounded claims leave once everyone has gone, and a 4626 holder alone leaving one unit. The cost is that a holder who leaves just under `1e6` units on purpose, or mints that many into an empty 4626 for one raw unit, has the next investor pay as little as about half par with the mark at par, so the first doubling pays no performance fee. Shares left behind, `1e6` units or more, are not this case. A count before the entry moves the mark to the price after what it actually charged, so a charge that rounds to nothing moves it to the whole price, and the next investor is not charged a performance fee on what they pay in, to within a few raw units: that costs the fee recipient, and not the investor. A mark never starts below par, because below par a dust share would have the next investor buy above the mark, so a fund plugging a model after a loss pays no performance fee on the way back to par. Pinned by `NavDesk.t.sol::NavDesk_NoShares`, `test_WhenTheLastHolderLeavesDustTheNextInvestorPaysNoFeeOnPrincipal`, `testFuzz_WithNoSharesAnythingLeftStillStrikesAtPar`, `testFuzz_DustSharesDoNotChargeTheNextInvestorOnPrincipal`, `testFuzz_DustSharesAfterALossDoNotChargeTheNextInvestorOnPrincipal`, `test_AFirstPlugBelowParStartsTheMarkAtPar`, `test_WhenAHolderAloneLeavesOneShareUnitTheMarkStaysAtPar`, `testFuzz_DustBelowAMillionUnitsKeepsThePrincipalAndTheFee`, `test_WithDustAReadOfNothingDoesNotStopDeposits` and, on the desk, `test_TheLargestDustCostsTheFeeOnTheFirstDoubling`.
- **A portfolio's caps are checked on allocate and on install.** An exit can leave a risk above its relative cap, a gain
  in a target can take the real position above a cap while its allocation stays put, and lowering a cap leaves what is
  already allocated where it is. Pinned by
  `Portfolio.t.sol::test_ItWorksAboveALoweredCap`. A priced adapter's value counts at install, so a position cannot come
  back from a write-off outside its caps (`test_AddingAPositionBackCannotTakeExposurePastTheCap`). A reported adapter's money
  can be off-chain, so it comes back at zero, and caps cannot see what a custodian still holds: the timelock must set them
  knowing that when it adds one back (`test_AReportedAdapterStartsAtZeroWhateverItHolds`).
- **A priced adapter whose target stops paying can be written off.** `writeOffAdapter` takes a priced adapter while it
  cannot be read, or while what it can return (`liquid()`, the target's `maxWithdraw`) is below what it reads. ERC-4626 has
  `maxWithdraw` read 0 while withdrawals are disabled, so a paused target, or one that blocks the adapter, qualifies while its
  price still reads. A target that keeps answering `maxWithdraw` with what it will not pay leaves the adapter on the list,
  and the vault's portfolio cannot be replaced, until it pays; the council reads each target before attesting its adapter.
  The write-off is the timelock's and leaves the vault exit-only for good. Pinned by
  `test_AnAdapterOverATargetThatStopsPayingCanBeWrittenOff` and `test_APricedAdapterThatCannotPayWhatItIsWorthCanBeWrittenOff`.
- **A donation can delay an adapter's removal.** `removeAdapter` needs a reported adapter empty to the unit, so one unit
  sent to it before a scheduled timelock call runs makes that call revert, and with it a `migrateTo` in the same batch;
  the allocator brings the unit back and the call is scheduled again. The timelock announces the call with
  `CallScheduled` for its whole delay, so the window is the delay on any network, `paris`'s included.
- **A pause stops money going out of a portfolio, not coming back.** While the vault is paused `Portfolio.allocate` and
  `GuardedAccount.execute` revert, and `deallocate` still works, for the guardian too. So a permission that pulls money back
  through `execute`, such as a target's `redeem`, waits for the unpause; no deployment profile grants one. Money a custodian
  holds comes back off-chain. Pinned by `Portfolio.t.sol::PortfolioUnit_WhileThePauseHolds` and
  `GuardedAccount.t.sol::test_WhileTheVaultIsPaused_ItRefusesAndNothingMoves`.
- **`ProxyDeployer` and `Fund` transfer ownership in one step.** A two-step transfer would make the timelock schedule an
  accept for every fund, which puts its delay into a launch. The post-deploy check pins each owner, and a mistaken
  `ProxyDeployer` transfer costs a new deployer, not money.
- **`IntentExecutor.executeBatch` names the failing index only for a failure it can catch.** A token that returns malformed
  data reverts the whole batch with no index. Batches are atomic, so nothing moves.
- **A feeder class stops dealing when its master does, and not when its master is exit-only.** `Gated4626Adapter.fresh()`
  is false while its target is paused, while the target's portfolio gives no fresh price, and while the target reads nothing
  with `1e6` share units or more; a read that fails counts as "does not deal". It is not false for an exit-only
  target, which would stop the class's redemptions too, so whoever writes off an adapter on a master closes deposits on its
  classes by policy: the timelock sets each class's `CredentialRule` policy to admit no receiver. The third condition
  copies the vault's own rule, so an upgrade that changes when a `Gated4626Vault` stops dealing needs a new adapter. The
  post-deploy check requires the master to admit both the class's adapter and its portfolio as holders. A master that
  closes itself on a fall of more than half needs no timelock for a class that is wholly invested in it: the class's own
  value has fallen as far, and a vault reads as closed as soon as a count would find that
  (`MasterFeeder.t.sol::test_AFallThatClosesTheMasterClosesBothClasses`). A class that keeps part of its money idle falls by
  less, and with a fall of half or less it stays open, as any vault does; so does a class whose master wrote off a small
  position (`test_ASmallWriteOffClosesTheMasterAndNotItsClasses`). Those are the cases the timelock closes by policy.
- **A fund's count is of holders of record, and a lien vault is one.** A fund exempts the `LienVault`, so a holder that
  pledges its whole position leaves the count while it still owns the position, another investor can take the slot, and
  the release is then refused with `MAX_HOLDERS` until a slot is free. The reconciler reports each fund's owners behind the
  vault, counted by investor as the fund counts. Whether that meets a statutory cap is for counsel (§8).
- **Enforcement on pledged tokens goes through `LienVault.recover`.** The vault's balance of a token is every pledgor's
  together, so a `forcedTransfer` straight out of it names no lien and leaves liens the balance no longer covers; the vault
  cannot stop the token's agent. `recover` takes one whole lien to an account the token's policy admits. The reconciler
  reports a token of which the vault holds less than its liens book. `recover` is a plain transfer, as every movement out
  of the vault is, because the vault holds no role on any token. So it does not run while the token is paused: enforcement
  on a pledged token during a pause needs the unpause first, through the timelock. And it is refused to an account the
  fund would count as a new investor while the fund is full; a recovery account that already holds a class, or that the
  fund exempts, is not. Pinned by `LienVault.t.sol::test_NothingLeavesWhileTheTokenIsPaused`.
- **A 4626's `maxRedeem` and `maxWithdraw` do not know a lien held by a `LienAgent`.** On a vault whose shares list
  `EncumbranceRule`, a pledgor's `maxRedeem` and `maxWithdraw` count pledged shares, and a redemption of them reverts with
  `ENCUMBERED`, as a redemption below a minimum position does. With the escrow (`LienVault`) the pledged shares are not
  in the pledgor's balance, so the figures are exact.
- **A `LienAgent` is not for a token with a minimum position or with `ExecutedOnlyRule`.** Beside `MinPositionRule` a
  pledgor can move its free tokens down to one unit, so that a seizure of the whole lien would leave it below the minimum
  and is refused: the lender can take the lien only down to the minimum, until the agent acts. Beside `ExecutedOnlyRule`
  every seizure is refused, as a seizure is judged as a plain transfer. The post-deploy check refuses a token whose
  rule list holds `EncumbranceRule` with either (`governance.test.ts`). A token that needs both a minimum and liens uses
  the `LienVault`, which judges the holder's remainder at the pledge.
- **A frozen amount and a lien never overlap.** A holder pledges at most its balance less what it has pledged and what is
  frozen, and `EncumbranceRule` keeps its balance at or above both together for every kind, FORCED included. So a holder
  cannot leave a lender a lien on frozen tokens, cannot pledge frozen tokens to stand in the burner's way, and an
  enforcement move of free tokens, which the base takes before frozen ones, cannot leave the freeze over pledged tokens:
  the agent lowers the freeze first, or cancels the lien (`test_AnEnforcementMoveCannotSlideAFreezeOntoPledgedTokens`). A
  freeze the agent sets later over pledged tokens stops a seizure of that lien until it is lowered: the agent's decision
  (`LienAgent.t.sol::test_AFreezeOverPledgedTokensStopsTheSeizureUntilLowered`). A move of nothing is not judged.
- **A burner cannot burn frozen tokens from a pledgor until the agent acts.** `burn` takes free tokens before frozen
  ones, as the base specifies, and `EncumbranceRule` keeps a balance above the pledged and frozen amounts together, so a
  holder with a freeze that pledges its free tokens stops the burner. The agent first stops the holder sending, with an
  address freeze, a credential block or the pause, since a frozen amount alone does not stop a new pledge (`pledge` asks
  `canSend`), then cancels the lien, as it already must before any enforcement takes pledged tokens
  (`test_AnEnforcementMoveCannotSlideAFreezeOntoPledgedTokens`,
  `test_AHolderTheAgentFrozeCannotPledgeAgainBetweenTheCancelAndTheForcedTransfer`).
- **The lien vault has no sweep.** Tokens that reach it outside a pledge, a transfer by mistake or a distribution credited
  to the vault as the holder of record, stay there: no function pays out the balance above the liens. A distribution's
  list must credit pledgors from the liens. A sweep would add a function to `ILienVault`, which stays frozen.
- **A pledge is a plain transfer.** A holder inside its lockup cannot pledge, a token that lists `ExecutedOnlyRule` cannot
  be pledged at all, a `Gated1155` series cannot be pledged, and a distribution's list, built off-chain from balances,
  must credit pledgors from the liens (`lienCount()`, `lienOf`): nothing in the repository builds that list.
- **A queued redemption is walked one period at a time, and nothing bounds the walk but time.** A settlement that takes
  part of a period's redemptions carries the rest, and a controller's request is rolled through every such period when
  that controller next acts, about 6,000 gas for each. Nothing stores the progress in between, and no one else can roll
  it. A 30m-gas block is reached after about 5,000 gated periods in a row for one controller that never acts, over
  thirteen years of daily dealing; a chain with no gas price has a higher limit. The agent's `rejectRedeemRequest` and
  `recoverRedeemRequest` make the same walk. An operator that gates for years should have long-queued controllers act,
  or reject and re-file their requests. A checkpoint anyone could call would need a new function on `IGated7540Vault`,
  which stays frozen (owner decision, 2026-11-23).
- **`pricedValue()` can read low and can revert.** An adapter that cannot be read counts as zero, so a reader must check
  `priceFresh()` as well. In the middle of a move the money is in neither place or in both, so `pricedValue()` reverts
  then, which stops anything pricing against a half-finished transfer. Pinned by
  `Portfolio.t.sol::test_NothingCanReadThePriceDuringAnAllocation` and `test_NothingCanReadThePriceDuringADeallocation`.

## 4. Static-analysis suppressions

Slither 0.11.5 runs as a CI gate with 0 findings, on the contracts that ship: `npm run slither` leaves tests and mocks out of the build. Project-wide exclusions (`slither.config.json`):

| Detector | Reason |
|---|---|
| `naming-convention` | Wonderland style uses `_camelCase` for parameters and internals |
| `assembly` | ERC-7201 storage accessors, three bounded static calls that copy a fixed number of words and decode nothing (`PolicyGatedCoreUpgradeable` `_ask`, one word, every policy check; `ERC4626Adapter` `_ask`, one word; `Gated4626Management` `_hasAdapters`, two), scratch-space leaf hashing (`Distributor._leafHash`), and temporary memory reuse around `abi.encode` (`OrderSettlement.orderHash`) |
| `timestamp` | Intent deadlines and `validAfter`, lockups and settlement windows are time-based by specification |
| `calls-loop` | The hook calls at most 16 attested rules, the fund at most 32 classes and the portfolio its attested adapters; a batch (`IntentExecutor.executeBatch`, `GuardedAccount.execute`) is the caller's own and atomic |

Inline suppressions (each carries its reason on the line above, in the source):

| Location | Detector | Reason |
|---|---|---|
| `PolicyGatedERC20Upgradeable` `forcedTransfer` | `reentrancy-events` | Event after `afterTransfer`; re-entry is blocked by `_move`'s guard and the hook is attested |
| `IntentSettledUpgradeable` `executeTransfer` | `reentrancy-events` | Same as above |
| `PolicyGatedERC20Upgradeable` `canTransferWithReason`, `canTransfer`; `PolicyGatedCoreUpgradeable` `_accountAllowed` | `incorrect-equality` | Compares a reason code with a constant, not a balance |
| `Gated4626Management.collectFees` | `incorrect-equality` | Returns early when there is nothing to pay; money sent to make the amount non-zero only has the fees paid from it |
| `Distributor` `sweep`, `recoverSweep` | `incorrect-equality` | Returns early when nothing is left; the amount is the distribution's own total less its own claims, which no transfer to the contract changes |
| `Gated721` `forcedTransfer` | `reentrancy-events` | Same as the base's `forcedTransfer` |
| `Gated721` `canTransfer`, `canTransferWithReason`, `_move` | `incorrect-equality` | Compares a reason code, or a movement kind, with a constant, not a balance |
| `Gated1155` `forcedTransfer` | `reentrancy-events` | Same as the base's `forcedTransfer` |
| `Gated1155` `canTransfer`, `canTransferWithReason` | `incorrect-equality` | Compares a reason code with a constant, not a balance |
| `FundHoldersRule` `after_`, `_senderLeavesFund`, `onInstall` | `incorrect-equality` | Same definition of a holder, for a class balance; in `onInstall` a supply compared with zero, because an empty class has no investor to count |
| `FundHoldersRule` `_senderLeavesFund`, `_classReason` | `unused-return` | Only the fields the call needs are read from `admission`; `_senderLeavesFund` needs the sender's classes and exemption, since the rest was read for the receiver, and `_classReason` needs the class number and the installed rule |
| `CredentialRegistry` `profileOf`, `isVerified` | `incorrect-equality` | Compares an enum standing with a constant, not a balance. The lapse itself is a strict `>` on the time, so a record reads `ACTIVE` through its last second |
| `CredentialRule` `_sendReason` | `unused-return` | Only the standing decides for a sender |
| `Fund` `positionsOf` | `uninitialized-local` | The class count and the entries written start at zero by design |
| `Fund` `_joinKey`, `_leaveKey` | `incorrect-equality` | Compares a count of accounts with zero, not a balance |
| `EncumbranceRule` `check` | `incorrect-equality` | Compares a holder's pledged total with zero, to skip a sender with no lien. The total is the lien agent's own books, which no transfer changes |
| `HolderRestrictionRule` `setLockup` | `uninitialized-local` | The stored unlock time starts at zero, the value of a cleared lockup |
| `Gated7540Settlement` `settlePeriod`, `_strike`, `_net` | `reentrancy-no-eth`, `boolean-cst`, `arbitrary-send-erc20` | The book is written before the burn and `_net` writes no state: what Slither reads as a write is the storage pointer. A boolean mapping key is not a misused constant. The settler names the cash account, and only one that approved the vault can be pulled from; the role belongs to a `NavDesk`, and `SETTLER_ROLE` is timelock-granted |
| `Distributor.approve` | `arbitrary-send-erc20` | It pulls from the funder a maker named and a different checker approved, and only an account that approved this contract can be pulled from |
| `NavDesk` | `incorrect-equality`, `unused-return`, `uninitialized-local` | Zero means nothing on the table, nothing accepted, no mark yet or a period struck with no shares, not a balance, and a plug compares the block with the adoption's. The unclaimed shares say nothing about whether a period is stuck, and the supply nothing about which period is closed. Of a period's book, the limit wants only what its deposits paid. A proposal is filled in a field at a time |
| `ERC4626CallValidator` | `unused-state` | Slither does not see a constant used as a slice's bound |
| `SignedEntry` | `arbitrary-send-erc20`, `arbitrary-send-erc20-permit`, `reentrancy-events`, `unused-return` | The investor signed the entry naming these assets, checked first. What it bought is known only after the vault's call, and the nonce was spent before it. A 7540 request returns the aggregated id, 0, which says nothing |
| `SignedExit` | `reentrancy-events`, `calls-loop`, `unused-return` | What an exit or a claim delivered is known only after the vault's call, so its event follows it; an exit's nonce is spent before any call and a claim keeps no state. `claimFor` calls the vault for each controller on purpose, and a hostile vault gains nothing: the contract holds nothing. `requestRedeem` returns the aggregated request id, 0 |
| `GuardedAccount` `execute` | `unused-return`, `reentrancy-events` | A permission is a timelock decision and the validator has judged the parameters, so what the call returns is not needed. Each call's event comes before that call, so in a batch it follows the earlier calls, which is the order they were made in |
| `Gated4626Management` `collectFees`, `Gated4626Vault` `_withdraw` | `arbitrary-send-erc20` | The portfolio gave this vault an allowance at construction, for this; the recipient is the one the attested model names |
| `Gated7540Vault` `_toSettlement`, `Gated4626Vault` `_toManagement`, `_writeOffLostFees` | `unused-return` | The functions handed to the second contract return nothing, and the target is the implementation's own immutable |
| `SettlementWindowRule` | `weak-prng` | Calendar arithmetic on the timestamp, not randomness |
| `ComplianceHook` `onInstall`, `setRules` | `reentrancy-no-eth`, `reentrancy-benign`, `reentrancy-events` | The list from the installation's data is stored after every rule has been told, on purpose: a rule may ask the previous policy for the list it held, and that policy can be this hook. A rule is attested and cannot re-enter: `onInstall` accepts only the token, which holds its reentrancy guard throughout, and `setRules`, which tells the rules it adds in the same order, only the token or its admin (`test_WhenTheSameHookIsInstalledWithANewList_TheRulesAreToldBeforeTheListIsStored`) |
| `Portfolio` `_allocate`, `_deallocate` | `reentrancy-benign`, `reentrancy-events`, `reentrancy-balance` | The guard is held, the adapter is attested, and what the move changed can only be measured after the call: the balance read before it is the point of the comparison. A reentrant target is refused (`test_AReentrantTargetCannotAllocateAgainMidCall`) |
| `Portfolio` `allocate`, `_deallocate`, `removeAdapter` | `incorrect-equality`, `uninitialized-local` | A zero test on a caller's argument, and the definition of an empty adapter. A donation only delays a removal until the allocator brings it back. In `_deallocate` the value before the move is read only for a priced adapter, and used only for one |
| `ERC4626Adapter` `deallocate` | `incorrect-equality` | Whether the portfolio asks for the whole value as the target reads it, which is then taken by redeeming every share; anything else is a part |
| `Portfolio` `_takeOff`, `ERC4626Adapter` `allocate`, `deallocate` | `unused-return` | The list removal is false only if the adapter was not there, which the caller has checked; the portfolio measures what a target move changed |
| `Gated7540Vault` | `missing-inheritance` | `IERC7575` re-declares inherited ERC-4626 functions; conformance pinned by ERC-165 id `0x2f0a18c5` |
| `Gated7540Vault` `requestDeposit` | `arbitrary-send-erc20` | `owner` is the caller or an approved operator. Fuzzed: a non-operator with a victim owner reverts and moves nothing. Removing the guard fails 2 tests |
| `ProxyDeployer` `deploy` | `unused-return`, `reentrancy-events` | `initialize` returns nothing; success is checked by the post-init assertions. The event after it names a proxy this owner-only call created and initialised, so nothing in it is stale |
| `DvPExecutor` `canExecuteDvPGated`, `canExecuteDvP3009` | `unused-return` | The token's `ok` is `reason == TRANSFER_OK`, so the reason carries it |
| `OrderSettlement` `_settle`, `_move` | `reentrancy-events`, `reentrancy-balance`, `low-level-calls`, `arbitrary-send-erc20` | `OrderFilled` follows the two legs: the entry point is guarded and what was filled is recorded before either token is called. The receiver's balance is read before and after its leg on purpose, to see what it received. The ERC-20 leg is a low-level `transferFrom` so that the token's own error can be reported with the fill's index and a token that returns nothing is accepted; the maker signed the order naming that token and amount, which is checked first |

Aderyn 0.6.8 (Cyfrin) was a second CI gate from 2026-10-17 to 2026-11-14, when it was removed: Aderyn was retired
upstream on 2026-11-13 and its release binaries were deleted, so the pinned binary can no longer be fetched. Its last
run, with a binary installed before the retirement, had 0 findings. Nothing checks the tables
below any longer; they record what was accepted while the gate ran, and the inline `aderyn-ignore` comments and
`aderyn.toml` are kept as that record. A row names functions as they were then: `CredentialRule._checkSender` is now `_sendReason`. Slither is the static-analysis gate. First run: 5 high and 13 low
detector types. One real fix: `ProxyDeployer`'s constructor parameter shadowed `Ownable._owner` and was renamed. Every
other finding is acknowledged below. Where a finding is a real property rather than a false positive, a test pins it.

Project-wide exclusions (`aderyn.toml`):

| Detector | Reason |
|---|---|
| `centralization-risk` | Privileged roles are the product; each is held by the timelock, guardian, council or issuer |
| `push-zero-opcode` | `evmVersion` is pinned to paris, so the compiler emits no PUSH0; the detector reads the pragma |
| `unspecific-solidity-pragma` | Brief rule 9 mandates `^0.8.28`; the exact compiler is pinned in config |
| `uninitialized-local-variable` | `for (uint256 _i; ...)` loop counters and zero-start bitmasks |
| `unused-import` | solhint already flags unused imports; Aderyn misses imports used only by `@inheritdoc` |

Inline acknowledgements (reason on the line above each `aderyn-ignore`):

| Detector | Where | Verdict | Evidence |
|---|---|---|---|
| `contract-locks-ether` (high) | `GatedToken`, `IntentToken`, `Gated721`, `Gated4626Vault`, `Gated4626Management`, `Gated7540Vault`, `Gated7540Settlement`, `TokenProxy` | False positive: no path accepts ETH. A second contract (`Gated7540Settlement`, `Gated4626Management`) is reached through its vault by delegatecall, from non-payable functions, and called directly its one payable function, the inherited `upgradeToAndCall`, reverts (`onlyProxy`). There is no `receive` or payable function, `upgradeToAndCall` with empty data rejects value (`ERC1967NonPayable`), and with data the value is delegated into a non-payable function | `GatedTokenIntegrationTest::test_WhenEtherIsSent_ItReverts`, `IntentTokenIntegration_Ether`, `Gated4626VaultUnit_Ether`, `Gated7540VaultUnit_Ether`, `Gated721Unit_Initialize::test_WhenEtherIsSent_ItReverts`, `Gated7540SettlementUnit_DirectCalls::test_WhenUpgradedDirectly_ItReverts` |
| `reentrancy-state-change` (high) | `HolderRestrictionRule`, `MinPositionRule`, `SettlementWindowRule`, `CredentialRule.setPolicy` and `_checkSender`, `Fund.registerClass`, `Fund.setRule`, `Portfolio.writeOffAdapter` | False positive: the token, the hook, the fund or the registry is called through view interfaces, which compile to STATICCALL, so nothing it does can change any state | `*Unit_TokenCallsAreStatic` for the rules, `FundHoldersRuleUnit_TokenAndFundCallsAreStatic` and `FundUnit_CallsAreStatic` for the fund layer, `test_AnAdapterThatWritesDuringARead_MakesTheCallRevert` for the portfolio: a callee whose reads write makes the entry point revert, while a quiet callee succeeds (control) |
| `arbitrary-transfer-from` (high) | `Gated7540Vault.requestDeposit` | Same as Slither's `arbitrary-send-erc20` (§4 above) | Fuzzed victim-owner test; removing the guard fails 2 tests |
| `arbitrary-transfer-from` (high) | `Distributor.approve` | Same as Slither's `arbitrary-send-erc20` (§4 above) | `Distributor.t.sol::test_ItPullsTheFundingAndEmits`, `test_TheMakerCannotApproveItsOwn` |
| `arbitrary-transfer-from` (high) | `SignedEntry`, `Gated4626Management.collectFees`, `Gated4626Vault._withdraw`, `Gated7540Settlement._net` | Same as Slither's `arbitrary-send-erc20` (§4 above) | As for Slither |
| `abi-encode-packed-hash-collision` (high) | `ProxyDeployer._initCodeHash` | False positive: only the second operand varies; the first is fixed creation code | Fuzzed `predict` formula test; off-chain CREATE2 test |
| `storage-array-memory-edit` (high) | `SettlementWindowRule.check`, `isOpen` | False positive: a read-only copy of a storage struct into memory | Window tests |
| `reentrancy-state-change` | `Gated7540Vault.initialize` (the asset's `decimals()`), `NavDesk.adopt` (the old desk's views), `NavDesk.setFeeModel`, `Distributor.claim`, `SupplyCapRule.setSupplyCap`, the `GuardedAccount` constructor and `setPermission` | View interfaces, compiled to STATICCALL | |
| `reentrancy-state-change` | `Gated4626Management` `setPortfolio`, `setFeeModel`, `collectFees` | View interfaces on attested components, compiled to STATICCALL | |
| `require-revert-in-loop` | `Gated7540Common._request` | The walk is one controller's own request, so a revert in it could only fail that controller's own call | `testFuzz_TheVaultCanPayEveryClaimAfterAGate` |
| `require-revert-in-loop` | `GuardedAccount.execute` | All or nothing, by design: a batch that moves money must not half-run | `test_AllOrNothing` |
| `unsafe-erc20-operation` | `ERC20CallValidator.validate` | It only reads the selectors and moves no tokens | |
| `unsafe-casting` | `Gated7540Vault._claim` | Neither part exceeds what the request holds, each being a share of it at most | `testFuzz_TheSumOfClaimsNeverExceedsTheBookAndFallsShortByAtMostOneUnitEach` |
| `state-no-address-check` | `NavDesk._setSettings` | Zero is a choice for both: no portfolio, or a portfolio to be plugged | `test_WithNoCashAccount_ItReverts` |
| `unsafe-oz-erc721-mint` | `Gated721.mint` | By design: issuance calls no receiver, so nothing runs between the mint and the URI being set. Transfers keep `safeTransferFrom` | `test_WhenTheMinterMints_TheHookSeesAMintOfOneAndTheTokenHasItsUri` |
| `unused-state-variable` | `GatedToken`, `IntentToken`, `Gated721`, `Gated4626Common` and `Gated7540Common` ERC-7201 locations | False positive: read in assembly | `GatedTokenIntegrationTest::test_TheErc7201LocationHoldsTheDecimals`, `IntentTokenIntegration_Decimals::test_TheErc7201LocationHoldsTheDecimals`, `Gated4626VaultPortfolio_Storage::test_TheErc7201LocationHoldsThePortfolio`, `Gated7540VaultUnit_Storage` and `Gated721Unit_Initialize::test_TheErc7201LocationHoldsTheFreezes`: the formula equals the constant and the slot holds the decimals, the portfolio, the asset, or a freeze |
| `unchecked-return` | `EnumerableSet.remove` in `Portfolio`; `deposit` and `withdraw` in `ERC4626Adapter`; `_grantRole` in constructors and initialisers (`CredentialRegistry` included), and `_revokeRole` in the `revokeRole` overrides of the core, `GovernanceTimelock`, both executors and `CredentialRegistry` (it returns false only if the role was not held, and either way the account ends up without it); `Address.functionCall` in `ProxyDeployer` and in `GuardedAccount.execute`; `Address.functionDelegateCall` in `Gated7540Vault._toSettlement` and `Gated4626Vault._toManagement`; `requestDeposit` in `SignedEntry._deal` (the aggregated id, 0); `_executeLeg` in `DvPExecutor`; in `Gated721`, `_requireOwned` in `setTokenURI` (called for its revert) and the previous owner `super._update` returns in `_move` (already read by the caller) | `_grantRole` returns false only if the role is already held; `initialize` returns nothing; the cash leg's digest is not needed and the securities leg's digest was read before the call | Role, deploy and DvP tests |
| `delegate-call-unchecked-address` (high) | The functions each vault hands to its second contract: six on `Gated7540Vault`, four on `Gated4626Vault` | False positive: the target is `SETTLEMENT_LOGIC` or `MANAGEMENT_LOGIC`, an immutable the implementation's own constructor creates, so no caller chooses it | `Gated7540SettlementUnit_Wiring`, `Gated4626ManagementUnit_Wiring` |
| `costly-loop`, `require-revert-in-loop` | `ComplianceHook.onInstall`, `_tellAdded`, `_store` and `_validate`, `IntentExecutor.executeBatch`, `Portfolio._addAllocation`, `_subtractAllocation` | By design: at most 16 rules, and invalid rules must fail closed; batches are atomic; an adapter names only a few risks, and a move past any cap fails whole | Hook, batch and portfolio tests |
| `literal-instead-of-constant` | `SettlementWindowRule` calendar arithmetic | Calendar constants | Window tests |
| `empty-block`, `modifier-used-only-once` | `BaseRule.after_` and `onInstall`, `__IntentSettled_init`, `Fund.onlyRule`, the two empty `catch` blocks of `Fund._listsInstalledRule` | By design; in the fund views a token or a hook that fails is a broken class, and the answer is `false` | `FundUnit_ClassIntegrity` |
| `unsafe-casting` | `ComplianceHook._store`, `HolderRestrictionRule.setLockup`, `Portfolio._addAllocation`, `_subtractAllocation` | Each narrowing follows an explicit bound: at most 16 rules and a 16-bit mask; a range check against 64 bits; an allocation at most the 120-bit cap | Hook tests; `HolderRestrictionRuleUnit_SetLockup`; `testFuzz_ARiskAlwaysEqualsTheSumOfItsAdapters` |
| `unused-error` | `IERC7943Fungible`, `IERC7943NonFungible` | The standard's `ERC7943CannotSend`, `ERC7943CannotReceive` and `ERC7943CannotTransfer` are part of the interface the token inherits; the token reverts with `ERC8473PolicyRejected` and `ERC7943InsufficientUnfrozenBalance` instead | n/a |

solhint (Wonderland config, `--max-warnings 0`):
- `style-guide-casing` is disabled on getters of `UPPER_SNAKE` constants and immutables and on OZ-style `__X_init`
  functions;
- `no-unused-vars` is disabled on imports used only by `@inheritdoc`;
- `private-vars-leading-underscore` is disabled in `Errors.sol` and `Quals.sol`, whose public constants are read as
  `Reasons.X` and `Quals.X`.

### The linter forge runs on a build

forge lints on every `forge build`. It is not a gate: Slither is. `foundry.toml` leaves the tests and mocks out (`test/`), and leaves out each rule below, because every finding it gave in the shipped contracts was read and none is a defect here. Every other rule stays on, so a build that prints a finding is showing something new.

| Rule | Why its findings here are not defects |
|---|---|
| `uninitialized-local` | Loop counters and accumulators that start at zero on purpose |
| `boolean-cst` | A function returning `true` or `false` inside a tuple |
| `block-timestamp` | Deadlines, `validAfter`, expiries, lockups and credential validity are time-based by specification |
| `calls-loop`, `require-revert-in-loop`, `costly-loop` | Bounded loops (16 rules, 32 classes, the adapter list), and batches that are all or nothing by design |
| `reentrancy-events` | Events after calls made under the token's or the contract's reentrancy guard, or after a view call |
| `unsafe-typecast` | Each is bounded where it is made: a timestamp into 64 bits, an attester id below 64, a checked amount, a selector |
| `unused-return` | Partial reads of a tuple, and the adapter's `deposit` and `withdraw`, whose effect the portfolio measures itself |
| `arbitrary-send-erc20` | The six pulls from a named account that approved the contract: a funder, a cash account, an investor by signature, a portfolio |
| `missing-events-access-control` | Wrong five times out of five: each write is followed by its event |
| `incorrect-strict-equality` | `Portfolio.removeAdapter` asks whether a reported adapter is empty |
| `encode-packed-collision` | The CREATE2 hash of a creation code and its encoded arguments |
| `unsafe-oz-erc721-mint` | `Gated721.mint` is a plain mint on purpose: issuance makes no receiver callback |
| `missing-inheritance` | `Gated7540Vault` and ERC-7575, a recorded decision; the other three share one function name with `IGovernanceTimelock` by chance |
| `low-level-calls`, `inline-assembly` | The bounded static calls, ERC-7201 storage accessors, scratch-space leaf hashing and temporary memory reuse, as for Slither's `assembly` |
| `literal-instead-of-constant`, `unwrapped-modifier-logic`, `asm-keccak256`, `mixed-case-function` | Style and gas notes; the last is OpenZeppelin's `__X_init` naming |

One rule is kept on and answered in the source instead: `reentrancy-no-eth` flags `_status`, the storage reentrancy guard's own variable, where the guard is held across a call: in `Portfolio`'s `allocate` and `deallocate` and in `DvPExecutor`'s two entry points. Four `forge-lint` comments give that reason, in `Portfolio._allocate` and `_deallocate` and in `DvPExecutor.executeDvP3009` and `_executeLeg`.

The compiler itself gives the shipped contracts no warning. Its warnings are in tests: functions that could be `view`, and shadowed names.

### Mythril, run once by hand

Mythril 0.24.8, the last release (March 2024), analysed the runtime bytecode of the 37 deployable contracts of this line on 2026-11-26, two transactions deep, four minutes a contract. It is not a gate and not in CI: it has no way to accept a finding, so every run would be read again from the start.

It raised 161 findings on 28 contracts. Each was mapped from its program counter to a source line through the compiler's source map and read. None is a defect:

| Kind (SWC) | Count | Where they point | Why not a defect |
|---|---|---|---|
| Integer arithmetic (101), rated high | 55 | 41 in code the compiler generates to decode calldata, return data and strings; 3 in OpenZeppelin: two steps of `Math.mulDiv`, and `ReentrancyGuard`'s `_status == ENTERED`; 11 on lines of ours: 8 where an external call's answer is decoded (`LienVault.sol:135`, `SignedExit.sol:60`, `:67` and `:70`), 1 at an `abi.decode` (`FundHoldersRule.sol:51`) and 2 at an `==` (`CredentialRule.sol:142`, `IntentSettledUpgradeable.sol:90`) | No arithmetic written in these contracts is flagged, and Solidity 0.8 checks it. The tool reads as able to wrap the decoder's offset additions, `mulDiv`'s 512-bit steps, and the subtraction the compiler uses to compare two values for equality |
| Requirement violation (123), rated medium | 84 | 42 at the function dispatcher, shown as the contract's first line; 38 in the checks the compiler generates on calldata (`ComplianceHook`, `Gated4626Vault`, `GatedToken`); 3 at a custom-error revert (`ComplianceHook_OnlyToken`, `Gated4626Vault_NoPortfolio`, `NavDesk_PeriodNotOver`); 1 at the call `NavDesk.closePeriod` makes to its vault | It says a call can revert, which is how a refusal works |
| State access after an external call (107), rated medium | 1 | `LienVault.pledge`: the write is the reentrancy guard's own unlock, at the end of the call | `pledge` writes the lien and both sums before it calls the token. After the call it only checks what it received, and the guard is held throughout |
| Call to an address the caller names (107), several calls in one transaction (113), rated low | 6 | Three of each: `LienVault.pledge`, which pulls the token it is given, and `SignedExit.claimFor`, which claims on the vault it is given | `pledge` holds a reentrancy guard and checks what it received. `SignedExit` holds no money and no role, and each claim is in a `try`: a vault it is pointed at can only make it deliver a controller's own claim to that controller |
| Block time (116), rated low | 15 | 6 at the `permit` deadline in OpenZeppelin's `ERC20PermitUpgradeable`; 4 at the deadline and `validAfter` of `SignedEntry` and `SignedExit`; 3 at the lockups of `HolderRestrictionRule`; 1 at the desk's period in `NavDesk.closePeriod`; 1 in `SettlementWindowRule`'s window | By specification |

The tool reads bytecode with no knowledge of the invariants, so it cannot see, for one, that a balance never exceeds the supply. The raw output is not kept in the repository. Before an outside audit it is run again and only what is new is read.

## 5. Mutation-testing results

Each row is a bug deliberately planted, the tests that caught it, then the file restored from git. Rows before 2026-10-30 name `Components` and `Activate`, now `Core`, `CoreHandover` and `Product`. A row names functions as they were when it was recorded: `_claimMint` and `_claimDeposit` are now `_claimShares` and `_claimCash`, and `fulfillRedeem` gave way to `settlePeriod`. Counts are the failing tests in the run that recorded the row. The shared hook's own authority (who may call `setRules`, the per-token keying, `afterTransfer` from the token only) is pinned by unit and integration tests, not by a planted-bug row.

| Area | Planted bug | Caught by |
|---|---|---|
| Halmos (proxied `IntentToken`) | nonce not consumed; cancel not recorded; frozen check skipped; burn not releasing frozen | the matching symbolic property, each |
| Executor | batch made best-effort | 3 tests |
| `IntentExecutor` refusal of a stated consideration (2026-10-23) | `execute` never refuses; the check ignores the amount, or the token, or needs both; `executeBatch` never refuses, or names the wrong position; `execute` refuses only after calling the token | 2 to 7 tests each |
| `DvPExecutor` (2026-10-23) | pause, role or reentrancy guard dropped on either entry point; each of the seven mirror conditions dropped; the two legs swapped; each of the five authorization conditions dropped, and the bare-hash nonce; the executor's or the seller's cash check dropped, and the seller's balance read before the pull; the securities leg never run; the seller never paid; the pre-flight legs swapped, either window edge moved, the pause ignored | 1 to 18 tests each. Halmos catches the dropped mirror conditions, the dropped securities leg, the dropped nonce, payer, value and token conditions, and the dropped executor cash check. Two weaknesses in the first tests showed up and were fixed: a reentrancy test that passed with the guard removed (`vm.expectRevert` does not compare the data of a low-level call), and a gated-path guard with no test |
| DvP deployment (2026-10-23) | `Activate` skips the DvP executor's EXECUTOR_ROLE on the intent token, its OPERATOR_ROLE or its RECOVERY_ROLE, or its hand-over; grants the operator key EXECUTOR_ROLE on the intent token; gives the DvP operator role to the minter | the post-deploy check, which pins the DvP executor's roles and the set of EXECUTOR_ROLE holders (the deployment tests fail). Dropping the check of stray EXECUTOR_ROLE holders is caught by the governance test that grants one |
| Intent revision (2026-10-23) | consideration check dropped, or applied to the amount only, or to the token only; executor comparison dropped; `validAfter` check dropped, or made exclusive; signature dropped from `canExecute`; executor check moved before the nonce check; a field left out of the hash | 2 to 7 tests each. Dropping the consideration check or the executor comparison is also caught by the matching Halmos property (`check_considerationWithoutExecutorNeverExecutes`, `check_intentNamingAnotherExecutorNeverExecutes`). The order mutant first survived and `test_WhenTheNonceIsUsedAndTheExecutorIsWrong_NonceUsedWins` was added |
| `PolicyGatedERC20Upgradeable._releaseFrozen` | `>` weakened to `>=`, so a frozen amount that already fits is rewritten and `Frozen` emitted | survived the whole suite; `test_WhenTheFrozenAmountStillFits_ItIsLeftAlone` was added and now catches it |
| `Gated4626Vault` | `maxRedeem` ignores frozen; `maxWithdraw` rounds up; `decimalsOffset` = 0 | 3 tests; rounding test; inflation test (victim-loss bound) |
| `Gated7540Vault` | withdraw shares rounded down; mint assets rounded down; reject keeps pending; recovery keeps pending; operator guard removed | 1+ tests each; invariant `escrow == Σ pending` |
| Phase 6 (TS) | executor hand-over skipped; `canExecute` skips the hook; NAV price rounds up; deadline exclusive | 46 / 8 / 1 / 1 failing |
| `ProxyDeployer` | no hook-binding check; no salt check | unit test + Ignition tamper test; unit test |
| `ProxyDeployer` implementation check (2026-10-27, finding 1 of the 2026-10-26 review) | the check removed; the check moved after CREATE2; the wrong kind asked (`HOOK`); the check moved before the salt check; the constructor not storing its registry; the zero-registry check removed; the token-registry check removed; `Components` passing the timelock as the registry | 8 of 8. The seven contract bugs fail 7, 1, 5, 1, 25, 1 and 1 of the 30 `ProxyDeployer.t.sol` tests. `deployment.test.ts` fails 1, 9, 10 and 10 of its 10 tests for the check removed, the wrong kind, the registry not stored and the timelock in `Components`. The check moved after CREATE2 is caught only by the implementation with no code: a revert undoes the proxy either way, so the order shows only in the error a bad implementation gets |
| Portfolio lego (2026-10-30) | Every role gate, on all nine entry points; each `addAdapter` refusal and the attested kind; a priced adapter installed unreadable, a reported one required to be readable, a held position left uncounted, a reported adapter counted at install, the install skipping the relative cap or its event hiding the allocation; a write-off not remembered, a removal counted as one, adding back clearing the flag; each `removeAdapter` and `writeOffAdapter` condition, and what taking an adapter off must clear; the guardian raising either cap; both caps removed or off by one; a stale price before and during a call; a priced move counting what was sent rather than the change in value; the floor at zero; the reentrancy guard and the mid-move price guard; each `raise` and `migrateTo` condition; what `pricedValue`, `priceFresh` and `liquidAssets` count; the adapter's gates, its receiver, its leftover allowance, its risk ids and a failed read counted as fresh | 87 of 87 caught, by `Portfolio.t.sol` and `ERC4626Adapter.t.sol` |
| One movement path (2026-10-31) | Each of the three zero-address checks removed; the guard removed from `_move`; the kind, the ref or the deadline dropped from `_moveAs`; the kind dropped from `_mintAs`; every plain movement read as a transfer | 9 of 9 caught, by `PolicyGatedERC20Upgradeable.t.sol`, `IntentToken.t.sol` and `IntentSettledUpgradeable.t.sol` |
| Core and products (2026-10-30) | The timelock floor at 7 days, 2 hours or zero; `GatedToken` reporting another template, its implementation left initialisable, ignoring the decimals it is given, reporting 18 whatever it was given, or keeping them at another location; the default delay at 7 days or 23 hours; `Core` always deploying the window rule; `ProxyDeployer` left with the deployer or moved to the timelock; the deployer keeping the timelock admin; the guardian not made a canceller; the operations account keeping a product's admin, or the admin going elsewhere; UPGRADER to the agent; RECOVERY skipped; a product's stated policy ignored, or its decimals ignored, or a plain token defaulting to 6; MINTER not granted on a plain token; the window rule allowed on any template; a fund rule without a fund accepted, or a fund without the fund rule; every fund opening with every class; a fund starting with the deployer; opening without installing the rule or setting the cap; a fund left with the operations account; classes opening in reverse order | 32 of 32 caught, by `GatedToken.t.sol`, `GovernanceTimelock.t.sol`, `products.test.ts` and `deployment.test.ts` |
| Ignition `Activate` | UPGRADER to an ops account; deployer keeps timelock admin; deployer keeps `ProxyDeployer` ownership | 54 / 54 / 55 failing |
| upgrades-core | upgrade-unsafe state initialiser | `validate` FAILED |
| 7540 invariant handler | every action of a family silently turned into a no-op | `afterInvariant` fails (each family must execute in every run) |
| `Gated7540Vault` access | controller/operator check removed from `redeem`, `withdraw`, `_claimMint`, `_claimDeposit`; the settler's and the agent's roles removed from settlement and rejects; `whenNotPaused` removed from `withdraw` | 1 to 2 tests each (`Gated7540VaultUnit_ClaimAccess` and others). Before the 2026-10-17 review, 6 of these 9 survived |
| `Gated7540Vault.requestDeposit` | eligibility checked on the owner instead of the controller | `test_WhenAVerifiedOwnerRequestsForAnUnverifiedController_ItIsRefused`, the only test where owner differs from controller |
| `Gated7540Vault` claims (M-3) | deposit-claim, mint-claim, redeem or withdraw eligibility check removed; `maxRedeem` back to pause-only; `recoverClaimable` without the recipient check; enforcement mint downgraded to a plain MINT; payout probe with amount 1 | 1 to 11 tests each (`Gated7540VaultIntegration_Claimable`). The amount-1 probe breaks 11, since it would block payouts to controllers holding no shares |
| `Gated7540Vault` reject (M-2) | rejected shares returned as FORCED | tests including the steering attack at a full cap and the paused reject |
| Recovery timelock (M-1) | base or executor `revokeRole` lets RECOVERY_ROLE revoke any role, or not the guardian; recovery cannot `unpause`; `GovernanceTimelock` lets it revoke any role, or not CANCELLER. On `DvPExecutor` (2026-10-23): the same three, and `pause` open to anyone | 1 to 2 tests each (`PolicyGatedUnit_Recovery`, `IntentExecutorUnit_Recovery`, `DvPExecutorUnit_Roles`, `GovernanceTimelockUnitTest`) |
| Recovery deployment (M-1) | `Activate` skips the executor's RECOVERY_ROLE, or leaves governance as a recovery-timelock canceller | The hand-over check, which pins the recovery timelock's exact role set and its lack of cancellers (59 TS tests fail) |
| Base enforcement | `forcedTransfer` keeps frozen tokens | 2 unit tests |
| Reproducibility | metadata hash re-enabled | `verify:reproducible`: every contract differs across jobs |
| Base (2026-10-24, review item S2) | the release takes the whole amount from the frozen amount; it forgets to emit `Frozen`; a zero unfrozen balance rejects a zero amount; an enforcement burn, or a forced transfer, no longer exempt from the frozen check; the template check dropped; `canSend` ignores pause; `canReceive` asks about sending; `setFrozenTokens` refuses above the balance; the unfrozen shortfall reverts as a policy rejection; `forcedTransfer` drops `ForcedTransferBy`, or returns false; `supportsInterface` forgets the standard's id; `canTransfer` ignores the unfrozen amount | 14 of 14, each by at least one test. Before the final fixes two real gaps showed: a pre-flight whose sender held `BURNER_ROLE` could report an amount above the balance as allowed, and a hook returning `INSUFFICIENT_UNFROZEN` for a mint was relabelled with the standard's error and a zero account; each got a test first |
| `HolderRestrictionRule`, `MinPositionRule` (2026-10-24, S3) | freeze or lockup ignored, on the sender or the receiver; FORCED, or the enforcement burner, no longer exempt; the lockup boundary moved; `checkSend` or `checkReceive` always accepting; the agent or admin check dropped; the two settings overwriting each other; the 64-bit range check dropped; the minimum compared with `<=` on either side; the token itself, a listed account or an enforcement burn no longer exempt; self-moves and zero amounts judged | 23 of 24 by a test; the 24th, dropping the `min == 0` early return, is an equivalent mutant (the checks after it accept at 0; it only saves gas) |
| Halmos, `MinPositionRule` (2026-10-24, S3) | the receiver or sender comparison weakened; the remainder guard dropped; FORCED not exempt; the amount guard dropped | 5 of 5, each by a symbolic property (the exact decision for a transfer, never reverting for any kind, FORCED never rejected) |
| Mint probe, cap out of `checkReceive` (2026-10-24, finding 1) | the probe amount one wei or zero; `Gated4626Vault.maxDeposit` probing one wei; `maxMint` of the 4626 vault, and `requestDeposit`, `maxDeposit` or the deposit-claim check of the 7540 vault, ignoring the probe; `FundHoldersRule` answering the cap in `checkReceive`; `canReceive` ignoring pause; the mint probe asking the sender side | 10 of 10 |
| `canTransfer` and the write on a balance shortfall (2026-10-24, finding 4) | the write never using the base error, using it at the balance too, or using it for every shortfall; `canTransfer` counting a pure balance shortfall; `canTransferWithReason` leaving it to the base; the frozen amount ignored in `canTransfer`'s test, or another account's frozen amount asked; enforcement kinds not excluded from it; the ignored shortfall skipping the hook; the shortfall boundary moved to `<=`; the strict `_check` made lenient (`canExecute`, the 7540 checks) | 11 of 11 |
| `Fund` views (2026-10-24, S4) | an unregistered token passing; the registration ignored; the first or the last class skipped; a failing hook or token counted as listed; the wrong comparison; the last broken class returned instead of the first | 8 of 8 |
| `HolderRestrictionRule.checkSend` lockup (2026-10-24) | lock ignored; `<=` at the boundary; lock reported before the freeze; freeze ignored; `checkReceive` refusing a locked account; the comparison reversed | 6 of 6 |
| `CredentialRegistry` (2026-10-25) | the lapse never returned, or at `>=`; a guardian block or a killed attester ignored; `isVerified` true for any record; the stale-credential, future-`issuedAt`, signature, validity-in-the-future (on `set` and on `setStatus(ACTIVE)`) or qualification-mask check dropped, or the validity boundary moved; a write that drops the guardian block; a status change that keeps `issuedAt`, or a direct write that stores it as zero; the overwrite rule dropped, or a killed attester's record not replaceable; `clearGuardianBlock` or `reviveAttester` open to anyone; the recovery role able to revoke any role or kill an attester; a duplicate attester account allowed, on add or on rotation, or the old account kept; `setStatus` by another attester, by a killed one, on a missing record or with `NONE` or `LAPSED`; block, unblock and kill not idempotent; the 65th attester allowed; the signed hash omitting the attester | 34 of 34. 21 by exactly one test (the lapse second, the 65th attester, each role gate, each no-op). One (a write that drops the guardian block) escaped the invariants until the handler kept its own record of the blocks |
| `CredentialRule` (2026-10-25) | the enforcement-burn exemption widened to any burn or any kind, dropped, or looked up for every sender; a blocked, unknown or lapsed sender judged wrongly; zero amounts skipped; `FORCED` or `MINT` checking the sender; `BURN` checking the receiver; an unset policy admitting; the lapsed reason removed; an exit-only receiver admitted; the attester bitmap or its shift, `requireAll`, `requireAny` or `forbidAny` dropped or weakened; `setPolicy` unauthenticated, dropping a field or keyed by the sender; the receiver or the sender read from the wrong side; `checkSend` or `checkReceive` always accepting, ignoring the token's policy or reading the wrong side | 28 of 28. 2 by exactly one test |
| Ignition credential wiring (2026-10-25) | no policy set on the tokens; a policy that asks for no bits, or trusts no attester 0; the registry not handed to the timelock; no `RECOVERY_ROLE` on the registry; the credential rule last in the order; an attester allowed to assert nothing | 7 of 7, by `credentials.test.ts` and `deployment.test.ts` (1 to 15 failing) |
| `Gated7540Vault` escrow, `GovernanceTimelock` floor (2026-10-27) | the surplus check removed, or ignoring the booked total, or at `>=`; the booked total not raised by `requestRedeem`, or not lowered by `fulfillRedeem`, the reject or the recovery; a freeze on the vault's address allowed; the timelock floor removed from the constructor or from `updateDelay`, or at `<=`; the floor checked before OpenZeppelin's caller check; the vault's escrow check run before the role check | 13 of 13, by `Gated7540VaultUnit_Escrow` and `GovernanceTimelockUnitTest`. The `<=` floor first survived, and `test_WhenGovernanceSetsTheDelayToExactlyTheFloor_ItApplies` was added; the role order was found by the docs check and fixed with `test_WhenACallerWithoutTheAgentRoleNamesTheEscrow_TheRoleCheckAnswers` |
| `Gated7540Vault` dealing periods (2026-11-01) | no virtual shares or asset in the price, unclaimed shares left out of the supply; a second close, settling an open period or while paused; the balance audit gone or off by one either way; net inflow or outflow not moved, the fee unpaid or left out of the net, the escrow not burned; no wait for an earlier request; the book not raised or not lowered; each reject and recovery role; a claim or a recovery leaving `unclaimedShares` or the cash owed unchanged; each rounding direction; a request rolling before it settles; each booked total not lowered; the decimals and the first period | 38 of 39 caught. The survivor was the full-claim branch, which changes nothing because `mulDiv(x, y, x)` is exact, so the branch was removed |
| `SignedEntry` (2026-11-01) | each window end, the nonce, the signature, the minimum at its boundary, a minimum on a request, the investor as receiver and controller, the permit tolerance, the cash nonce's binding, cancelling | 20 of 20 caught |
| `GuardedAccount`, validators, `FeeModel`, the 4626 with a `Portfolio` (2026-11-01) | each role and refusal in the account; each validator's boundary; each cap, branch and clock in the fee model and each place a desk or vault keeps its result; every plug check, the rate limit, the outage stop, exit-only, the liquidity limit, the money paths | 106 run. Of the 8 alive, 2 were code that did nothing, now removed; 5 were missing tests, now written; 1 is equivalent, `<` and `<=` at exactly the hurdle both charge nothing. Rerun on those lines: 8 of 8 |
| `NavDesk` (2026-11-01) | each role, each time boundary at both sides, the table and stuck checks, each setting's bound and attestation, `adopt`'s checks, what the hash covers, the portfolio left out of the value, a stale price, the move count | 49 of 49 caught, 3 of them added with the review's age check and the cut-off event |
| `SupplyCapRule`, `ExecutedOnlyRule`, `Distributor` (2026-11-01) | the cap judging every kind, refusing at the cap, reverting when lowered below the supply, set by anyone or not stored; the wrong kind refused, or none; each role, value, window end and refusal in the distributor, a proof or a leaf that means less, claims not counted or above the funding, a sweep early, unapproved, twice or to the caller. 34 mutants, including the credential type without its bits, all caught | |
| Ignition legos and the hand-over check (2026-11-01) | each grant and plug in `Product` dropped (settler, reporter, checker, allocator, the desk's portfolio and fee model, the 4626's fee model, the caps, the permission, the supply cap); a 7540's portfolio refusing reported money, a desk with no cash account, a validator naming the wrong account; each clause of the hand-over check; each refusal in `assertUsable`. 33 mutants, all caught | |
| Halmos, `Portfolio.allocate` (2026-11-01) | the absolute cap dropped, the relative cap dropped, a second risk not checked | the symbolic property fails on each |
| The pause on a portfolio, the fund's count order, the recovery timelock's floor, a fund's own rule (2026-11-01) | `allocate` or `execute` ignoring a pause, running only while paused, or asking the pause before the role; a pause also stopping `deallocate`; the receiver joining before the sender leaves; a fund taking another fund's rule, or swapping the refusal's arguments; a zero recovery granted the role, a real one not; `Core` deploying a plain recovery timelock; the check not comparing the two timelocks, or letting someone hold recovery on the recovery one | 15 of 15 caught. The last two survived at first, and each got a test |
| The fifteen fixes found while writing the pages (2026-11-01) | the mark on a migrated portfolio set or read; the adapter list or the value not checked on a replacement; each term of a read of nothing dropped or moved; `accrue` writing through it; the first mark from `totalAssets()`; the adapter's success or size check dropped or off by one, or a failed first read ignored; `execute` always or never writing the fee state; `adopt` always or never taking the mark or the fee clock, or dropping the mark's clock; `asOf` out of the hash; the period not compared; the rate ceiling dropped or moved by one on either path; `ISupplyCapRule` not answered; a zero recipient accepted with no rate; fees through a pause; the asset not compared by the vault or the desk; the cash not checked; a replacement restarting the clock, or a first plug not starting it | 37 planted, 36 caught at first. The survivor, a failed first read ignored, was a missing test, written and now caught |
| With no shares, nothing counts, and the mark (2026-11-01) | on the 4626 the branch gone, what is there counted, the mark or its clock not restarted, par off by the offset, the mark's clock ignoring a move; on the desk the whole value, the report or the portfolio's part taken, unclaimed shares left out of the supply, the mark not restarted, par off; a first mark below par or always par on either, or from `totalAssets()` on the 4626; the model's mark at the charge and not the payment, staying when nothing is paid, or ignoring the payment | 20 planted, 18 caught at first. The two survivors, a first mark always par and one from `totalAssets()` on the 4626, were missing tests, written and now caught |
| A large fall closes deposits (2026-11-01) | a count not closing them; the views not looking; half counted as more than half; a limit of a quarter or of three quarters; no shares read as a fall; never a fall; the stored close or a write-off forgotten by the view | 9 planted, 8 caught at first. The survivor, a write-off forgotten by the view, was a missing test, written and now caught |
| A read of nothing does not read as closed (2026-11-02) | zero read as a fall; the old condition back; a value of one read as no fall; half counted as more than half; never a fall; the stored close or a write-off hidden by a read of nothing; a count writing through one; deposits open through one | 9 planted, all caught |
| Dust counted as no shares (2026-11-04) | on the desk the gross value at `<=`, one unit off or back on `== 0`; the zero check back on `!= 0` or at `>`; the mark or its clock left on `== 0`; on the 4626 the count at `<=`, one unit off or back on `== 0`; the stop left on `!= 0` or at `>`; the fee clock held while the fee rounds to nothing | 13 planted, 11 caught at first. The survivors, the gross value one unit off and the mark's clock left, were tests that proposed zero and did not read the clock, now tightened and caught |
| The outside list of 2026-11-05, small fixes (2026-11-05) | a priced write-off without the liquidity term, at `>` or against zero; the 7540's `maxDeposit` or `maxRedeem` back on what was paid, or always zero; `Fund`'s token or hook code check dropped; `Distributor.approve`'s expiry dropped or at `>=`; `cancelEntry`'s used-nonce check dropped; `adopt` without its own proposal check, a first plug that always or never restarts the clock, the adopted clock not recorded; the zero-to-zero pre-flight dropped or on `||`; in the hand-over check each new question skipped: the zero address, the known accounts, the validator's attestation, the permission, the caps, the targets | 23 of 23 caught |
| A soft hurdle's catch-up carried (2026-11-05) | in the model what was paid not added back, the comparison with it at `<`, a band count carrying nothing or moving the mark, caught up at `<`, what was paid not cleared when the mark moves, a hard hurdle never caught up, a figure too large let through; on the desk what was paid not passed, not stored at execution, not adopted, left out of the hash, or kept through a period with no shares; on the 4626 not passed, not stored, or kept with no shares | 17 planted, 14 caught at first. Two survivors, what was paid kept once everyone has left on the desk and on the 4626, are caught by `test_WhenEveryoneHasLeftWhatWasPaidRestarts` on each. The third, the 4626 returning zero while there is no price, is equivalent: `_accrue` stops before counting then, and no other caller stores the value |
| `Gated1155` (2026-11-19) | the items of a batch after the first moved without any check; `afterTransfer` called for the last item of a batch only; the frozen amount lowered after the transfer event; `canTransfer` counting the balance | 7, 4, 3 and 3 failing |
| `setRules` tells the rules it adds (2026-11-19) | the rules told after the list is stored; every rule told, not only the added ones; the fund rule accepting a rule of any fund | 7, 1 and 1 failing |
| Entities (2026-11-19) | every address counted on its own; the key kept when the last class goes; a sender judged by its address alone; an exemption moving the count without the key; `rekey` always moving the count; the sender's side reading the registry; the receiver's investor ignored; the key without the attester; the entity kept when the attester writes zero | 13, 4, 3, 2, 3, 3, 5, 6 and 3 failing |
| Halmos, the fund's count by key (2026-11-19) | `rekey` always moving the count; the key kept when an address stops being counted; an exemption moving the count without the key | 2 of the 3 symbolic properties fail on each |
| Bitmap nonces and `claimBatch` (2026-11-19) | a whole word spent by one nonce, in the mixin and in the signed entry; the word ignored; the nonce never marked; a refused payment left as claimed; a holder already paid paid again; a bad proof passed over; the token's refusal ignored | 3 and 2, 11, 11, 1, 4, 1 and 1 failing |
| `SignedExit` (2026-11-19) | a deposit claim sent to the caller; a redemption's cash sent to the caller; the minimum not checked; the signature not checked; a request allowed to name another receiver; the nonce not spent; the cash sent to the holder whatever was signed; the deadline not checked | 3, 1, 1, 1, 1, 2, 2 and 1 failing |
| `OrderSettlement` (2026-11-19) | the limit rounded down; the limit not checked; what an order filled not recorded; an order filled past its amount; the signature not checked; a cancelled order still filling; the named taker ignored; the received amount not checked; the second leg sent to its own maker; ids not compared when orders cross; all-or-nothing ignored; the deadline not checked; `settle` open to anyone; `settle` not paused | 1, 2, 8, 4, 1, 2, 1, 1, 18, 1, 1, 1, 1 and 1 failing |
| `Gated721` (2026-11-05) | the burner's freeze exemption dropped; approval checked after the hook instead of before; `canTransfer` counting ownership; and, before the fix of the outside review's first point, a burn's pre-flight taking the holder as its operator | 1, 2, 1 and 3 failing |
| Every product deployable alone or as a whole (2026-11-06) | a part already in the core not refused; an executor left with the deployer; no operator on an executor; the signed entry or the DvP executor left out of the parts; the distribution maker's grant missing or given to the checker; no checker without a desk; the distributor naming another address; `CoreHandover` skipping the parts | 10 planted, all caught |
| Input checks in the deploy scripts (2026-11-07) | `CORE_HAS` naming nothing accepted, its entries not trimmed, an unknown key accepted, the credential registry or the implementation keys not known; executors allowed on any template or refused on a plain token only; decimals allowed on any template or refused on an intent token | 9 planted, all caught |
| An existing credential registry (2026-11-07) | an external profile still deploying its own registry and rule; parts added to an external core ignoring the choice; the check not comparing the named rule or the registry's code, not checking the named admin or guardian, leaving the core's timelocks out of its role scan, skipping the external checks, requiring the external registry to be the timelock's; a policy trusting no attester, a missing one or a killed one accepted | 12 planted, all caught |

## 6. Toolchain supply chain

Everything CI fetches at run time is pinned, and verified wherever the distribution allows:

| Component | Pin | Verification |
|---|---|---|
| GitHub Actions (`checkout`, `setup-node`, `setup-python`) | Full commit SHA, release tag in a comment | Git object identity |
| Node, Python | Exact versions (24.21.0, 3.12.15) | Fetched by the SHA-pinned setup actions |
| npm packages | `package-lock.json` | Lockfile integrity (sha512); `npm ci --ignore-scripts`, so no package install script runs; forge-std pinned to a git commit |
| Slither, Halmos and their dependencies, 61 Python packages in all | `ci/requirements.txt` | `pip install --require-hashes` |
| forge 1.8.1 | `tools.lock` | sha256 checked by `scripts/fetch-tool.sh`; also checked once against GitHub's asset digest, Foundry's `.sha256` and its sigstore attestation (`gh attestation verify`) |
| solc 0.8.30 | `hardhat.config.ts`, `foundry.toml` | Downloaded by Hardhat and forge, each verifying against soliditylang.org's published hashes |

Tamper checks: one changed character in a `tools.lock` hash makes `fetch-tool.sh` fail. Corrupted hashes in
`ci/requirements.txt` make pip refuse the install. The suite passes on an `--ignore-scripts` install.

## 7. Verification commands

```bash
npm ci
```

```bash
npm test
```

```bash
npm run lint:sol
```

```bash
npm run slither
```

```bash
npm run test:halmos
```

```bash
npm run validate:upgrades
```

```bash
npm run verify:reproducible
```

Tool versions: Node 24.21.0, Python 3.12.15, Hardhat 3.20.0, Foundry v1.8.1, slither 0.11.5, halmos 0.3.3,
`@openzeppelin/upgrades-core` 1.46.0. CI (`.github/workflows/ci.yml`) runs all of them on every pull request and every push to `main` or `paris`, except `verify:reproducible`, which runs on
pull requests into `main` or `paris` and, through `release.yml`, on every `v*` tag. Mythril is not in CI: it was dropped when the code needed Cancun
(TSTORE/TLOAD/MCOPY), which it does not support. It runs on the Paris build and was run on it once, by hand (§4).

## 8. Open questions for counsel

None blocks the code, and each has a recorded decision in [`PLAN.md`](PLAN.md) that a different answer would reopen.

| Question | Where it stands |
|---|---|
| Does an investor with an open request count under a fund's investor cap? (P27) | Accepted as built: a full `requestRedeem` frees the slot while the shares are unburned, and `requestDeposit` reserves none. The agent rejects deposits near the cap and recovery always works. |
| Does a fund's statutory cap count owners whose whole position is pledged? (L1) | The fund exempts the lien vault and the reconciler reports the owners behind it. To confirm before a fund with a statutory cap lists the vault. |
| How does a pooled (omnibus) account count? (E9) | Not built. Today a pooled account is one investor or, exempted, none. |
| Is an address with a credential personal data, and what does the issuer's country require? | The credential record holds no name and no country; a jurisdiction group is a qualification bit. |
