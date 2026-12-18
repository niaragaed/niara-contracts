# niara-contracts

Base contracts (Solidity, Foundry) of Niara's on-chain infrastructure: issuance of
tokenized assets with attested backing, atomic settlement between buyer and seller,
and programmatic cashback to the issuer.

This repository is independent of `niara-site` (the institutional site). There is no
frontend here, only contracts, tests and scripts. The contracts were deployed **only
on the Sepolia testnet**, for the demos documented below; nothing is on mainnet.

---

## Contracts

### `AssetToken.sol`

ERC-20 representing a tokenized real-world asset (stock, ETF, commodity, currency or
fund), with metadata (asset reference, class, country of origin), roles via
`AccessControl` (MINTER, BURNER, PAUSER, CUSTODIAN, plus admin) and `Pausable` for
emergencies.

The project's core invariant lives here: `mint` only mints up to the total attested by
the configured `BackingGateway`, never beyond. This check is structural (inside `mint`
itself), not just an access-control convention.

`issuerWallet` (the issuer's wallet, recipient of the cashback) and `backingGateway`
only change through a timelocked proposal + execution, restricted to the admin.

### `BackingGateway.sol`

Coordinates the backing process. **It does not execute orders on a traditional
exchange**: it only records requests and attestations; actual execution is the
responsibility of an authorized off-chain agent (custodian).

Issuance flow:

```
requestBacking(asset, quantity)           [OPERATOR_ROLE]
        │  emits an event consumed by an off-chain agent,
        │  which buys the real asset on the traditional market
        ▼
attestBacking(requestId, proofHash, quantityAcquired)   [CUSTODIAN_ROLE]
        │  only then does totalAttested[asset] increase
        ▼
mintAttested(requestId, recipient)        [OPERATOR_ROLE]
        │  calls AssetToken.mint, which rechecks totalSupply <= totalAttested
        ▼
   tokens minted
```

Redemption flow (reverse):

```
redemptionRequest(asset, quantity)        [any holder]
        │  tokens are held by the gateway (not burned yet)
        ▼
redemptionAttest(requestId, proofHash)    [CUSTODIAN_ROLE]
        │  only then: burns the custodied tokens and reduces totalAttested
        ▼
   real asset released off-chain
```

> This contract does NOT execute exchange orders. It records requests and attestations.
> Execution is the responsibility of an authorized off-chain agent. Share buybacks by
> the issuing company itself are a regulated activity and are **not** implemented here:
> the model assumes market acquisition by a custodian.

### `NiaraSettlement.sol`

Atomic settlement: in the same transaction it moves the asset token from seller to
buyer, the payment from buyer to seller, and retains the fee, with no swap, no DEX and
no oracle. Payment, fee and cashback are always in USDT: `settle` only accepts the
configured `feeToken` (`NotFeeToken` otherwise), changed only through the timelock, and
the seller, who receives the USDT, pays the fee out of it. Any failure reverts
everything. It works entirely through `allowance` and never holds the parties' balances.

Replay protection: `settle` takes the off-chain match id (`bytes16 matchId`, the
`matches.id` UUID) first. `settledMatches[matchId]` is set before any transfer, so a
match settles at most once (`MatchAlreadySettled`), and `Settled` carries the `matchId`.
A settlement that reverts does not consume its id. The all-zero id is rejected
(`ZeroMatchId`).

Settlement deadline: `settle` takes a `uint64 deadline` (unix seconds) last and reverts
`SettlementExpired(matchId, deadline, block.timestamp)` once `block.timestamp > deadline`,
so a transaction still pending when its match expires can never be mined into a settlement
later (spec §2: a match never settles after `expiresAt`). The deadline is inclusive: a
settlement mined in the deadline's own second settles. A zero deadline is rejected
(`ZeroDeadline`). The check runs right after the match-id checks (so a replay of a settled
match still reports `MatchAlreadySettled` after its deadline) and before every external
call of the body. `Settled` does not carry the deadline: it is in the calldata, and the
event keeps its signature, which the engine filters on (topic0). Since the spec's
`expiresAt` is exclusive (`now < expiresAt` settles), the engine passes
`deadline = expiresAt - 1`.

Fee rounding: `fee = ceil(paymentAmount * feeBps / 10_000)`, as on Solana. The fee rounds
up, so an active fee is never truncated to zero and no amount trades fee-free; the seller
must be left with more than zero (`ZeroSellerProceeds`), which only rules out a 1-unit
payment. The cashback share of the fee still rounds down, so it never exceeds the fee.

Fee: 50 bps (0.5%) by default, which is also the hard, immutable cap (`MAX_FEE_BPS = 50`:
Niara charges at most 0.5%) that not even the admin can exceed; the timelocked setter can
only lower the fee or bring it back up to the cap. Restricted to `SETTLEMENT_OPERATOR_ROLE` (Niara's order-matching
engine): allowance authorizes moving funds, but only the authorized operator decides
when to trigger a settlement.

### `CashbackDistributor.sol`

Receives the fee (already transferred by `NiaraSettlement`) and credits the issuer in a
*pull* pattern: amounts accumulate per (asset, settlement currency) and the issuer
withdraws whenever it wants via `withdraw`. It only credits if
`AssetToken.cashbackEligible()` is true. The rest of the fee becomes protocol revenue,
withdrawable by the treasury. Listing fees (below) land here too, through
`recordListingFee` (LISTING_REGISTRY_ROLE, held by the registry only): all of a listing
fee is protocol revenue, with no cashback share, also counted on its own in
`listingFeesCollected`.

**One shared pause.** `ListingRegistry.pause()` (PAUSER_ROLE, the admin) is the
protocol's single circuit breaker, the EVM mirror of Solana's `Config.paused`: while it
is on, `ListingRegistry.approveIssuance`, `ListingRegistry.payListingFee`,
`NiaraSettlement.settle` and both `CashbackDistributor` withdrawals revert with
`EnforcedPause()`. `NiaraSettlement` and
`CashbackDistributor` have no pause of their own; they read the registry's
(`governance/ProtocolPausable.sol`). Principle: a pause blocks payouts based on protocol
accounting, never a user reclaiming their own escrowed deposit. `BackingGateway` and
`AssetToken` (the backed model) keep their own pauses.

**Per-listing cashback freeze.** `ListingRegistry.freezeCashback(token)` /
`unfreezeCashback(token)` (LISTING_AUTHORITY_ROLE, no timelock, any listing status,
allowed while paused) set `Listing.cashbackFrozen`; while it is set,
`CashbackDistributor.withdraw` for that token reverts with `CashbackFrozen`. Accrual
continues, so nothing is lost: everything credited is withdrawable after unfreezing.
`Currency` listings, which never accrue cashback, cannot be frozen.

Cashback share: `cashbackBps` has **no default in the contract**. It is a constructor
parameter, bounded by the hard cap `MAX_CASHBACK_BPS = 10_000` (100% of the fee;
`CashbackBpsExceedsCap` above it), so the rate is in force from the contract's first block.
The testnet deployment constructs it with **2000 bps (20% of the fee)**. After deployment
the rate changes only through the timelock (`proposeSetCashbackBps` /
`executeSetCashbackBps`). The number is still provisional; see the code comment: *"TO BE
DEFINED: the right share is still a business decision (1% of the fee equals 0.005% of
volume, probably not enough). See the whitepaper, section 4."*

### `ListingRegistry.sol`: the on-chain listing fee

Mirror of `EXCHANGE-MULTICHAIN-DESIGN.md` §3.13. Paying the listing fee is the only way an
issuer listing is approved for the first time:

- `submitListing` (issuer): `Pending`.
- `quoteListing(token, valuation, listingFeeBps, expiresAt)` (listing authority): a
  `Pending` or `Quoted` non-`Currency` listing becomes `Quoted`. `valuation > 0`, in base
  units of the fee token; `1 <= listingFeeBps <= MAX_LISTING_FEE_BPS = 100` (1%, a hard
  cap; the 0.1% floor is pricing policy); `now < expiresAt <= now + 30 days`. The fee is
  `ceil(valuation * listingFeeBps / 10_000)`, in the fee token in force now, which the quote
  records. Re-quoting replaces the quote, also after it expired. Allowed while paused.
  Quoting a `Currency` listing reverts (`CurrencyHasNoListingFee`).
- `payListingFee(token)` (issuer): while `now < quoteExpiresAt`, in the recorded fee token
  (which must still be `NiaraSettlement.feeToken()`; after a fee-token switch the authority
  re-quotes), moves the fee from the issuer to the `CashbackDistributor` (balance-delta
  checked) and approves the listing. Emits `ListingFeePaid`, then `ListingApproved`.
  Blocked while paused. Payable once.
- `approveListing` only reinstates a `Suspended` listing (any class, free); on a `Pending`
  or `Quoted` listing it reverts `ListingFeeNotPaid`. A listing is rejected with `delist`,
  from `Pending` or `Quoted`.
- Issuance batches can be requested only while the listing is `Approved` (listing fee paid):
  `requestIssuance` on a `Pending`, `Quoted`, `Suspended` or `Delisted` listing reverts
  `IssuanceNotAllowed` and creates no batch. `approveIssuance` also needs `Approved`. A batch
  still open when the listing is suspended or delisted stays `Requested` until reinstatement
  or `rejectIssuance`. Batches charge no listing fee. `Currency` listings (`listCurrency`)
  are created `Approved` and never pay one.

The registry reads the fee token and the distributor from `NiaraSettlement`, through a link
set with the timelock (`proposeSetSettlement` / `executeSetSettlement`; the settlement's
`listingRegistry()` must be this registry). Until it is set, no fee can be quoted or paid.
The valuation is public: it is stored on-chain and carried by the events.

### `P2PEscrow.sol`

P2P negotiation mode for `FixedIncome`, `Credit` and `Currency` listings (`Equity` trades
on the order book through `settle`): the EVM mirror of the Solana deals
(`EXCHANGE-MULTICHAIN-DESIGN.md` §3.5). No operator is involved; both parties sign their
own transaction.

- `openDeal(dealId, terms, expiresAt)`: the proposer names the counterparty (never
  itself, never zero) and escrows its own side: the asset when selling, the payment when
  buying. `now < expiresAt <= now + 30 days`. Both listings must be `Approved`, the
  payment must be a `Currency`, and every deal has a USDT leg: the payment for
  `FixedIncome`/`Credit`, exactly one of the two tokens for a `Currency` deal.
- `acceptDeal(dealKey)`: only the named counterparty, only while `now < expiresAt`. It
  delivers its side from its own wallet and receives the escrowed side, atomically. The
  party receiving USDT pays the fee out of it; the other party receives its leg in full.
  Cashback is credited only for cashback-eligible listings (never a `Currency`).
- `cancelDeal(dealKey)` (proposer, while open) and `expireDeal(dealKey)` (anyone, once
  `now >= expiresAt`; the deposit can only go to the proposer) return the deposit.
- `sweepExcess(token, to)` (TREASURY_ROLE): moves tokens that belong to no deal.

**The fee is part of the agreed terms.** `openDeal` copies `NiaraSettlement.feeBps` and
`CashbackDistributor.cashbackBps` onto the deal and `acceptDeal` charges those, so a
timelocked change while the deal is open does not affect it. The fee uses the same formula
as `settle`: `ceil(usdtAmount * feeBps / 10_000)`, and whoever receives the USDT must be
left with more than zero (`ZeroSellerProceeds`, checked at `openDeal`). The fee *token* is
not copied: after a fee-token switch,
a deal whose USDT leg is the old token can only be refunded. The fee goes to the
`CashbackDistributor`, which accounts for it through `recordDealFee` (ESCROW_ROLE, held
by the escrow only) at the deal's own cashback rate.

**Pause and listing status.** The shared pause, and a listing that is `Suspended` or
`Delisted`, block `openDeal` and `acceptDeal` but never `cancelDeal` or `expireDeal`:
those two read neither the registry nor `NiaraSettlement`, so a proposer can always take
its deposit back.

**A deal executes or refunds only once.** A deal is never deleted; its status leaves
`Open` exactly once, and the same `dealId` can never be reopened by the same proposer
(ids are scoped to the proposer: `dealKeyOf(proposer, dealId)`).

**Per-deal accounting.** All deposits sit in the one contract, tracked per deal and per
token (`totalEscrowed`). Every exit moves exactly the deal's own deposit, never "the
balance", so tokens sent straight to the contract can neither block a deal nor be claimed
by one; they are the balance above `totalEscrowed`, which only `sweepExcess` moves.
Deposits and every leg of an acceptance are checked by balance delta
(`TransferAmountMismatch`), so a fee-on-transfer token can never enter the escrow.
Refunds deliberately have no such check: a refund must not gain a way to revert.

`script/Deploy.s.sol` deploys it and grants it `ESCROW_ROLE` on the distributor through
the timelock (see "Testnet deployment").

### `governance/TimelockedAccessControl.sol`

Governance base inherited by the protocol's contracts. Every role grant/revocation, and every
sensitive parameter (fee, cashback, issuer wallet, `BackingGateway`/`CashbackDistributor`
address), goes through a proposal + execution separated by a configurable delay
(default used in tests: 2 days; adjustable between 1 hour and 30 days). The direct
`AccessControl` `grantRole`/`revokeRole` are disabled on purpose: use
`proposeGrantRole`/`executeGrantRole` (and the `Revoke` versions).

Designed to run with the admin roles assigned to a multisig wallet (e.g. Gnosis Safe).
There is no multisig logic in the contract; any address can hold a role.

---

## Design decisions (documented for review)

- **CUSTODIAN_ROLE on AssetToken** can pause (emergency circuit breaker when it detects
  a custody problem), but only PAUSER_ROLE can unpause: locking is unilateral, unlocking
  requires the normal governance process.
- **`settle` is role-restricted**, not permissionless: although moving funds depends
  only on `allowance`, letting any caller choose the terms between two parties that
  approved the contract would be an abuse surface.
- **Two-step redemption** (`redemptionRequest` takes custody, `redemptionAttest`
  burns): tokens are only destroyed once the release of the real asset is confirmed,
  which allows cancelling (`cancelRedemptionRequest`) if the off-chain process fails.
- **Cashback `withdraw` reads the current `issuerWallet`** at withdrawal time, not the
  address in effect when the fee was recorded: the balance belongs to the asset's
  issuer, not to a specific historical address.
- **Pausable on AssetToken, BackingGateway and NiaraSettlement**, not on
  CashbackDistributor: the first three move assets/backing; the distributor is purely
  accounting, and a circuit breaker there would risk blocking the issuer's legitimate
  withdrawals for no reason.

---

## How to run

```bash
forge build
forge test -vv
```

Prerequisites: [Foundry](https://book.getfoundry.sh/) installed (`forge`, `cast`,
`anvil`). Dependencies (`forge-std`, `openzeppelin-contracts` v5.1.0) are already in
`lib/`.

No environment variables are needed for build/test. `.env.example` documents what is
needed for a testnet deployment (see the section below).

### Toolchain (pinned 2026-12-18)

Builds, tests and simulations run on **forge 1.11.0**, commit
`a85487150c92bfc121bd8e574288c60373253c0c` (released 2026-12-17), installed in WSL with:

```bash
foundryup --install v1.11.0
forge --version   # forge Version: 1.11.0, Commit SHA: a85487150c92bfc121bd8e574288c60373253c0c
```

Name the version: GitHub's `stable` tag still points at a 2024 release. The Windows
install, where the Foundry keystores live and broadcasts are run, is still forge 1.7.1
(`4072e48705af9d93e3c0f6e29e93b5e9a40caed8`). The per-chain steps below give the flags that
depend on the version.

Use forge 1.3.6 or later. Forge 1.3.5 drops a broadcaster's nonce between `setUp` and
the test (foundry-rs/foundry#11633, fixed in 1.3.6 by #11650), so
`test_RequireReady_RevertsBeforeDeployPhase2` fails there with `CreateCollision`.

**The bytecode does not depend on the forge version.** `foundry.toml` fixes the compiler
and its settings: solc 0.8.24 (`0.8.24+commit.e11b9ed9`), optimizer on with 200 runs, no
via-IR, solc's default EVM version for 0.8.24 (cancun) and an ipfs metadata hash.

The check: a forced build (`forge build --force`) of `61d0623` with forge 1.3.5 and with
forge 1.11.0. Both give byte-identical creation code for every contract below, and
identical compiler settings in the metadata. Nothing that reaches the compiler (`src/`,
`script/`, `lib/`, `remappings.txt`, `foundry.toml`) has changed since `61d0623`.

Forge 1.7.1 on Windows gives the same NiaraSettlement and P2PEscrow hashes, both from a
clean export and from a Windows checkout whose files have CRLF line endings:

| Contract | Creation code | keccak256(creation code) |
|---|---|---|
| NiaraSettlement | 8,363 B | `0x5b8e9cfb81affd2755ffdf17d30ec120520b28695220cd0896577e87242f06f5` |
| P2PEscrow | 13,080 B | `0x45eaa08c60c8c7b9fe61a4c968405417d158b942189bec5d0986971190e26183` |
| ListingRegistry | 18,599 B | `0x03c5b66067a3a49c0e0542b3b89ced319d755a19ccf0e4ca7c71545758e35238` |
| CashbackDistributor | 8,190 B | `0x8bd6c56f38a5b5e4ac0838574c077a92b838d81bd298d3dd2bd61c4343fa592f` |
| AssetTokenFactory | 4,929 B | `0xa20ea50e41c192848a2953c9d1a201c8ab5d8d65c415f2b3e0873d834c1a9098` |
| NativeAssetToken | 3,646 B | `0x75c26dc43f9ab0d1228109a7664b7b14b38f0d0e1dd9f4c7612b913e2e83999c` |
| TestnetMockToken | 3,136 B | `0x544b5d76b0575b0333870de09e46ebbf32ff1c4d134f319bf32722d5c424217e` |
| AssetToken | 8,502 B | `0xa80d14cfaf76c33b2c771c0e0b4d9eadb08bac091d02ba144e2151dfd9298bc6` |
| BackingGateway | 7,175 B | `0x61842ee0b9f910fa14f1fe6b42de0e89fbe6ee5707c3e88d5bfbd1b614c80bf4` |

To check one yourself:

```bash
cast keccak "$(forge inspect NiaraSettlement bytecode)"
```

### Coverage

```bash
FOUNDRY_INVARIANT_RUNS=16 forge coverage --report lcov
```

`FOUNDRY_INVARIANT_RUNS=16` runs the invariant suites with 16 runs instead of the 256 in
`foundry.toml`, to keep the coverage run short. It writes `lcov.info` (git-ignored).
Figures below are for `src/` only (the report also lists `script/`), summed from
`lcov.info` on 2026-12-18. The run used forge 1.11.0 with no test excluded: 735 passed,
none failed, 4 skipped. The skips are the fork tests, which need `--fork-url`
(three at the time), and `test_Phase1_UsesLessGasThanItsBudget`. That test skips itself under
coverage: coverage builds without the optimizer, and its gas budget is for the optimized
build that is deployed.

The previous figures, 604/604 lines and 142/142 branches, were measured with forge 1.3.5
on the same `src/`; only one NatSpec line has changed since. Forge 1.11.0 counts more
coverage items, including both arms of a ternary. That exposed one untested arm, the
`: 0` in `P2PEscrow._requireReceived`: a token that leaves the receiver with less than
before. `test_OpenDeal_RevertsWhenEscrowBalanceDecreases` now covers it:

| Metric    | Hit / found | Coverage |
|-----------|-------------|----------|
| Lines     | 608 / 608   | 100.00%  |
| Branches  | 164 / 164   | 100.00%  |
| Functions | 101 / 101   | 100.00%  |

Do not add `--ir-minimum`: it can misreport lines, so its numbers would not be comparable
with the ones above. Coverage is not a substitute for the
per-function tests and the log-order tests required by `CLAUDE.md`.

---

## Testnet deployment (five EVM testnets)

⚠️ Testnets only: the five EVM testnets Niara Register already runs on, listed below. The
scripts revert `UnsupportedChain` on any other chain id, mainnets included. Never mainnet
without an explicit request (see CLAUDE.md). Everything deployed is test code moving test
tokens with no value; the code has not been audited.

| Network | Chain ID | `--rpc-url` alias (`.env` variable) | Gas token | Explorer |
|---|---|---|---|---|
| Ethereum Sepolia | 11155111 | `sepolia` (`SEPOLIA_RPC_URL`) | test ETH | [sepolia.etherscan.io](https://sepolia.etherscan.io) |
| Base Sepolia | 84532 | `base_sepolia` (`BASE_SEPOLIA_RPC_URL`) | test ETH | [sepolia.basescan.org](https://sepolia.basescan.org) |
| Robinhood Chain testnet | 46630 | `robinhood_testnet` (`ROBINHOOD_TESTNET_RPC_URL`) | test ETH | [explorer.testnet.chain.robinhood.com](https://explorer.testnet.chain.robinhood.com) |
| HyperEVM testnet | 998 | `hyperevm_testnet` (`HYPEREVM_TESTNET_RPC_URL`) | test HYPE | none working (Oct 2026)¹ |
| Tempo testnet (Moderato) | 42431 | `tempo_testnet` (`TEMPO_TESTNET_RPC_URL`) | none: fees in pathUSD | [explore.testnet.tempo.xyz](https://explore.testnet.tempo.xyz) |

¹ Niara Register links HyperEVM testnet transactions to a page of its site that reads them
live from the official RPC (`https://rpc.hyperliquid-testnet.xyz/evm`).

Public RPCs of the last three (in `.env.example`): `https://rpc.testnet.chain.robinhood.com`,
`https://rpc.hyperliquid-testnet.xyz/evm`, `https://rpc.moderato.tempo.xyz`. Network quirks
that change how a deployment is run are in "Network quirks" below.

### Network quirks (measured 2026-11-15)

Anvil, forge's dry run and `test/script/` all charge Ethereum gas. Three of these chains do
not, so a dry run that passes locally can still fail on-chain. Phase 1 as each node prices it
(its 11 transactions replayed with `eth_simulateV1`, or `eth_estimateGas` per transaction with
state overrides where the node lacks that method), against ~12.06M gas on Ethereum rules:

| Network | Phase 1 gas on the node | Largest transaction | Per-transaction limit | What it takes |
|---|---|---|---|---|
| Base Sepolia | 12.06M | ListingRegistry 4.05M | (none hit) | the default `--gas-estimate-multiplier` (130) |
| Robinhood Chain testnet | ~13.0M: Ethereum gas plus an L1 data component (+8% on the large creations, ~+6k per small transaction) | ListingRegistry 4.37M | (none hit) | `--gas-estimate-multiplier 200`: the L1 component follows the L1 price, and only gas used is charged |
| HyperEVM testnet | 12.06M | ListingRegistry 4.05M | **3,000,000 in small blocks** | big blocks for the deployer during phase 1 (below) |
| Tempo testnet | **63.2M** (5.0 to 6.4x Ethereum gas; ~250k more on an account's first transaction) | ListingRegistry 20.5M | (none hit) | `--gas-estimate-multiplier 700` for phase 1 (the Register's value; covers the 6.4x mock tokens by 10%) |
| Ethereum Sepolia | **82.0M** (6.5 to 7x on contract creation, 2.5x on the proposals) | ListingRegistry **28.4M**, P2PEscrow **19.6M** | **16,777,216** (EIP-7825) | **cannot be deployed as the contracts stand** (below) |

**Sepolia.** The node reprices contract creation (the Register measured ~7x in October 2026;
`eth_call` of the ListingRegistry creation fails at 16,777,216 gas and succeeds at 30M). Two
phase 1 transactions need more gas than any Sepolia transaction may carry, so no multiplier
helps: deploying there needs smaller contracts (on these prices, roughly 10 KB of runtime code
per creating transaction at most; ListingRegistry is 13.0 KB and also creates the 4.8 KB
AssetTokenFactory, P2PEscrow is 12.2 KB). That is a design decision, not yet taken.

**HyperEVM big blocks.** Small blocks (one a second) cap a transaction at 3M gas; big blocks
(30M, about one a minute) are a per-address HyperCore setting. ListingRegistry needs 4.05M and
forge's limit for P2PEscrow is 3.64M, so the deployer must be on big blocks for phase 1. Phase
2 and the demo fit small blocks (largest 0.66M), and the five other wallets never need them.
The switch is the HyperCore action `{"type":"evmUserModify","usingBigBlocks":true}`, signed by
the deployer itself. `script/hyperevm/BigBlocks.s.sol` prepares it and sends nothing: it
builds the action, hashes it the way Hyperliquid's official Python SDK does (`action_hash`:
msgpack of the action, the nonce, no vault; then the EIP-712 "phantom agent", source `b` for
testnet) and writes the typed data and the unsigned request body to `hyperevm-signing/`
(git-ignored). `test/script/HyperCoreL1Action.t.sol` checks the hashing against the SDK's own
signature vectors (`tests/signing_test.py`), on mainnet and testnet, and checks that the
typed-data file hashes to the same digest. The SDK has no vector for `evmUserModify` itself; its
vectors cover every piece of it (string keys and values, a boolean, the nonce, the vault flag,
the EIP-712 digest).

HyperCore only accepts actions from a HyperCore user. On 2026-12-18 the deployer is not
one (`userRole` returns `"missing"`), although 0.0001 HYPE shows under `evmEscrows`,
probably sent through the HYPE system address `0x2222222222222222222222222222222222222222`. The
documented way is for the deployer to receive a Core asset such as USDC: see "HyperEVM
testnet: full deployment plan". With forge 1.11.0, phase 1 on 998 also needs
`--disable-block-gas-limit`. In PowerShell, from the repository root:

```powershell
# 1. Prepare (no network, no key). Submit the same day: the nonce is the current time.
forge script script/hyperevm/BigBlocks.s.sol

# 2. Sign with the deployer's keystore and check who signed.
$sig = (cast wallet sign --data --from-file hyperevm-signing/big-blocks-typed-data.json --account niara-evm-deployer | Select-Object -Last 1).Trim()
cast wallet verify --address 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --data --from-file hyperevm-signing/big-blocks-typed-data.json $sig

# 3. Add the signature as {r, s, v} and submit.
$body = Get-Content hyperevm-signing/big-blocks-request.json -Raw | ConvertFrom-Json
$body | Add-Member -NotePropertyName signature -NotePropertyValue ([ordered]@{ r = '0x' + $sig.Substring(2, 64); s = '0x' + $sig.Substring(66, 64); v = [Convert]::ToInt32($sig.Substring(130, 2), 16) })
Invoke-RestMethod -Method Post -Uri https://api.hyperliquid-testnet.xyz/exchange -ContentType 'application/json' -Body ($body | ConvertTo-Json -Depth 5 -Compress)

# 4. Check (true once it applies).
cast rpc eth_usingBigBlocks 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url hyperevm_testnet
```

After phase 1, switch back with `forge script script/hyperevm/BigBlocks.s.sol --sig
"runDisable()"` and the same steps 2 to 4. Not yet exercised against Hyperliquid's API from
this repository.

**Tempo fees.** No native gas token: fees are paid in pathUSD
(`0x20c0000000000000000000000000000000000000`, 6 decimals), the default fee token
(`--tempo.fee-token` pins it). `eth_getBalance` returns a fixed `0x4242…` placeholder, which
is not a balance; read `balanceOf` on pathUSD instead. Gas prices are in attodollars (forge
prints the estimate in USD): phase 1 cost 0.0376 pathUSD. On Tempo every new storage slot
costs ~230k gas more than on Ethereum, so small transactions that create state (a first mint,
an approval, `submitListing`) are repriced far more than 7x. Phase 2 and the demo were measured
on the deployed contracts (below): phase 2 needs 200. No single multiplier fits the demo, so on
Tempo every demo call carries its own gas limit and the demo runs with `--skip-simulation`.

Measured on Tempo's node on 2026-11-16 (`eth_simulateV1`, nothing sent):
- **Phase 1 at 700:** mock tokens 4.18M and 3.93M gas (6.3x and 5.9x forge's estimate),
  ListingRegistry 20.3M (5.0x), CashbackDistributor and NiaraSettlement 9.45M each (5.2x),
  P2PEscrow 14.1M (5.0x). Every gas limit at 700 has at least 11% margin.
- **30M per block:** Tempo's simulated blocks report a general gas limit of 30,000,000
  (`mainBlockGeneralGasLimit`). At 700 the largest phase 1 limit is ListingRegistry's 28.36M;
  above ~740 it would exceed that, so phase 1 stays at 700 whatever phase 2 and the demo need.
- **First transaction of an account:** a plain transfer from an account with nonce 0
  estimates at 274,318 gas against 21,000 from an account that has sent before (~253k more).
  Every demo wallet pays this once on Tempo.
- **The public RPC caps one simulation at 50M gas in total**, across all its blocks (the sixth
  phase 1 creation ran out of gas at exactly 50.0M cumulative). Phase 1 alone uses ~63M on
  Tempo, so phase 2 and the demo cannot be replayed on top of a simulated phase 1: they were
  measured after phase 1 was deployed, against the real contracts (next).

**Phase 2 and the demo, measured against the deployed contracts (2026-11-16).** Method: one
forge dry run of phase 2 followed by the three demo flows against the real chain state, at
`--gas-estimate-multiplier 100` so each transaction carries forge's own gas figure; then those 40
transactions replayed in order on Tempo's node with `eth_simulateV1` (nothing sent), each with
the limit forge would set (its figure x the multiplier), bisecting the multiplier. Gas used by
the node, phase 2 plus the demo: 27.5M (phase 2 1.6M, the 33 demo transactions 25.9M).

- **Where forge's figure comes from.** For a call the node can estimate against the chain as it
  is (all seven phase 2 transactions; in the demo `createAssetToken`, the faucet mints and the
  first approvals), forge uses the node's own `eth_estimateGas`, already priced the Tempo way.
  For a call that depends on an earlier transaction of the same run (`submitListing`,
  `quoteListing`, `payListingFee`, `requestIssuance`, `approveIssuance`, `settle`, `openDeal`,
  `acceptDeal`), it falls back to its local Ethereum gas, which Tempo reprices.
- **Phase 2 needs 1.0x.** Every transaction succeeds at exactly forge's figure and the first
  fails at 95%. The listing authority's first `listCurrency` (800,324) includes the ~250k first
  transaction surcharge. **200** is set (a 2x margin, largest limit 1.6M).
- **The demo's dependent transactions need up to 8.03x:** `requestIssuance` 130,160 -> 1,045,304
  gas (8.03x), `submitListing` 7.20x, `openDeal` 7.21x and 6.11x, `quoteListing` 6.81x,
  `payListingFee` 5.66x, `approveIssuance` 5.52x, `settle` 4.21x. The whole sequence passes from
  about **804** and fails at 797, so 804 has no margin.
- **The demo cannot be run at one multiplier if 30M is a hard cap on a transaction's gas limit.**
  `createAssetToken` (4,238,004, already the node's figure, 3.95M to 4.20M used) is multiplied
  too: at 804 its limit is 34.1M, over the 30M `mainBlockGeneralGasLimit`, and at the 700 that
  just fits (29.7M) the dependent transactions run out of gas (`submitListing` first, 774,851
  against 796,782 needed). `eth_call` and `eth_estimateGas` accept a gas value above 30M, so the
  cap on a real transaction could not be tested without sending one.

**The demo on Tempo: an explicit gas limit per call (2026-11-20).** Each of the 25 call sites in
`script/Demo.s.sol` passes `{gas: callGas(TEMPO_GAS_...)}`. On Tempo `callGas` returns that
call's constant. On every other chain it returns `gasleft()`, which forge treats like a call with
no gas option.
- **How the limits were set.** Phase 2 was live, so the four demo entry points (`run()` and each
  flow alone, from fresh wallets) were dry-run against the real contracts. For every transaction,
  the smallest gas limit Tempo's node accepts was bisected with `eth_simulateV1`, with the earlier
  transactions of the run applied first. Each call's constant is 1.5x the largest of those minima,
  rounded up to 10,000. The largest is `createAssetToken` at 6,310,000 (node minimum 4,203,524),
  far under 30M. The minimum is often well above the gas the call uses, because Tempo refunds
  part of it: phase 2's `executeGrantRole` used 48,297 but fails below ~295k, and the currency
  `acceptDeal` uses 430k but needs 1.17M. So the limits come from the minima, not from gas used.
- **Forge honors them only with `--skip-simulation`.** In forge 1.7.1's `bundle()` (simulate.rs),
  on chains with a different gas calculation, every transaction the node can estimate gets
  `eth_estimateGas` x the multiplier, even when it has an explicit limit. The explicit limit
  survives only when that estimate fails. A dry run without the flag showed exactly that: 16 of the
  33 limits were replaced (`createAssetToken`, the mints and approvals). That step does not run
  when simulation is skipped, and at send time a transaction with an explicit limit is not
  re-estimated. With `--skip-simulation` the dry run carries all 33 constants unchanged, and so
  did the real demo broadcast on 2026-11-20 (its 33 gas limits are the constants; see the Tempo
  demo record under "v1 deployments").
- **Checked on the node.** `run()` and each flow alone, replayed with exactly these limits: every
  transaction succeeds (`run()` 33 transactions, 25.9M gas used under 50.3M of limits).
- **Other chains unchanged.** A Base Sepolia dry run of flow 3 gives forge's usual estimates. The
  four calls whose state matches the November 16 demo show identical gas limits. The mock BRL
  mint and the `acceptDeal` are lower only because the wallets already hold mock BRL.
- **Preflight.** On Tempo each wallet needs the sum of its limits x the max fee (`fixedGas`, no
  multiplier); for all three flows the issuer needs about 0.031 pathUSD.

**Demo gas top-up per chain** (`DEMO_GAS_FUNDING_WEI_<chainid>`), sized from the measured gas
(the issuer, the largest spender, uses 2.25M gas in the demo; the other wallets 0.15M to
0.60M) at the gas prices of 2026-11-15, with at least 5x headroom:

| Network | Gas price used by forge | Issuer's demo gas cost | Top-up per wallet |
|---|---|---|---|
| Ethereum Sepolia | 0.05 gwei | ~0.0006 ETH (repriced) | 0.003 ETH |
| Base Sepolia | 0.0102 gwei | ~0.00003 ETH | 0.0002 ETH |
| Robinhood Chain testnet | 0.02 gwei | ~0.00006 ETH | 0.0003 ETH |
| HyperEVM testnet | 0.2 gwei | ~0.0005 HYPE | 0.000975 HYPE (see below) |
| Tempo testnet | n/a | (pathUSD, from Tempo's faucet) | nothing is sent |

**HyperEVM top-up, re-sized on 2026-11-16 from measured gas.** The testnet faucet gives
0.0001 HYPE an hour, so the top-up is 2x the largest wallet's measured need instead of 5x a
price estimate. Measured need = the gas each wallet used in the Robinhood demo receipts
(plain Ethereum gas, as on HyperEVM) x HyperEVM's max fee at the time (0.1 gwei base fee +
0.1 gwei gas price = 0.2 gwei):

| Wallet | Gas in the Robinhood demo | Need at 0.2 gwei | 2x |
|---|---|---|---|
| issuer | 2,437,086 | 0.000487 HYPE | **0.000975 HYPE** |
| investor A | 727,482 | 0.000145 HYPE | 0.000291 HYPE |
| investor B | 724,701 | 0.000145 HYPE | 0.000290 HYPE |
| listing authority | 412,398 | 0.0000825 HYPE | 0.000165 HYPE |
| operator | 204,416 | 0.0000409 HYPE | 0.0000818 HYPE |

`DEMO_GAS_FUNDING_WEI_998` is one amount for all five wallets, so it is the issuer's 2x
(975000000000000 wei); the other four get more than 2x their need. It also covers each
wallet's gas preflight figure (the issuer's is 0.000884 HYPE).

### Gas preflight: no broadcast starts with an underfunded wallet

Every entry point that broadcasts runs a preflight before its first transaction: deploy phase
1 (`run()`), deploy phase 2 (`executeWiring()`) and the demo (`run()`, `runEquityFlow()`,
`runFixedIncomeFlow()`, `runCurrencyFlow()`, `runFundGas()`). It lists every wallet that signs
in that phase and checks it can pay for its transactions:

- **What a wallet needs** = its gas budget × the chain's gas multiplier / 100 × the max fee
  per gas, plus any value it sends. That is what a node checks before accepting a transaction
  (gas limit × max fee + value), and forge sets each gas limit to its own estimate × the
  `--gas-estimate-multiplier`.
- **Gas budgets** are constants in forge's estimate units, measured on the Base Sepolia
  deployment and rounded up (`PHASE1_DEPLOYER_GAS`, `WIRING_EXECUTE_GAS`, `LIST_CURRENCY_GAS`
  in `Deploy.s.sol`; one constant per flow and wallet in `Demo.s.sol`). Phase 2 counts only the
  steps it would still send, so a re-run after a partial phase 2 asks only for what is left.
- **Max fee per gas** = `block.basefee + tx.gasprice` inside the script, i.e. 2 × base fee +
  priority fee, which is what forge signs with.
- **Multiplier**: `GAS_ESTIMATE_MULTIPLIER_<chainid>` if set, else the per-chain default: 200
  on Robinhood, 700 on Tempo, 800 on Sepolia, 130 (forge's default) elsewhere. **It must
  match the `--gas-estimate-multiplier` on the command line**; the script cannot read the
  flag. On Tempo phase 2 used 200 (`GAS_ESTIMATE_MULTIPLIER_42431=200`); the demo does not
  use the multiplier there (next point).
- **Explicit gas limits** (`fixedGas`): a transaction with its own limit costs that limit × the
  max fee, without the multiplier. On Tempo every demo call has one (`TEMPO_GAS_*` in
  `Demo.s.sol`, see "Tempo fees"), so the demo's preflight there sums those limits per wallet
  instead of using the budgets.
- **The demo's top-up counts**: before the flows, `run()` has the deployer top up each wallet
  below `DEMO_GAS_FUNDING_WEI_<chainid>`, so the deployer must also hold that value, and each
  topped-up wallet counts it as received. Single flows send no top-up.
- **On Tempo** it reads each wallet's fee-token balance (pathUSD, or `TEMPO_FEE_TOKEN` if
  set) instead of the native balance, and converts the cost from attodollars to pathUSD base
  units (6 decimals).

With `--broadcast` (or `--resume`), if any wallet is short the script reverts
`InsufficientGasFunds(phase, shortfalls)` before sending anything, naming every short wallet
with what it needs, has and misses. A dry run prints the same per-wallet lines and only
warns, so the figures can still be inspected on an unfunded wallet. The preflight checks
funds only; it does not replace the per-chain limits above (HyperEVM's small blocks,
Sepolia's transaction cap).

`script/Deploy.s.sol` deploys the v1 exchange: `ListingRegistry` (which creates the
`AssetTokenFactory`), `CashbackDistributor`, `NiaraSettlement`, `P2PEscrow`, and two test
tokens. Parameters: **fee 50 bps** (the contract's default and hard cap; the script only
checks it) and **cashback 2000 bps** (20% of the fee, `CASHBACK_BPS`), passed to the
`CashbackDistributor` constructor in phase 1, so it applies from the first block with
nothing to propose or execute. Any later change of either rate goes through the timelock.

### 1. The deployer: a Foundry keystore, never a key in `.env`

No script reads a private key or a mnemonic, and `.env` holds none. Every signer is an
encrypted Foundry keystore in `~/.foundry/keystores`, named on the command line with
`--account`; forge asks for its password when it signs.

Create a **new, dedicated** deployer used for nothing else. Either generate it straight
into a keystore (the private key is never displayed):

```bash
# Git Bash / macOS / Linux
cast wallet new ~/.foundry/keystores niara-evm-deployer
# PowerShell
cast wallet new "$env:USERPROFILE\.foundry\keystores" niara-evm-deployer
```

or import a key you generated elsewhere (hidden prompts for the key and for a password):

```bash
cast wallet import niara-evm-deployer --interactive
```

Then:

```bash
cast wallet list                                   # the keystore is there
cast wallet address --account niara-evm-deployer   # its address -> DEPLOYER_ADDRESS
```

Fund that address with each chain's gas token (test ETH on Sepolia, Base Sepolia and
Robinhood Chain, test HYPE on HyperEVM; on Tempo, pathUSD from Tempo's faucet). Copy
`.env.example` to `.env` and fill in `SEPOLIA_RPC_URL`, `BASE_SEPOLIA_RPC_URL`,
`ETHERSCAN_API_KEY` (verification only) and `DEPLOYER_ADDRESS`. `LISTING_AUTHORITY_ADDRESS` and `OPERATOR_ADDRESS` are optional and
default to the deployer; set them (each with its own keystore) to keep the roles in
distinct wallets, which `script/Demo.s.sol` requires.

**The deployer is the admin of every contract on testnet only.** On every testnet that one
key holds `DEFAULT_ADMIN_ROLE` on the `ListingRegistry`, the
`CashbackDistributor`, `NiaraSettlement` and `P2PEscrow`, plus `PAUSER_ROLE` (the shared
pause) and `TREASURY_ROLE` (protocol fees and escrow sweeps). A single key is acceptable
there because everything is a test token with no value, and it must always be stated as
such: the timelock delays what that key can change, it does not replace a second
signature.

**Mainnet uses a multisig as the admin**, never a single key (spec section 9, §9.6
"Keys": `admin` in a multisig, and no key ever on a developer laptop). The spec names
Squads, the Solana tool; on EVM the equivalent is a Safe, which is what
`TimelockedAccessControl` is designed to have as the role holder. The multisig proposes
and executes through the same timelock from its own interface. This script signs
as the admin with one keystore, so it is a testnet tool: it reverts on any mainnet chain id
and is not what a mainnet deployment would use.

### 2. Two-phase deployment (because of the real timelock)

`TimelockedAccessControl.MIN_TIMELOCK_DELAY` is 1 hour; that wait cannot be skipped, not
even on testnet (see CLAUDE.md). That is why deployment has two phases. The commands below
use `sepolia`; for another chain use its alias from the table above. The deployments are
independent and their addresses are kept apart by the chain-id suffix of the `DEPLOYED_*`
variables. Read "Network quirks" first: Sepolia and Tempo need more than these commands,
and HyperEVM needs big blocks.

**Phase 1: deploy the contracts** (the `CashbackDistributor` is constructed with
`CASHBACK_BPS`) **and propose the wiring** (`SETTLEMENT_ROLE` to `NiaraSettlement`,
`ESCROW_ROLE` to `P2PEscrow`, `LISTING_REGISTRY_ROLE` to the `ListingRegistry`,
`SETTLEMENT_OPERATOR_ROLE` to the operator, and the registry's link to `NiaraSettlement`
for the listing fee). Always run it first **without** `--broadcast` (a dry run: nothing is
sent) and read the output:

```bash
forge script script/Deploy.s.sol --rpc-url sepolia --account niara-evm-deployer
```

Only after checking the dry run, broadcast:

```bash
forge script script/Deploy.s.sol --rpc-url sepolia --account niara-evm-deployer --broadcast --verify
```

The output prints three `DEPLOYED_*_<chainid>` lines; copy them into your local `.env`.
Nothing can trade yet: without the roles, `settle` and `acceptDeal` revert, no currency
is listed, and without the settlement link no listing fee can be quoted, so no issuer
listing can be approved.

**Wait `TIMELOCK_DELAY` seconds** (1 hour by default; phase 1 prints the timestamp), then
run **phase 2**, which executes the four role grants and the settlement link, lists the
two test currencies and verifies the result (including that the deployed cashback rate is
still `CASHBACK_BPS`; phase 2 never changes it). It refuses to run early (`TimelockStillRunning`) and can simply
be run again if it stopped halfway:

```bash
forge script script/Deploy.s.sol --sig "executeWiring()" --rpc-url sepolia --account niara-evm-deployer --broadcast
```

If the listing authority is a distinct wallet, it signs the two currency listings: add its
keystore with a second `--account <name>`.

Read-only check of a finished deployment, any time:

```bash
forge script script/Deploy.s.sol --sig "verify()" --rpc-url sepolia
```

### 3. Test tokens

The deployment includes two instances of `script/tokens/TestnetMockToken.sol`:
`Niara Mock USDT (TESTNET ONLY - NO VALUE)` (`mockUSDT`, the fee token) and
`Niara Mock BRL (TESTNET ONLY - NO VALUE)` (`mockBRL`), 6 decimals each. They are **test
tokens with no value**: not USDT, not BRL, not issued by or affiliated with any stablecoin
issuer. Anyone can mint them (`mint`, up to 1,000,000 per call), which is exactly why they
can never be worth anything, and lets testers fund their own wallets.

### 4. Local simulation (no network, no broadcast)

`test/script/DeployScript.t.sol` runs both phases in-process on each supported chain id
(part of `forge test`). To run the real script entry points against a local node, start
Anvil with a supported chain id and point the script at it, without `--broadcast`:

```bash
anvil --chain-id 11155111
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545
```

### 5. Demo: three flows, six distinct wallets

With both phases complete, `script/Demo.s.sol` runs the exchange end to end as real,
traceable transactions. Every step is signed by the wallet of its role:

| Flow | Steps | Figures (test tokens) |
|---|---|---|
| 1. **Equity**, order book | issuer creates and submits `Niara Demo Equity (TEST)` → listing authority **quotes the listing fee** → issuer **pays it** (the listing is approved) → issuer requests an **issuance batch** → listing authority approves it (the registry mints to investor B) → B and A approve → operator **`settle`** → issuer **withdraws cashback** | listing fee 1,000 mock USDT (1,000,000 valuation at 10 bps); 100 shares for 10,000 mock USDT; fee 50; cashback 10 (20%) |
| 2. **Fixed income**, P2P deal | issuer creates `Niara Demo Bond 2030 (TEST)` and pays its quoted listing fee, batch issued to investor A → A **`openDeal`** (escrows 50 bonds, names B) → B **`acceptDeal`** paying mock USDT → issuer withdraws cashback | listing fee 1,000 mock USDT; 50 bonds for 5,000 mock USDT; fee 25 (paid by A, who receives the USDT); cashback 5 |
| 3. **Currency**, P2P deal | investor B **`openDeal`** buying mock BRL with mock USDT (escrows the USDT, names A) → A **`acceptDeal`** delivering the BRL | 5,500 mock BRL for 1,000 mock USDT; fee 5 (paid by A, who receives the USDT); **no cashback** |

The six roles must be **six different wallets** (the script refuses to run otherwise):
deployer/admin, listing authority, settlement operator, issuing company, investor A and
investor B. The deployer takes no part in the flows; it only tops up the other wallets'
gas (`DEMO_GAS_FUNDING_WEI`, default 0.02 of the native test token each, overridden per
chain by `DEMO_GAS_FUNDING_WEI_<chainid>`; 0 to fund them yourself). On Tempo nothing is
sent: there is no native gas token, and every wallet gets pathUSD from Tempo's faucet. The
investors take their mock USDT / mock BRL from the tokens' own faucet.

Because the listing authority and the operator are fixed at deployment, set
`LISTING_AUTHORITY_ADDRESS` and `OPERATOR_ADDRESS` to their own wallets **before phase 1**.
Create the five extra keystores the same way as the deployer's, and put their addresses
(never their keys) in `.env`:

```bash
cast wallet new ~/.foundry/keystores niara-evm-listing      # -> LISTING_AUTHORITY_ADDRESS
cast wallet new ~/.foundry/keystores niara-evm-operator     # -> OPERATOR_ADDRESS
cast wallet new ~/.foundry/keystores niara-evm-issuer       # -> DEMO_ISSUER_ADDRESS
cast wallet new ~/.foundry/keystores niara-evm-investor-a   # -> DEMO_INVESTOR_A_ADDRESS
cast wallet new ~/.foundry/keystores niara-evm-investor-b   # -> DEMO_INVESTOR_B_ADDRESS
```

Dry run first (nothing is sent, no keystore needed), then broadcast with one `--account`
per wallet; forge asks for each password:

```bash
forge script script/Demo.s.sol --rpc-url sepolia

forge script script/Demo.s.sol --rpc-url sepolia --broadcast \
  --account niara-evm-deployer --account niara-evm-listing \
  --account niara-evm-operator --account niara-evm-issuer \
  --account niara-evm-investor-a --account niara-evm-investor-b
```

Single flows: `--sig "runEquityFlow()"`, `--sig "runFixedIncomeFlow()"`,
`--sig "runCurrencyFlow()"`; the gas top-up alone: `--sig "runFundGas()"`. Each run
creates new instruments, so the demo can be repeated. `test/script/DemoScript.t.sol` runs
all of it in-process as part of `forge test`.

### 6. Full local simulation in one command

`script/LocalSimulation.s.sol` chains deploy phase 1, the timelock wait (a simulated clock
jump), phase 2 and the three demo flows in a single dry run against a local Anvil. It
refuses to run against anything that is not Anvil, and it is never broadcast:

```bash
anvil --chain-id 11155111            # or 84532, 46630, 998, 42431 for the other testnets
forge script script/LocalSimulation.s.sol --rpc-url http://127.0.0.1:8545 --skip-simulation
```

It uses Anvil's well-known development accounts as the six role wallets. A dry run proves
the scripts' logic, order and figures on each chain id; it does not exercise keystore
signing, the real one-hour wait, or a chain's own gas rules (Anvil charges Ethereum gas
everywhere: see "Network quirks").

## v1 deployments

Record of the real v1 deployments, one chain at a time, in the order Base Sepolia,
Robinhood Chain testnet, HyperEVM testnet, Tempo testnet. Each chain starts only after the
previous one's phase 1, phase 2 and demo are verified. Ethereum Sepolia is deferred from v1:
its per-transaction gas cap is below what ListingRegistry and P2PEscrow need to deploy (see
"Network quirks"), so it waits for a contract split before mainnet. None of this code
has been audited, and the two mock tokens have no value.

### PLANNED: addresses and broadcast commands (nothing broadcast)

**Everything in this subsection is PLANNED. None of it is deployed.** The addresses come
from simulations of 2026-12-18. Each one holds only while the deployer's nonce is the one
shown, and the script prints the real address when it runs. Each step on each chain needs
an explicit request, and the user runs every `--broadcast` by hand.

| Chain | Plan | Deployer nonce | PLANNED contract | PLANNED address |
|---|---|---|---|---|
| Base Sepolia (84532) | NiaraSettlement redeploy | 22 | NiaraSettlement | `0xfDEF67ED2B3b0B30e16dB4834a7Ff74eB0C5c8dE` |
| | | 23 | P2PEscrow | `0x003134CA646a56885D903bccf60036D7278d51d7` |
| Robinhood Chain testnet (46630) | NiaraSettlement redeploy | 22 | NiaraSettlement | `0xfDEF67ED2B3b0B30e16dB4834a7Ff74eB0C5c8dE` |
| | | 23 | P2PEscrow | `0x003134CA646a56885D903bccf60036D7278d51d7` |
| Tempo testnet (42431) | NiaraSettlement redeploy | 16 | NiaraSettlement | `0x1cdc41ce1b19cB2dabD07d1e413AC5736782c33F` |
| | | 17 | P2PEscrow | `0x3F1C65FDd5e5Ac347C097A1464B9e29F7bf91ad5` |
| HyperEVM testnet (998) | full v1 deployment | 1 | Mock USDT | `0x262422490d3829556aFFAC970B9B2B7D093d500B` |
| | | 2 | Mock BRL | `0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f` |
| | | 3 | ListingRegistry | `0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4` |
| | | (3) | AssetTokenFactory | `0x2C95957803a24c7aa177a323Ce605bC27eb3834b` |
| | | 4 | CashbackDistributor | `0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F` |
| | | 5 | NiaraSettlement | `0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361` |
| | | 6 | P2PEscrow | `0xEDdFc43FE0aB66af60935467dBD8fA4b232663EA` |
| | demo (factory nonces 1, 2) | | tEQTY, tBOND | `0xdD9784a2c9118c90eC43F1d908E922a454B20C51`, `0x9bC96eA2FC8C255E37B04aC45EE1DFCD9901D938` |

On HyperEVM these addresses belong to different contracts than on the other chains (see
"HyperEVM testnet: full deployment plan").

The commands are for PowerShell on Windows, where the Foundry keystores are, run from the
repository root. Each chain's block starts with its chain id. If any check prints something
else, stop.

`forge --version` says which flags apply: Windows has forge 1.7.1 today; tests and
simulations use forge 1.11.0 ("Toolchain"). A dry run (no `--broadcast`) always comes before
its broadcast. Never pass `--tempo.nonce-key`.

**Base Sepolia:** the steps in "Redeploying NiaraSettlement", "Steps".

**Robinhood Chain testnet (46630), NiaraSettlement redeploy.** The same commands with forge
1.7.1 and 1.11.0. Before phase 2, stop the engine's robinhood-testnet worker, and make sure
no match is pending or settling.

```powershell
cast chain-id --rpc-url robinhood_testnet                                            # must print 46630
cast nonce 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url robinhood_testnet    # 22: the planned addresses hold
cast balance --ether 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url robinhood_testnet   # 0.00537 on 2026-12-18; phase 1 needs 0.00024
forge script script/RedeploySettlement.s.sol --sig "run(uint256)" 46630 --rpc-url robinhood_testnet --account niara-evm-deployer --gas-estimate-multiplier 200
forge script script/RedeploySettlement.s.sol --sig "run(uint256)" 46630 --rpc-url robinhood_testnet --account niara-evm-deployer --gas-estimate-multiplier 200 --broadcast --slow
# Copy the two REDEPLOYED_*_46630 lines it prints into .env. Wait until the timestamp it prints.
forge script script/RedeploySettlement.s.sol --sig "executeRedeploy(uint256)" 46630 --rpc-url robinhood_testnet --account niara-evm-deployer --gas-estimate-multiplier 200
forge script script/RedeploySettlement.s.sol --sig "executeRedeploy(uint256)" 46630 --rpc-url robinhood_testnet --account niara-evm-deployer --gas-estimate-multiplier 200 --broadcast --slow
forge script script/RedeploySettlement.s.sol --sig "verify(uint256)" 46630 --rpc-url robinhood_testnet
# Move the two addresses into DEPLOYED_SETTLEMENT_ADDRESS_46630 / DEPLOYED_ESCROW_ADDRESS_46630 and empty the REDEPLOYED_ lines.
forge script script/Deploy.s.sol --sig "verify()" --rpc-url robinhood_testnet
```

**Tempo testnet (42431), NiaraSettlement redeploy.** Fees are in pathUSD, and the
multiplier for phase 1 depends on the forge version. The local `.env` sets
`GAS_ESTIMATE_MULTIPLIER_42431=200`; a value set in the session overrides it. Before phase
2, stop the engine's tempo-testnet worker.

```powershell
cast chain-id --rpc-url tempo_testnet                                                # must print 42431
cast nonce 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url tempo_testnet        # 16: the planned addresses hold
cast call 0x20C0000000000000000000000000000000000000 "balanceOf(address)(uint256)" 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url tempo_testnet   # pathUSD, 6 decimals
# Phase 1. forge 1.7.1: 700, as below. forge 1.11.0: put 200 in both places instead.
$env:GAS_ESTIMATE_MULTIPLIER_42431 = "700"
forge script script/RedeploySettlement.s.sol --sig "run(uint256)" 42431 --rpc-url tempo_testnet --account niara-evm-deployer --gas-estimate-multiplier 700
forge script script/RedeploySettlement.s.sol --sig "run(uint256)" 42431 --rpc-url tempo_testnet --account niara-evm-deployer --gas-estimate-multiplier 700 --broadcast --slow
# Copy the two REDEPLOYED_*_42431 lines into .env. Wait until the timestamp it prints.
# Phase 2, 200 with either version. In the dry run every executeGrantRole needs a limit of at least 300,000.
$env:GAS_ESTIMATE_MULTIPLIER_42431 = "200"
forge script script/RedeploySettlement.s.sol --sig "executeRedeploy(uint256)" 42431 --rpc-url tempo_testnet --account niara-evm-deployer --gas-estimate-multiplier 200
forge script script/RedeploySettlement.s.sol --sig "executeRedeploy(uint256)" 42431 --rpc-url tempo_testnet --account niara-evm-deployer --gas-estimate-multiplier 200 --broadcast --slow
forge script script/RedeploySettlement.s.sol --sig "verify(uint256)" 42431 --rpc-url tempo_testnet
# Move the two addresses into DEPLOYED_SETTLEMENT_ADDRESS_42431 / DEPLOYED_ESCROW_ADDRESS_42431 and empty the REDEPLOYED_ lines.
forge script script/Deploy.s.sol --sig "verify()" --rpc-url tempo_testnet
```

**HyperEVM testnet (998), full v1 deployment.** Read "HyperEVM testnet: full deployment
plan" first. With forge 1.11.0, add `--disable-block-gas-limit` to both phase 1 commands;
forge 1.7.1 needs nothing extra. The multiplier is forge's default, 130.

```powershell
cast chain-id --rpc-url hyperevm_testnet                                             # must print 998
cast nonce 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url hyperevm_testnet     # 1: the planned addresses hold
cast balance --ether 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url hyperevm_testnet   # 0.0081978 on 2026-12-18
Invoke-RestMethod -Method Post -Uri https://api.hyperliquid-testnet.xyz/info -ContentType 'application/json' -Body '{"type":"userRole","user":"0x7667C862d1586D3D15298d38a7a8FBD7afC214c3"}'   # must be "user", "missing" today
# Big blocks on: steps 1 to 4 of "HyperEVM big blocks" ("Network quirks"), then:
cast rpc eth_usingBigBlocks 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url hyperevm_testnet   # must print true
forge script script/Deploy.s.sol --rpc-url hyperevm_testnet --account niara-evm-deployer
forge script script/Deploy.s.sol --rpc-url hyperevm_testnet --account niara-evm-deployer --broadcast
# Copy the three DEPLOYED_*_998 lines it prints into .env. Then big blocks off:
forge script script/hyperevm/BigBlocks.s.sol --sig "runDisable()"
# ...steps 2 to 4 of "HyperEVM big blocks" again; eth_usingBigBlocks must print false.
# The listing authority signs in phase 2 and holds 0 HYPE: it needs at least 0.0000572.
cast send 0x488dA5CDD3cB6A32C37c3d310a252520da493FAa --value 0.0001ether --rpc-url hyperevm_testnet --account niara-evm-deployer
# Wait until the timestamp phase 1 printed.
forge script script/Deploy.s.sol --sig "executeWiring()" --rpc-url hyperevm_testnet --account niara-evm-deployer --account niara-evm-listing
forge script script/Deploy.s.sol --sig "executeWiring()" --rpc-url hyperevm_testnet --account niara-evm-deployer --account niara-evm-listing --broadcast
forge script script/Deploy.s.sol --sig "verify()" --rpc-url hyperevm_testnet
# Demo: tops up the five wallets to DEMO_GAS_FUNDING_WEI_998, then lists tEQTY and tBOND and runs the three flows.
forge script script/Demo.s.sol --rpc-url hyperevm_testnet
forge script script/Demo.s.sol --rpc-url hyperevm_testnet --broadcast --account niara-evm-deployer --account niara-evm-listing --account niara-evm-operator --account niara-evm-issuer --account niara-evm-investor-a --account niara-evm-investor-b
```

After each chain, the engine and database changes are in "Redeploying NiaraSettlement",
"Consequences", and for HyperEVM in "What the engine needs on 998". The records of what was
actually sent go below, under the chain's own heading, only once the chain has broadcast and
been verified.

### Build provenance

The commit each deployed contract was built from, checked on 2026-12-18. The evidence is
the broadcast records (`broadcast/`, git-ignored, kept locally) and the git history. A
record's `commit` field is the HEAD forge saw when it broadcast. Its transaction hashes are
the ones in the tables below, and a transaction hash covers its calldata, so the creation
code in a record is the code that was mined.

| Chain | Phase 1 record | HEAD at broadcast | Contract sources |
|---|---|---|---|
| Base Sepolia | `broadcast/Deploy.s.sol/84532/run-1794790327424.json` | `8e707f8` | `src/` and `script/tokens/` as of `5db9f03` |
| Robinhood Chain testnet | `broadcast/Deploy.s.sol/46630/run-1794796315955.json` | `4741693` | the same |
| Tempo testnet | `broadcast/Deploy.s.sol/42431/run-1794829435399.json` | `771f923` | the same |

- `5db9f03` is the last commit to touch `src/` before these deployments. `git diff` from
  it to each recorded HEAD, and to `ffbfa68`, is empty for `src/`, `script/tokens/`, `lib/`
  and `remappings.txt`. `foundry.toml` differs only in `fs_permissions`, which does not
  reach the compiler.
- In each record, the creation code of all six `CREATE` transactions (both mocks,
  ListingRegistry, CashbackDistributor, NiaraSettlement, P2PEscrow) is byte-identical to a
  build of `ffbfa68` (solc 0.8.24, 200 optimizer runs, no via-IR), CBOR metadata included,
  followed only by the constructor arguments. The metadata hash covers the content of every
  source file, so the code was compiled from exactly these sources, with no uncommitted edit.
- The ListingRegistry's constructor creates the AssetTokenFactory, and the factory creates
  the demo instruments, so their code is part of the ListingRegistry creation code checked
  above. Phase 2 and the demos create no protocol contract.
- The NiaraSettlement on these three chains predates the settlement deadline (`1f433db`):
  its `settle` takes no deadline.

### Base Sepolia (84532)

**Status:** phase 1 done (2026-11-16 00:51:59 to 00:52:07 UTC, blocks 59342255 to
59342292) phase 2 done (blocks 59360951 to 59362038) and the demo done (blocks 59364460 to
59364592). All three verified; Base Sepolia is complete.

Signed by the deployer `0x7667C862d1586D3D15298d38a7a8FBD7afC214c3`, which is the admin
of every contract. Phase 1 made 11 transactions and used 12,057,706 gas, for
0.0000604 ETH at about 0.005 gwei.

| Contract | Address |
|---|---|
| ListingRegistry | [`0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f`](https://sepolia.basescan.org/address/0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f) |
| AssetTokenFactory (created by the registry) | [`0x826CAb7424a6D81184BfD83e2Be828cC8834E5d4`](https://sepolia.basescan.org/address/0x826CAb7424a6D81184BfD83e2Be828cC8834E5d4) |
| CashbackDistributor | [`0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4`](https://sepolia.basescan.org/address/0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4) |
| NiaraSettlement | [`0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F`](https://sepolia.basescan.org/address/0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F) |
| P2PEscrow | [`0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361`](https://sepolia.basescan.org/address/0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361) |
| Mock USDT (test token, no value; fee token) | [`0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457`](https://sepolia.basescan.org/address/0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457) |
| Mock BRL (test token, no value) | [`0x262422490d3829556aFFAC970B9B2B7D093d500B`](https://sepolia.basescan.org/address/0x262422490d3829556aFFAC970B9B2B7D093d500B) |

Phase 1 transactions:

| # | Action | Gas | Transaction |
|---|---|---|---|
| 1 | Create mock USDT | 662,844 | [`0x9e8019…6db85c`](https://sepolia.basescan.org/tx/0x9e801919c9e9b81df4d48fac8adcd3c8226a35fabf968ee15e43c8d5256db85c) |
| 2 | Create mock BRL | 662,820 | [`0xa53a1c…f53770`](https://sepolia.basescan.org/tx/0xa53a1ce77220afab63d0e70080b4e61fb83379c658349c21cd9af3f65df53770) |
| 3 | Create ListingRegistry (and its AssetTokenFactory) | 4,051,011 | [`0xa6d74a…6d2a6`](https://sepolia.basescan.org/tx/0xa6d74a9553aeb56962cfbae53b900992c866653f88d8d29a992333bcb5e6d2a6) |
| 4 | Create CashbackDistributor | 1,805,264 | [`0xdf0b5c…d66e0`](https://sepolia.basescan.org/tx/0xdf0b5c0f829b6697cf200cd349c27c9f9c27bfcb1b0c7f3a14c0f8e0e16d66e0) |
| 5 | Create NiaraSettlement | 1,805,066 | [`0x382175…e1c`](https://sepolia.basescan.org/tx/0x382175c214bc6aeeef0f371e630e7587140ccf962a4762818cef3b8025aeff1c) |
| 6 | Create P2PEscrow | 2,802,608 | [`0x4334ae…fdf07`](https://sepolia.basescan.org/tx/0x4334ae43cb25b619c8af3e217d4823001eab49138c374cde487bee43607fdf07) |
| 7 | Propose `SETTLEMENT_ROLE` → NiaraSettlement (distributor) | 53,210 | [`0xf492cf…c497`](https://sepolia.basescan.org/tx/0xf492cfd874fa690794f8a866b272369260a15a657b3104533842c7e3c927c497) |
| 8 | Propose `ESCROW_ROLE` → P2PEscrow (distributor) | 53,210 | [`0x5f22ec…2949`](https://sepolia.basescan.org/tx/0x5f22ec02d7b0979c2f9de7ed8ec7ab3cfb95f835c0e33bf33d49ca3940012949) |
| 9 | Propose `LISTING_REGISTRY_ROLE` → ListingRegistry (distributor) | 53,198 | [`0xbe9835…5da4`](https://sepolia.basescan.org/tx/0xbe98353b6afdcadcdc8327b9d7f7ba41de273f07f0e5198acfb21432ee1a5da4) |
| 10 | Propose `SETTLEMENT_OPERATOR_ROLE` → operator (settlement) | 53,254 | [`0x830474…ecca`](https://sepolia.basescan.org/tx/0x8304748f15c61732656f08f19f2f941bc95097d09e46f953a25bfbc1f837ecca) |
| 11 | Propose `setSettlement` → NiaraSettlement (registry) | 55,221 | [`0x740054…e9ab`](https://sepolia.basescan.org/tx/0x74005480d672c3d1fa3cc7cb6d26d5a7ea6178ff500b0c1c85bfb8f61c49e9ab) |

**Checked after phase 1 with read-only calls (2026-11-16):**
- All 11 receipts succeeded and were sent from the deployer, whose nonce is now 11.
- All seven addresses hold code.
- The contracts point to each other as expected: the registry's factory; the registry in
  the distributor, settlement and escrow; the distributor and fee token (mock USDT) in the
  settlement; the settlement in the escrow.
- Parameters: fee 50 bps (cap 50), cashback 2000 bps, timelock 3600 s on all four
  contracts, protocol not paused. Both mocks use 6 decimals and have zero supply.
- Roles:
  - The deployer holds `DEFAULT_ADMIN_ROLE` on all four contracts, `PAUSER_ROLE` on the
    registry, and `TREASURY_ROLE` on the distributor and the escrow.
  - The listing authority `0x488dA5CDD3cB6A32C37c3d310a252520da493FAa` holds
    `LISTING_AUTHORITY_ROLE`; the deployer does not.
  - Neither the listing authority nor the operator holds admin anywhere.
- The four role grants and `ListingRegistry.settlement` are still unset, as expected
  before phase 2.
- All five proposals are pending. The latest one becomes executable at
  **1794793927 (2026-11-16 01:52:07 UTC)**. The script's log printed 1794793911; that was
  the timestamp of its local simulation, so the on-chain value is the one that counts.

#### Phase 2 (2026-11-16)

Run in two attempts. The first executed the five proposals (signed by the deployer) and
then failed on the currency listings with `insufficient funds ... have 0`: the listing
authority wallet had no ETH, and the dry-run estimate does not flag that. The deployer then
sent it 0.0002 ETH by hand and the script was run again. It skips what is already done, so it
only sent the two listings. Nothing was left half-applied.

| # | Action | Gas | Transaction |
|---|---|---|---|
| 1 | Execute `SETTLEMENT_ROLE` → NiaraSettlement (distributor) | 53397 | [`0x54f206…c7a9d7`](https://sepolia.basescan.org/tx/0x54f206dd66560c12c2583b540b9d78c548e9307872767173f6ef238356c7a9d7) |
| 2 | Execute `ESCROW_ROLE` → P2PEscrow (distributor) | 53397 | [`0x7208c7…1ce107`](https://sepolia.basescan.org/tx/0x7208c72c12eb9e4b4506b78811b15a32355d06bb73ddd94a9a109abccc1ce107) |
| 3 | Execute `LISTING_REGISTRY_ROLE` → ListingRegistry (distributor) | 53385 | [`0x78e704…c8ad37`](https://sepolia.basescan.org/tx/0x78e704b4428145193e646cdfc682591853f1ad0f103341d16e3318e96ec8ad37) |
| 4 | Execute `SETTLEMENT_OPERATOR_ROLE` → operator (settlement) | 53419 | [`0xddbf77…d044b0`](https://sepolia.basescan.org/tx/0xddbf77cc9ba97e191f69bef2cf04e22052d294a462c35105ef18f47ee1d044b0) |
| 5 | Execute `setSettlement` → NiaraSettlement (registry) | 52986 | [`0xdcceb6…fb55c6`](https://sepolia.basescan.org/tx/0xdcceb6497b4f4c9daee1c8710669eeaae3af799358e50549e16c6567edfb55c6) |
| 6 | Deployer sends 0.0002 ETH to the listing authority (manual `cast send`, see below) | 21000 | [`0xf7ba23…ca5143`](https://sepolia.basescan.org/tx/0xf7ba23e20c5476a968e3571e99d62906fe576496133751c45799ae9e5bca5143) |
| 7 | List mock USDT as an Approved Currency (listing authority) | 80464 | [`0x21b0cf…b9a2ce`](https://sepolia.basescan.org/tx/0x21b0cf69b3b8eef6f7ac089d5ac2c57c9376b0ae8a9d06de87abc24a69b9a2ce) |
| 8 | List mock BRL as an Approved Currency (listing authority) | 80464 | [`0x47f400…01ee88`](https://sepolia.basescan.org/tx/0x47f400928b97abbb343dd337bc5bd21995926d3a4a42fa87f305ff9b0d01ee88) |

**Checked after phase 2 with read-only calls (2026-11-16):**
- All 8 receipts succeeded. Nonces: deployer 17 (11 + 5 + 1), listing authority 2.
- `SETTLEMENT_ROLE`, `ESCROW_ROLE` and `LISTING_REGISTRY_ROLE` on the distributor and
  `SETTLEMENT_OPERATOR_ROLE` on the settlement are held by NiaraSettlement, P2PEscrow,
  ListingRegistry and the operator respectively. `ListingRegistry.settlement` is
  NiaraSettlement.
- Mock USDT and mock BRL are Approved Currencies (the script's own `verify()` check below confirms it).
- Admin is still only the deployer on all four contracts (neither the listing authority nor
  the operator holds it).
- `forge script script/Deploy.s.sol --sig "verify()"` (read-only) passes: "Deployment
  verified on Base Sepolia".
- Balances afterwards: deployer 0.00374 ETH, listing authority 0.000199 ETH, operator 0.

#### Demo (2026-11-16 02:06:00 to 02:06:27 UTC)

`script/Demo.s.sol`, all three flows in one run: 38 transactions, 4,611,095 gas,
0.0000231 ETH. Each step is signed by the wallet of its role. Instruments created (test
tokens, no value):

| Instrument | Address |
|---|---|
| Niara Demo Equity (TEST) | [`0x0f1c771c8943cD7EC2b4c654CEea49B41336bDD7`](https://sepolia.basescan.org/address/0x0f1c771c8943cD7EC2b4c654CEea49B41336bDD7) |
| Niara Demo Bond 2030 (TEST) | [`0x4b6999CF049b05e23202e85bdF936edeBe77B5b2`](https://sepolia.basescan.org/address/0x4b6999CF049b05e23202e85bdF936edeBe77B5b2) |

| # | Step | Signed by | Gas | Transaction |
|---|---|---|---|---|
| | **Gas top-up (deployer)** | | | |
| 1 | Top-up to listing authority | deployer | 21,000 | [`0x3b61be…242d85`](https://sepolia.basescan.org/tx/0x3b61be50b3225b79c5124497bda58ff1c0ee444c08046633e6c6bf74bd242d85) |
| 2 | Top-up to operator | deployer | 21,000 | [`0x9f2545…a763f7`](https://sepolia.basescan.org/tx/0x9f2545974519697b53072973d81bb78e06469014ff378a08e5a37a3035a763f7) |
| 3 | Top-up to issuer | deployer | 21,000 | [`0x2e4ae1…385ab9`](https://sepolia.basescan.org/tx/0x2e4ae1d6c2652a56b0dca6ce3616c3dd7e475f120eff6f2c6ab6d312df385ab9) |
| 4 | Top-up to investor A | deployer | 21,000 | [`0xd21aa6…f7ecd4`](https://sepolia.basescan.org/tx/0xd21aa664c7a0845dbc1e2b9ae34dd8f11c63b00aa3d5f020b5a7aac524f7ecd4) |
| 5 | Top-up to investor B | deployer | 21,000 | [`0xb3d7f2…aa0022`](https://sepolia.basescan.org/tx/0xb3d7f22eb265e49441e7fdd574b44cb487ac6548ee214cf013dfe64170aa0022) |
| | **Flow 1: equity, order book** | | | |
| 6 | `createAssetToken` (equity) | issuer | 662,876 | [`0xe03015…cbfe9c`](https://sepolia.basescan.org/tx/0xe03015cb84d4985e57a892f66a3a367fe39c5166f62a1cba1dd793de4fcbfe9c) |
| 7 | `submitListing` | issuer | 104,182 | [`0x7f1b6e…739a3b`](https://sepolia.basescan.org/tx/0x7f1b6eb61a32baf5a6669c471909ddfa9123b0c712f68b7da5f0a4d0c4739a3b) |
| 8 | `quoteListing` (1,000 mock USDT) | listing authority | 111,135 | [`0x8d6a40…858e74`](https://sepolia.basescan.org/tx/0x8d6a40acce43c0ceb76733de9c5c70afdb78d3eef8cff3977c62c6aa64858e74) |
| 9 | mock USDT faucet `mint` | issuer | 68,890 | [`0x72d37f…aef55b`](https://sepolia.basescan.org/tx/0x72d37f714db4b07fde1c5497cd55f80493f797854ec509ac0718c341beaef55b) |
| 10 | mock USDT `approve` | issuer | 46,331 | [`0xe0d7e3…ca129b`](https://sepolia.basescan.org/tx/0xe0d7e394f8fc8a50f0288d3cae9e5ff3eaf61644d23bb067b3f1748692ca129b) |
| 11 | `payListingFee` (listing approved) | issuer | 184,565 | [`0x1e5a38…351f3f`](https://sepolia.basescan.org/tx/0x1e5a384c9f3d4776aa4eac21f3d2f0978dac28399839d22f0aeb5fbea5351f3f) |
| 12 | `requestIssuance` (batch 1) | issuer | 122,504 | [`0xeb2b93…12c7bc`](https://sepolia.basescan.org/tx/0xeb2b93d24b85e9c82533c34e5ff70af82a3d3d3463212a763daf5f198812c7bc) |
| 13 | `approveIssuance` (1,000 shares minted to investor B) | listing authority | 95,064 | [`0xcf20f7…cc3842`](https://sepolia.basescan.org/tx/0xcf20f7a8672d89d8b3a4075d8bfaa2242588495b2331ecb26e18293c9ccc3842) |
| 14 | equity `approve` for NiaraSettlement | investor B | 46,424 | [`0x110995…0e7ff1`](https://sepolia.basescan.org/tx/0x1109951377ee7b46b1dbb1813b7ece5dda89603c6bd6f2519cfd4da34a0e7ff1) |
| 15 | mock USDT faucet `mint` | investor A | 51,802 | [`0xd376a4…f037cb`](https://sepolia.basescan.org/tx/0xd376a4f322517c61337069a9f441dbd7fc9a4e9e0beeea89f692c315cdf037cb) |
| 16 | mock USDT `approve` | investor A | 46,343 | [`0x4bb29f…88ef3c`](https://sepolia.basescan.org/tx/0x4bb29f91c5d908ce8f33a2c374163cb0b28071346f54d2eda6933ed0fb88ef3c) |
| 17 | **`settle`** (100 shares for 10,000 mock USDT, fee 50) | operator | 204,428 | [`0x3437cf…572cab`](https://sepolia.basescan.org/tx/0x3437cf57a77b2f16bacf1bb0e9fa1f90fb4c9b5196c20275c4281c79ee572cab) |
| 18 | cashback `withdraw` (10 mock USDT) | issuer | 78,071 | [`0x9dcfe3…1a3686`](https://sepolia.basescan.org/tx/0x9dcfe31745179c8ab4a53c4fb2c85fd1859aeeca01708f646ef4198a101a3686) |
| | **Flow 2: fixed income, P2P deal** | | | |
| 19 | `createAssetToken` (bond) | issuer | 662,924 | [`0x04a6ff…32ccf8`](https://sepolia.basescan.org/tx/0x04a6ff5e627ac48c0502d87a57d1b304fc74edfa7e87d40b0afe0aee5f32ccf8) |
| 20 | `submitListing` | issuer | 104,182 | [`0xee40e1…08847a`](https://sepolia.basescan.org/tx/0xee40e1b7e03edffabc94992c8caec27f47ff95e961b2d09ad8a11c10ac08847a) |
| 21 | `quoteListing` (1,000 mock USDT) | listing authority | 111,135 | [`0x5b9464…d997e6`](https://sepolia.basescan.org/tx/0x5b9464bf6ae7f8106ec209bf8ee8377cdc22f908bc21cfb1a937460a8fd997e6) |
| 22 | mock USDT faucet `mint` | issuer | 34,690 | [`0x265e0f…84852c`](https://sepolia.basescan.org/tx/0x265e0fd6820397a105a17bb710ee1903271daacf2a8d44d1e73e59defb84852c) |
| 23 | mock USDT `approve` | issuer | 46,331 | [`0x55eea1…a47d77`](https://sepolia.basescan.org/tx/0x55eea14d8aa9f6365c77c58d8d48d1ff7c480f34550dbd2a1c692dd9cea47d77) |
| 24 | `payListingFee` (listing approved) | issuer | 138,065 | [`0x5fed93…33a1f0`](https://sepolia.basescan.org/tx/0x5fed93e727b8f6d0727f32efe1e2f2b9f6fc01f1dafaad9eb337b5fd6c33a1f0) |
| 25 | `requestIssuance` (batch 1) | issuer | 122,504 | [`0x87903c…d9a72c`](https://sepolia.basescan.org/tx/0x87903cc736f0d4396696222577ffce81b4ab260055e8ac752a2895d7bdd9a72c) |
| 26 | `approveIssuance` (500 bonds minted to investor A) | listing authority | 95,064 | [`0xe786ee…9911d0`](https://sepolia.basescan.org/tx/0xe786eed7a218116741fbd7f553b10ab5c79eb5d5c025bfbc587ef456709911d0) |
| 27 | bond `approve` for P2PEscrow | investor A | 46,424 | [`0x7dc009…29c62f`](https://sepolia.basescan.org/tx/0x7dc009b87dac1b28bd863472d43a32f831489d549375afc27276a9b24629c62f) |
| 28 | **`openDeal`** (escrows 50 bonds) | investor A | 310,348 | [`0x5711af…514069`](https://sepolia.basescan.org/tx/0x5711af01a7fc09c14c6158f2953309f602c1b6e19066092420bfad6e3f514069) |
| 29 | mock USDT faucet `mint` | investor B | 34,702 | [`0xab753c…f44675`](https://sepolia.basescan.org/tx/0xab753c324f64db21c4b9b2e85101ebf0388c56eeba516f732c98b3911ff44675) |
| 30 | mock USDT `approve` | investor B | 46,343 | [`0xdaf13e…2ef600`](https://sepolia.basescan.org/tx/0xdaf13e4958c35a51d62be433e241b3c17232a3beb188c245783e842fd02ef600) |
| 31 | **`acceptDeal`** (pays 5,000 mock USDT, fee 25) | investor B | 205,858 | [`0xbc8c2e…7381d4`](https://sepolia.basescan.org/tx/0xbc8c2e66203ad8523c1a49730d5d02cafbaa98bc5e540f63f5b0895b337381d4) |
| 32 | cashback `withdraw` (5 mock USDT) | issuer | 60,971 | [`0x271676…1d4203`](https://sepolia.basescan.org/tx/0x2716769e1910a504cac5eb6fcec0cb1cc59b4689770ac0b3418af2dd211d4203) |
| | **Flow 3: currency, P2P deal** | | | |
| 33 | mock USDT faucet `mint` | investor B | 34,690 | [`0xd36e9b…8ac664`](https://sepolia.basescan.org/tx/0xd36e9bab355a393f8f9a9169ba2ff132926171c3f7610240d61ee6dfd38ac664) |
| 34 | mock USDT `approve` | investor B | 46,331 | [`0xce4075…bc6ad8`](https://sepolia.basescan.org/tx/0xce40755d4e5a4408c04b824a938fb0fe168db73e19af30d8a6c04a376cbc6ad8) |
| 35 | **`openDeal`** (escrows 1,000 mock USDT) | investor B | 310,353 | [`0x4ac84d…6b7d37`](https://sepolia.basescan.org/tx/0x4ac84d2d6220c2fb7a632173bf571f734e339a1cd037f14a280c194b436b7d37) |
| 36 | mock BRL faucet `mint` | investor A | 68,902 | [`0xbff517…c65266`](https://sepolia.basescan.org/tx/0xbff517683f428184e523a9babba17f6817dc56dc5f48356dcd80eb8dc2c65266) |
| 37 | mock BRL `approve` | investor A | 46,343 | [`0x92c10c…335688`](https://sepolia.basescan.org/tx/0x92c10c5fca04ad5f2dfbc246032100f97d1ec2ae97a885f5ccb96ff1f9335688) |
| 38 | **`acceptDeal`** (delivers 5,500 mock BRL, fee 5) | investor A | 157,320 | [`0x437b86…a8f550`](https://sepolia.basescan.org/tx/0x437b86a78062fdc979f69202041b83f6af47853a8212305184d4c168a4a8f550) |

**Checked after the demo with read-only calls (2026-11-16):**
- All 38 receipts succeeded.
- Equity: supply 1,000; investor A holds 100 (bought), investor B 900.
- Bond: supply 500; investor A holds 450, investor B 50 (bought through the deal); nothing
  left in the escrow.
- Mock USDT: investor A 5,970 (4,975 from the bond deal + 995 from the currency deal),
  investor B 9,950 (from the equity sale), issuer 15 (cashback 10 + 5).
- Mock BRL: investor B 5,500 (bought), investor A 0.
- CashbackDistributor holds 2,065 mock USDT, all protocol balance: listing fees 2,000 +
  fees 80 (50 + 25 + 5) − cashback 15. No cashback left unwithdrawn.
- P2PEscrow `totalEscrowed` is 0 for mock USDT, mock BRL and the bond: both deals closed.

### Robinhood Chain testnet (46630)

**Status:** phase 1 done (2026-11-16 02:31:28 to 02:31:53 UTC, blocks 153889845 to
153890014), phase 2 done (blocks 154000423 to 154000482) and the demo done (blocks 154009887
to 154010366). All three verified; Robinhood Chain testnet is complete.

Signed by the deployer `0x7667C862d1586D3D15298d38a7a8FBD7afC214c3` with
`--gas-estimate-multiplier 200`; the gas preflight passed (needs 0.00052 ETH, had 0.007). 11
transactions, 12,057,706 gas, 0.000121 ETH at 0.01 gwei. The addresses are the same as on
Base Sepolia, because the deployer's nonces were the same (0 to 10) on both chains.

Robinhood charged exactly the Ethereum gas, the same 12,057,706 as Base Sepolia: the L1 data
component measured with `eth_estimateGas` on 2026-11-15 (~+8%, see "Network quirks") did not
show up in these receipts. The 200 multiplier was still what forge used for the gas limits.
Forge also warned that the RPC may not support EIP-3855 (`PUSH0`); every contract deployed and
answers calls, so the warning did not apply.

| Contract | Address |
|---|---|
| ListingRegistry | [`0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f`](https://explorer.testnet.chain.robinhood.com/address/0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f) |
| AssetTokenFactory (created by the registry) | [`0x826CAb7424a6D81184BfD83e2Be828cC8834E5d4`](https://explorer.testnet.chain.robinhood.com/address/0x826CAb7424a6D81184BfD83e2Be828cC8834E5d4) |
| CashbackDistributor | [`0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4`](https://explorer.testnet.chain.robinhood.com/address/0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4) |
| NiaraSettlement | [`0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F`](https://explorer.testnet.chain.robinhood.com/address/0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F) |
| P2PEscrow | [`0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361`](https://explorer.testnet.chain.robinhood.com/address/0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361) |
| Mock USDT (test token, no value; fee token) | [`0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457`](https://explorer.testnet.chain.robinhood.com/address/0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457) |
| Mock BRL (test token, no value) | [`0x262422490d3829556aFFAC970B9B2B7D093d500B`](https://explorer.testnet.chain.robinhood.com/address/0x262422490d3829556aFFAC970B9B2B7D093d500B) |

Phase 1 transactions:

| # | Action | Gas | Transaction |
|---|---|---|---|
| 1 | Create mock USDT | 662,844 | [`0x23e54c…ef4ee0`](https://explorer.testnet.chain.robinhood.com/tx/0x23e54c3fbaf91ad9f0e9bbd27c416951e23b3ec27147a6bb8b2089e10aef4ee0) |
| 2 | Create mock BRL | 662,820 | [`0xc3ff13…c6a6a8`](https://explorer.testnet.chain.robinhood.com/tx/0xc3ff1373d28c6a8f4e0f7feed8826013f72d8c6bc0c6e3ab6da7acc9adc6a6a8) |
| 3 | Create ListingRegistry (and its AssetTokenFactory) | 4,051,011 | [`0xb52b6a…98b6b9`](https://explorer.testnet.chain.robinhood.com/tx/0xb52b6a5edf9d4339961ab4da356d035b33160cd030a22ec29096b0da5c98b6b9) |
| 4 | Create CashbackDistributor | 1,805,264 | [`0x0a8914…bfc455`](https://explorer.testnet.chain.robinhood.com/tx/0x0a89145c309199dbbc3e94f3cb0d5af55d5e89a69403e4999156453cb5bfc455) |
| 5 | Create NiaraSettlement | 1,805,066 | [`0x38c417…534a23`](https://explorer.testnet.chain.robinhood.com/tx/0x38c417247e4dceee75506da2c59278cb21d3f7a606219d31903eb6169f534a23) |
| 6 | Create P2PEscrow | 2,802,608 | [`0x447b22…4f1402`](https://explorer.testnet.chain.robinhood.com/tx/0x447b221ae31c6311c5dd531fe306ffc550c2c965676fd583690691eb334f1402) |
| 7 | Propose `SETTLEMENT_ROLE` → NiaraSettlement (distributor) | 53,210 | [`0x51772b…d7d87f`](https://explorer.testnet.chain.robinhood.com/tx/0x51772bd57a293343d2379a417b0312a442740bd970e082028d7332683ed7d87f) |
| 8 | Propose `ESCROW_ROLE` → P2PEscrow (distributor) | 53,210 | [`0xb48967…653101`](https://explorer.testnet.chain.robinhood.com/tx/0xb48967b93a805bb12bed4d8fc36e51cb2a5369cff9391d404051729388653101) |
| 9 | Propose `LISTING_REGISTRY_ROLE` → ListingRegistry (distributor) | 53,198 | [`0x40040c…d47006`](https://explorer.testnet.chain.robinhood.com/tx/0x40040cf9d60756e8497d417674cd4f422a98fbe26fa36c77038048ce19d47006) |
| 10 | Propose `SETTLEMENT_OPERATOR_ROLE` → operator (settlement) | 53,254 | [`0xe06a5f…46adb9`](https://explorer.testnet.chain.robinhood.com/tx/0xe06a5f27a4ac254ad3c63e8e0b9bbd0ea511c38a2d6038e497938a804546adb9) |
| 11 | Propose `setSettlement` → NiaraSettlement (registry) | 55,221 | [`0xc1cf97…746bbd`](https://explorer.testnet.chain.robinhood.com/tx/0xc1cf976a321d4df1b710a3610a9d269672279488eb51f28221348d5988746bbd) |
| 12 | Deployer sends 0.0002 ETH to the listing authority for phase 2 (manual `cast send`) | 21,000 | [`0xf2e4b4…8dda06`](https://explorer.testnet.chain.robinhood.com/tx/0xf2e4b42e4370fd8893f2ae503d96212d3a462c216ecc96e3626c275f648dda06) |

**Checked after phase 1 with read-only calls (2026-11-16):** the same checks as on Base
Sepolia, with the same results.
- All 11 receipts succeeded and were sent from the deployer. Its nonce is now 12 (11 plus
  the top-up to the listing authority).
- All seven addresses hold code, and the contracts point to each other as expected.
- Parameters: fee 50 bps (cap 50), cashback 2000 bps, timelock 3600 s, not paused.
- Roles: the deployer is admin of all four contracts, pauser and treasury; the listing
  authority holds `LISTING_AUTHORITY_ROLE`; no other admin.
- The four grants and the registry's settlement link are still unset, as expected.
- The five proposals are pending; the latest becomes executable at **1794799913
  (2026-11-16 03:31:53 UTC)**. The script printed 1794799880, its simulation's timestamp.
- The listing authority holds 0.0002 ETH, and a dry run of phase 2 passes the gas
  preflight for both wallets (deployer needs 0.000015 ETH, listing authority 0.0000088 ETH).

#### Phase 2 (2026-11-16 08:21:29 to 08:21:41 UTC)

One run, `--gas-estimate-multiplier 200`. The gas preflight passed for both wallets
(the listing authority had been funded with 0.0002 ETH beforehand, transaction 12 above).

| # | Action | Gas | Transaction |
|---|---|---|---|
| 1 | Execute `SETTLEMENT_ROLE` → NiaraSettlement (distributor) | 53,397 | [`0x34e529…b95915`](https://explorer.testnet.chain.robinhood.com/tx/0x34e529b4bdc5b54dbf503b5555009d20675ccbf39d2892b3221242b94cb95915) |
| 2 | Execute `ESCROW_ROLE` → P2PEscrow (distributor) | 53,397 | [`0x577d8f…2d22c6`](https://explorer.testnet.chain.robinhood.com/tx/0x577d8f3e759a0fe9951aee1b9ef2f00637364dc415d63007ed924b3ab72d22c6) |
| 3 | Execute `LISTING_REGISTRY_ROLE` → ListingRegistry (distributor) | 53,385 | [`0xb3e90f…22d5d9`](https://explorer.testnet.chain.robinhood.com/tx/0xb3e90f133ea3aebc8db8db911e35219c650d0ecd926d08a1ae3ce9f57322d5d9) |
| 4 | Execute `SETTLEMENT_OPERATOR_ROLE` → operator (settlement) | 53,419 | [`0x272f26…5d69e1`](https://explorer.testnet.chain.robinhood.com/tx/0x272f26931b7ace96eb8ceef8ab14a2162438fdfe56643ec9dc464f09fd5d69e1) |
| 5 | Execute `setSettlement` → NiaraSettlement (registry) | 52,986 | [`0x781eba…dc8a6e`](https://explorer.testnet.chain.robinhood.com/tx/0x781eba79af6558ee227361919b576be67cbd51c63585b76a882e472438dc8a6e) |
| 6 | List mock USDT as an Approved Currency (listing authority) | 80,464 | [`0xd6a5ef…41c906`](https://explorer.testnet.chain.robinhood.com/tx/0xd6a5ef753c0543d99c8cebe8deee17efc0a9e0a07c55d42fd842147eca41c906) |
| 7 | List mock BRL as an Approved Currency (listing authority) | 80,464 | [`0xae5b71…9bd7a8`](https://explorer.testnet.chain.robinhood.com/tx/0xae5b71203ec92f988e9570a4781596e6977a4695bba01717c558d24dde9bd7a8) |

**Checked after phase 2 with read-only calls (2026-11-16):**
- All 7 receipts succeeded: the five executes from the deployer, the two listings from the
  listing authority. Nonces: deployer 17, listing authority 2.
- `forge script script/Deploy.s.sol --sig "verify()"` (read-only) passes: "Deployment
  verified on Robinhood Chain testnet" (roles, settlement link, both mock currencies
  Approved, fee, cashback, not paused).
- Admin is still only the deployer on all four contracts.
- A dry run of the demo completes all three flows and passes the gas preflight for all six
  wallets.

#### Demo (2026-11-16 08:50:27 to 08:51:58 UTC)

`script/Demo.s.sol` with `--gas-estimate-multiplier 200`, all three flows: 38 transactions,
4,611,083 gas, 0.0000461 ETH at 0.01 gwei. The gas preflight passed for all six wallets.
The instruments have the same addresses as on Base Sepolia (the factory's nonce was the same):

| Instrument | Address |
|---|---|
| Niara Demo Equity (TEST) | [`0x0f1c771c8943cD7EC2b4c654CEea49B41336bDD7`](https://explorer.testnet.chain.robinhood.com/address/0x0f1c771c8943cD7EC2b4c654CEea49B41336bDD7) |
| Niara Demo Bond 2030 (TEST) | [`0x4b6999CF049b05e23202e85bdF936edeBe77B5b2`](https://explorer.testnet.chain.robinhood.com/address/0x4b6999CF049b05e23202e85bdF936edeBe77B5b2) |

A first attempt unlocked only two of the six keystores (three password prompts instead of
six) and forge refused to broadcast ("No associated wallet"): nothing was sent, every nonce
was unchanged. The second run passed the six `--account` flags from a PowerShell array
(`$accts = 'niara-evm-deployer', ... | ForEach-Object { '--account'; $_ }`, then
`forge script ... @accts`) and asked for all six passwords.

| # | Step | Signed by | Gas | Transaction |
|---|---|---|---|---|
| | **Gas top-up (deployer)** | | | |
| 1 | Top-up to listing authority | deployer | 21,000 | [`0x40030c…116921`](https://explorer.testnet.chain.robinhood.com/tx/0x40030c8b0334b9cb5e24cd62165257910a35da5292361c0ea76cb99c9e116921) |
| 2 | Top-up to operator | deployer | 21,000 | [`0x8be9fc…b3dbb3`](https://explorer.testnet.chain.robinhood.com/tx/0x8be9fc5b2352822d1eb802094a448b00c4b15fd9985d081459805d57f3b3dbb3) |
| 3 | Top-up to issuer | deployer | 21,000 | [`0x48eb8e…e6b820`](https://explorer.testnet.chain.robinhood.com/tx/0x48eb8e4e149fb2fdd0e7538955baa8154ff7bb7eeae2968d2ff1773be6e6b820) |
| 4 | Top-up to investor A | deployer | 21,000 | [`0x913529…0de3ab`](https://explorer.testnet.chain.robinhood.com/tx/0x9135297c8c7326dadc7b45241ed8756bbe4abf7b826a044c7d06bdf4cb0de3ab) |
| 5 | Top-up to investor B | deployer | 21,000 | [`0x2f2f92…43814d`](https://explorer.testnet.chain.robinhood.com/tx/0x2f2f92629c1077e23a247b61a159045f900eedce8001643d5f23b204c943814d) |
| | **Flow 1: equity, order book** | | | |
| 6 | `createAssetToken` (equity) | issuer | 662,876 | [`0x6f0d46…87342a`](https://explorer.testnet.chain.robinhood.com/tx/0x6f0d4649b832dc9cc18ec0f3d4b09b3e2ff775a6aec01810bcb204990787342a) |
| 7 | `submitListing` | issuer | 104,182 | [`0x457898…822d7c`](https://explorer.testnet.chain.robinhood.com/tx/0x457898c1fe31d70dcfc023f18c7595cdc36a64593322419fbf0ad493be822d7c) |
| 8 | `quoteListing` (1,000 mock USDT) | listing authority | 111,135 | [`0xb01cc7…bbe444`](https://explorer.testnet.chain.robinhood.com/tx/0xb01cc7e838031870b4601dfa1d385b888a3b0e9355997bd038d0cb6a70bbe444) |
| 9 | mock USDT faucet `mint` | issuer | 68,890 | [`0x15e8c2…9151fa`](https://explorer.testnet.chain.robinhood.com/tx/0x15e8c2832b74d00c85f5fd9b229104b8ffe31b6e5500fba46ba0dae30e9151fa) |
| 10 | mock USDT `approve` | issuer | 46,331 | [`0xf741ff…712179`](https://explorer.testnet.chain.robinhood.com/tx/0xf741ff54983a6dc214f78a010cf14e8fbdb605adead0b4f007b62f3acb712179) |
| 11 | `payListingFee` (listing approved) | issuer | 184,565 | [`0xbbbbb3…d789a2`](https://explorer.testnet.chain.robinhood.com/tx/0xbbbbb3bd766724742196bd1b5672c7e6c2dc3779cd519cc1850536ed53d789a2) |
| 12 | `requestIssuance` (batch 1) | issuer | 122,504 | [`0xc1d79e…a571d0`](https://explorer.testnet.chain.robinhood.com/tx/0xc1d79e8f0cd3d89f5384350f6c61cebc2a875bc1aa73e95429e8dec9e5a571d0) |
| 13 | `approveIssuance` (1,000 shares minted to investor B) | listing authority | 95,064 | [`0xd0cf49…4f122d`](https://explorer.testnet.chain.robinhood.com/tx/0xd0cf49db8c26156843004f5b0e1f9b43478280476ba20956ba494782064f122d) |
| 14 | equity `approve` for NiaraSettlement | investor B | 46,424 | [`0x038061…bd4daf`](https://explorer.testnet.chain.robinhood.com/tx/0x038061632e58282dee95c3767a6a73ae1f504468cc057dac86cc863726bd4daf) |
| 15 | mock USDT faucet `mint` | investor A | 51,802 | [`0x2faced…8198ca`](https://explorer.testnet.chain.robinhood.com/tx/0x2faced70e6e072793f8781c7e51f4799aa586fb6da7a52117d9b2d64828198ca) |
| 16 | mock USDT `approve` | investor A | 46,343 | [`0xcccb92…83023d`](https://explorer.testnet.chain.robinhood.com/tx/0xcccb92155b163bde710530bdc5929976864d70f70d9dc3a139abee64c583023d) |
| 17 | **`settle`** (100 shares for 10,000 mock USDT, fee 50) | operator | 204,416 | [`0xf162bb…507372`](https://explorer.testnet.chain.robinhood.com/tx/0xf162bbc4f90e79c4944b9c4679cf7a1685acf8148d13376d2a794ff7ac507372) |
| 18 | cashback `withdraw` (10 mock USDT) | issuer | 78,071 | [`0xc5cd3b…df8764`](https://explorer.testnet.chain.robinhood.com/tx/0xc5cd3bd85ac8989fddd36a292eb581431348f5f4df481d06fee72bc82edf8764) |
| | **Flow 2: fixed income, P2P deal** | | | |
| 19 | `createAssetToken` (bond) | issuer | 662,924 | [`0x9864fe…37058f`](https://explorer.testnet.chain.robinhood.com/tx/0x9864fea27fec284d8f1f73f007035a9ad452ed70a0a7afab894080e55b37058f) |
| 20 | `submitListing` | issuer | 104,182 | [`0x188510…5f9286`](https://explorer.testnet.chain.robinhood.com/tx/0x188510e679fe3e67e942128a02a8dd2dace9842f614683f133d338ae545f9286) |
| 21 | `quoteListing` (1,000 mock USDT) | listing authority | 111,135 | [`0x60bf92…c6aead`](https://explorer.testnet.chain.robinhood.com/tx/0x60bf927047b7dea77de53dee40e87daea4e0091529b118712f5815b81fc6aead) |
| 22 | mock USDT faucet `mint` | issuer | 34,690 | [`0xbea59a…a1fd57`](https://explorer.testnet.chain.robinhood.com/tx/0xbea59a4e6c74233f9751c96ec145924fa0916ffadab0516b02a5b9ee3fa1fd57) |
| 23 | mock USDT `approve` | issuer | 46,331 | [`0x9192fd…c71054`](https://explorer.testnet.chain.robinhood.com/tx/0x9192fdd8e09b14118e5dfb525af262319e9d797e9577a4cef9b9e5900ac71054) |
| 24 | `payListingFee` (listing approved) | issuer | 138,065 | [`0xb1d5bc…22ae75`](https://explorer.testnet.chain.robinhood.com/tx/0xb1d5bc1b3f12df8096e1ff582c2ed841ac8a868c50542d116f97b6d38722ae75) |
| 25 | `requestIssuance` (batch 1) | issuer | 122,504 | [`0x662b1a…8e251c`](https://explorer.testnet.chain.robinhood.com/tx/0x662b1a1680925b007d9fdebbe76be3a9d710cb22c2c650868f6dc0fbe78e251c) |
| 26 | `approveIssuance` (500 bonds minted to investor A) | listing authority | 95,064 | [`0xf2bfd5…d0cf7e`](https://explorer.testnet.chain.robinhood.com/tx/0xf2bfd57d78ac76a3f4aca1193387725dad298b31007f405a484a1dceaed0cf7e) |
| 27 | bond `approve` for P2PEscrow | investor A | 46,424 | [`0x9bbafc…543aff`](https://explorer.testnet.chain.robinhood.com/tx/0x9bbafc85607631ae330cd3866377cabc30139289b81589eb3f8f56f38a543aff) |
| 28 | **`openDeal`** (escrows 50 bonds) | investor A | 310,348 | [`0xadafb0…3ca556`](https://explorer.testnet.chain.robinhood.com/tx/0xadafb09f1617641ebb1508ec1eff12d26159bd1ceff32c8096640269ff3ca556) |
| 29 | mock USDT faucet `mint` | investor B | 34,702 | [`0x28836f…c48473`](https://explorer.testnet.chain.robinhood.com/tx/0x28836f652cf9b232ac07f4c7c96b6b62fc38a850b7a7439449d4c8fb97c48473) |
| 30 | mock USDT `approve` | investor B | 46,343 | [`0x76bf62…589d08`](https://explorer.testnet.chain.robinhood.com/tx/0x76bf623c9a4719968348f9586f29ecc55e910cc166c629b9fc1ecde2c4589d08) |
| 31 | **`acceptDeal`** (pays 5,000 mock USDT, fee 25) | investor B | 205,858 | [`0x568214…730c35`](https://explorer.testnet.chain.robinhood.com/tx/0x568214808c7e8f151b7518caa837ece093b1f2cfdf67eb9c96ef868b1e730c35) |
| 32 | cashback `withdraw` (5 mock USDT) | issuer | 60,971 | [`0xb8e41f…ab4974`](https://explorer.testnet.chain.robinhood.com/tx/0xb8e41f954b006e17f8a63396884551a14821b353052c3c6fd57d35c37fab4974) |
| | **Flow 3: currency, P2P deal** | | | |
| 33 | mock USDT faucet `mint` | investor B | 34,690 | [`0xad7e61…b26ee3`](https://explorer.testnet.chain.robinhood.com/tx/0xad7e61b60f26669242c3356fa3546d0a127e82625500b30fdcb0337405b26ee3) |
| 34 | mock USDT `approve` | investor B | 46,331 | [`0xaaf898…e811af`](https://explorer.testnet.chain.robinhood.com/tx/0xaaf8988ec0876d80a7f793faa61d8cc288e000fab31d16c56e3906f602e811af) |
| 35 | **`openDeal`** (escrows 1,000 mock USDT) | investor B | 310,353 | [`0x7d0242…dfae0a`](https://explorer.testnet.chain.robinhood.com/tx/0x7d0242446c29a05d70711f793ec5e3beb64d933b44ea92e800361e201cdfae0a) |
| 36 | mock BRL faucet `mint` | investor A | 68,902 | [`0xcebefb…8bf8b3`](https://explorer.testnet.chain.robinhood.com/tx/0xcebefbc29be5da2406aa6b5eb03e5fcccb0d8d976d69871c8357bacc298bf8b3) |
| 37 | mock BRL `approve` | investor A | 46,343 | [`0x6667e4…5d746a`](https://explorer.testnet.chain.robinhood.com/tx/0x6667e423988b4b1581450997775327a34775ba3ec85d9af6d7af2d6c585d746a) |
| 38 | **`acceptDeal`** (delivers 5,500 mock BRL, fee 5) | investor A | 157,320 | [`0x96d08c…1d54c8`](https://explorer.testnet.chain.robinhood.com/tx/0x96d08cd2c56ee11c95a9949efb7b21c420c9b90577f4b138f388fbbbfc1d54c8) |

**Checked after the demo with read-only calls (2026-11-16):** the same end state as on Base
Sepolia.
- All 38 receipts succeeded.
- Equity: supply 1,000; investor A 100, investor B 900. Bond: supply 500; investor A 450,
  investor B 50; none left in the escrow.
- Mock USDT: investor A 5,970, investor B 9,950, issuer 15 (cashback). Mock BRL: investor B
  5,500.
- CashbackDistributor holds 2,065 mock USDT, all protocol balance (listing fees 2,000 + fees
  80 − cashback 15); no cashback left unwithdrawn.
- P2PEscrow `totalEscrowed` is 0 for mock USDT, mock BRL and the bond.

### Tempo testnet, Moderato (42431)

**Status:** phase 1 done (2026-11-16 11:43:31 to 11:43:52 UTC, blocks 44456008 to 44456049),
phase 2 done (2026-11-20, blocks 45139702 to 45139717) and the demo done (blocks 45155885 to
45155990). All three verified; Tempo testnet is complete.
Phase 1 was broadcast from a PowerShell session whose output
was lost, so this record was rebuilt afterwards from the chain itself (receipts, blocks and
read-only calls) and from `broadcast/Deploy.s.sol/42431/run-latest.json`: the 11 hashes in that
file are the 11 transactions on chain, and every receipt matches its gas.

Signed by the deployer `0x7667C862d1586D3D15298d38a7a8FBD7afC214c3`, the admin of every
contract. The gas limits in the broadcast file are 7x forge's figures, i.e.
`--gas-estimate-multiplier 700`; the smallest margin over gas used is 11% (the mock tokens).
11 transactions, 62,728,106 gas, about 0.0376 pathUSD (effective gas price 600,000,001
attodollars per gas, fee token pathUSD paid by the deployer). That is 0.8% under the 63.2M
simulated on 2026-11-16 (see "Tempo fees"). The addresses are the same as on Base Sepolia and
Robinhood Chain: the deployer's nonces were 0 to 10 on all three.

| Contract | Address |
|---|---|
| ListingRegistry | [`0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f`](https://explore.testnet.tempo.xyz/address/0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f) |
| AssetTokenFactory (created by the registry) | [`0x826CAb7424a6D81184BfD83e2Be828cC8834E5d4`](https://explore.testnet.tempo.xyz/address/0x826CAb7424a6D81184BfD83e2Be828cC8834E5d4) |
| CashbackDistributor | [`0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4`](https://explore.testnet.tempo.xyz/address/0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4) |
| NiaraSettlement | [`0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F`](https://explore.testnet.tempo.xyz/address/0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F) |
| P2PEscrow | [`0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361`](https://explore.testnet.tempo.xyz/address/0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361) |
| Mock USDT (test token, no value; fee token) | [`0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457`](https://explore.testnet.tempo.xyz/address/0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457) |
| Mock BRL (test token, no value) | [`0x262422490d3829556aFFAC970B9B2B7D093d500B`](https://explore.testnet.tempo.xyz/address/0x262422490d3829556aFFAC970B9B2B7D093d500B) |

Phase 1 transactions (Tempo type `0x76`, all from the deployer):

| # | Action | Gas | Transaction |
|---|---|---|---|
| 1 | Create mock USDT | 4,177,244 | [`0xa9c0c2…602f65`](https://explore.testnet.tempo.xyz/tx/0xa9c0c27f4d9605f06fab7f0cc2e65dfebc65e94593d2f8f29a9c182cee602f65) |
| 2 | Create mock BRL | 3,927,220 | [`0x9ae649…0b4cf1`](https://explore.testnet.tempo.xyz/tx/0x9ae6491dd7a36025d4d721755a491ea766eacf7dde8e028fc47c8a4f500b4cf1) |
| 3 | Create ListingRegistry (and its AssetTokenFactory) | 20,329,611 | [`0xdb825a…e57be6`](https://explore.testnet.tempo.xyz/tx/0xdb825a8a0fa7107a658a098f1674acdbc2ffdcd94d4cd989670d6e8577e57be6) |
| 4 | Create CashbackDistributor | 9,445,464 | [`0x4b23da…56ab3e`](https://explore.testnet.tempo.xyz/tx/0x4b23da852b0dd05681b5d913cca4bb7003e175cebd37e55620eed6acaa56ab3e) |
| 5 | Create NiaraSettlement | 9,448,466 | [`0x9f8ebc…ad953e`](https://explore.testnet.tempo.xyz/tx/0x9f8ebcea75cb8cf4627736b6ab4f937b6d97651e6d674074233026e7cfad953e) |
| 6 | Create P2PEscrow | 13,971,008 | [`0x5cde77…5f9d80`](https://explore.testnet.tempo.xyz/tx/0x5cde77db991838fb2e1f4cd6450eac3cb7dfbc35ea2c9cb270a97539b85f9d80) |
| 7 | Propose `SETTLEMENT_ROLE` → NiaraSettlement (distributor) | 285,410 | [`0xd27230…cdc521`](https://explore.testnet.tempo.xyz/tx/0xd27230d2bb8ae39d005ba36ae11762351dbddce53bb9ca24781e4b32d7cdc521) |
| 8 | Propose `ESCROW_ROLE` → P2PEscrow (distributor) | 285,410 | [`0x0b4c85…d0bf8e`](https://explore.testnet.tempo.xyz/tx/0x0b4c8547e1c0f2d853a1e142d3894c8dfd749533229a47cbd96d8e0855d0bf8e) |
| 9 | Propose `LISTING_REGISTRY_ROLE` → ListingRegistry (distributor) | 285,398 | [`0x52a00c…916014`](https://explore.testnet.tempo.xyz/tx/0x52a00cad39e73ac89c6daadb4e8b671ef4730de58f234b313b96c8813e916014) |
| 10 | Propose `SETTLEMENT_OPERATOR_ROLE` → operator (settlement) | 285,454 | [`0x312b27…6d6d0e`](https://explore.testnet.tempo.xyz/tx/0x312b278295c8465c67aab02cf920642f7ed214363c96e0f0d8334e3ddc6d6d0e) |
| 11 | Propose `setSettlement` → NiaraSettlement (registry) | 287,421 | [`0xfb7b07…3b924f`](https://explore.testnet.tempo.xyz/tx/0xfb7b071381d9fb450cc542cae457f1e3c997da437fa9caa777629dfa0b3b924f) |

**Checked after phase 1 with read-only calls (2026-11-16):** the same checks as on Base
Sepolia and Robinhood Chain, with the same results.
- All 11 receipts succeeded and were sent from the deployer, whose nonce is now 11. The
  listing authority and the operator are still at nonce 0 (each holds 1,000,000 pathUSD from
  the faucet).
- All seven addresses hold code (the registry 12,985 bytes, P2PEscrow 12,222, the distributor
  and the settlement about 7.5 KB each, the factory 4,752, each mock 2,342).
- The contracts point to each other as expected: the registry's factory; the registry in the
  distributor, settlement and escrow; the distributor and fee token (mock USDT) in the
  settlement; the settlement in the escrow.
- Parameters: fee 50 bps (cap 50), cashback 2000 bps (cap 10000), timelock 3600 s on all four
  contracts, protocol not paused. Both mocks use 6 decimals and have zero supply.
- Roles:
  - The deployer holds `DEFAULT_ADMIN_ROLE` on all four contracts, `PAUSER_ROLE` on the
    registry, and `TREASURY_ROLE` on the distributor and the escrow.
  - The listing authority `0x488dA5CDD3cB6A32C37c3d310a252520da493FAa` holds
    `LISTING_AUTHORITY_ROLE`; the deployer does not.
  - Neither the listing authority nor the operator holds admin anywhere.
- The four role grants and `ListingRegistry.settlement` are still unset, as expected before
  phase 2 (`verify()` reverts `WiringIncomplete("SETTLEMENT_ROLE -> NiaraSettlement")`).
- All five proposals are pending, and the latest became executable at **1794833032
  (2026-11-16 12:43:52 UTC)**. Chain time was already past it when checked (latest block
  1794873165, 23:52 UTC), so phase 2 can run now.
- A dry run of phase 2 passes the gas preflight for both wallets.

#### Phase 2 (2026-11-20 19:09:08 to 19:09:18 UTC)

One run, signed by the deployer and the listing authority (two `--account` flags),
`--gas-estimate-multiplier 200` with `GAS_ESTIMATE_MULTIPLIER_42431=200`. The gas preflight
passed for both wallets (needs 901 and 529 pathUSD base units). 7 transactions, 1,576,812 gas,
0.000946 pathUSD at 600,000,001 attodollars per gas. Every gas figure is the one simulated on
2026-11-16. The gas limits were twice the node's estimates (1.6M at most), and the
`executeGrantRole`s used 48k under limits of 591k (see "Tempo fees").

| # | Action | Signed by | Gas | Transaction |
|---|---|---|---|---|
| 1 | Execute `SETTLEMENT_ROLE` → NiaraSettlement (distributor) | deployer | 48,297 | [`0xc5022e…a3b395`](https://explore.testnet.tempo.xyz/tx/0xc5022e1507d064619b37f7ac8a7051926a66b8e5bafa8b7f27caed2897a3b395) |
| 2 | Execute `ESCROW_ROLE` → P2PEscrow (distributor) | deployer | 48,297 | [`0xc286f4…5fe873`](https://explore.testnet.tempo.xyz/tx/0xc286f4210195d8414f4b861175dfa36869a98a78211a629113fbf43eb45fe873) |
| 3 | Execute `LISTING_REGISTRY_ROLE` → ListingRegistry (distributor) | deployer | 48,285 | [`0xe344ec…1770b5`](https://explore.testnet.tempo.xyz/tx/0xe344ecdb056677807c5c0bd89191c25977ce7520bc1176527874f8adc51770b5) |
| 4 | Execute `SETTLEMENT_OPERATOR_ROLE` → operator (settlement) | deployer | 48,319 | [`0x5859c8…4d01c3`](https://explore.testnet.tempo.xyz/tx/0x5859c804e2900ce9f2e35d4b27bdc462936d922092b6b960f6f6c4fa264d01c3) |
| 5 | Execute `setSettlement` → NiaraSettlement (registry) | deployer | 47,886 | [`0x07364d…6ce3e9`](https://explore.testnet.tempo.xyz/tx/0x07364df73884b5069505676a76e01069e265e7bfb4be77cb00349cfb2e6ce3e9) |
| 6 | List mock USDT as an Approved Currency | listing authority | 792,864 | [`0x644d4a…0894f7`](https://explore.testnet.tempo.xyz/tx/0x644d4a0e31e0a556deeab2e42fd2913c5ed3a24fdc9a0e381c7a1c7ce20894f7) |
| 7 | List mock BRL as an Approved Currency | listing authority | 542,864 | [`0x833c77…56fa86`](https://explore.testnet.tempo.xyz/tx/0x833c77fb21bf6b4f6a9b1328802c65a608e4df00ad088f8be6c5d57fd956fa86) |

**Checked after phase 2 with read-only calls (2026-11-20):**
- All 7 receipts succeeded (blocks 45139702 to 45139717): the five executes from the deployer,
  the two listings from the listing authority. Nonces: deployer 16, listing authority 2.
- `forge script script/Deploy.s.sol --sig "verify()"` (read-only) passes: "Deployment verified on
  Tempo testnet" (roles, settlement link, both mock currencies Approved, fee, cashback, not
  paused).
- Admin is still only the deployer on all four contracts.
- Dry runs of the demo (`run()` and each flow alone) complete all three flows and pass the gas
  preflight for all six wallets.

#### Demo (2026-11-20 21:38:50 to 21:39:48 UTC)

`script/Demo.s.sol` with `--skip-simulation --gas-estimate-multiplier 200` and six `--account`
flags (the PowerShell array, as on Robinhood), all three flows. 33 transactions in blocks 45155885
to 45155990, 25,913,383 gas, 0.01555 pathUSD at 600,000,001 attodollars per gas. Nothing was sent
by the deployer: Tempo has no gas top-up. The gas preflight passed for all six wallets.

**Every transaction carried its explicit Tempo gas limit** (`TEMPO_GAS_*`, column "Limit"): the
gas limits in `broadcast/Demo.s.sol/42431/run-latest.json` equal the 33 constants. So forge
re-estimated none of them at send time, and the multiplier did not apply. The gas used equals
the `eth_simulateV1` replay of 2026-11-20 transaction by transaction. The instruments have the
same addresses as on Base Sepolia and Robinhood Chain:

| Instrument | Address |
|---|---|
| Niara Demo Equity (TEST) | [`0x0f1c771c8943cD7EC2b4c654CEea49B41336bDD7`](https://explore.testnet.tempo.xyz/address/0x0f1c771c8943cD7EC2b4c654CEea49B41336bDD7) |
| Niara Demo Bond 2030 (TEST) | [`0x4b6999CF049b05e23202e85bdF936edeBe77B5b2`](https://explore.testnet.tempo.xyz/address/0x4b6999CF049b05e23202e85bdF936edeBe77B5b2) |

| # | Step | Signed by | Gas | Limit | Transaction |
|---|---|---|---|---|---|
| | **Flow 1: equity, order book** | | | | |
| 1 | `createAssetToken` (equity) | issuer | 4,203,476 | 6,310,000 | [`0xb2bdd0…3e9d9c`](https://explore.testnet.tempo.xyz/tx/0xb2bdd0b70c110ae0eea594a8aa84fe43150b9c9f560fee35c8cf41ce423e9d9c) |
| 2 | `submitListing` | issuer | 796,782 | 1,200,000 | [`0x41879c…bcf541`](https://explore.testnet.tempo.xyz/tx/0x41879c4f46740401628fde91b4cc883dbfed8623090378bb33477bff5abcf541) |
| 3 | `quoteListing` (1,000 mock USDT) | listing authority | 803,735 | 1,210,000 | [`0xdf98d3…376404`](https://explore.testnet.tempo.xyz/tx/0xdf98d3c4c717604c758c5ff211fd2f97d100b5186a04c7ac3c411bcbe6376404) |
| 4 | mock USDT faucet `mint` | issuer | 531,290 | 800,000 | [`0xf4c837…f0b560`](https://explore.testnet.tempo.xyz/tx/0xf4c83743ace1b385d0980dd925d7f19c4368bef3299eb8ff19328a8c1bf0b560) |
| 5 | mock USDT `approve` | issuer | 278,531 | 420,000 | [`0x39dc21…5140e0`](https://explore.testnet.tempo.xyz/tx/0x39dc219f04b8aad58c59679e3e4e9f717d9e25f57cff4f0fb0732243875140e0) |
| 6 | `payListingFee` (listing approved) | issuer | 1,109,165 | 2,050,000 | [`0x7b89fb…6bd544`](https://explore.testnet.tempo.xyz/tx/0x7b89fbe10476cb6b7e4303503409d68a0a1c273446f6acc6c5a460f2d96bd544) |
| 7 | `requestIssuance` (batch 1) | issuer | 1,045,304 | 1,570,000 | [`0x940e71…f6118e`](https://explore.testnet.tempo.xyz/tx/0x940e71bbb3260c5f7701d6f7c76f3cb988f26ff9bc07498c78ebc12106f6118e) |
| 8 | `approveIssuance` (registry mints) | listing authority | 557,464 | 860,000 | [`0xf6d13e…0f3e25`](https://explore.testnet.tempo.xyz/tx/0xf6d13ebb3ec37bf797d4ec8067f10c8b05887b922fadbb44442f2b7a2a0f3e25) |
| 9 | shares `approve` | investor B | 528,624 | 800,000 | [`0xc80b29…cdf17b`](https://explore.testnet.tempo.xyz/tx/0xc80b292ccdbb05d08637f574fb7310b0e98950b4a82779f54b7edb5628cdf17b) |
| 10 | mock USDT faucet `mint` | investor A | 289,002 | 810,000 | [`0x281b53…228229`](https://explore.testnet.tempo.xyz/tx/0x281b53c28ba13aed026250242288d7c0ef2e7a2b277fa1af759518f72f228229) |
| 11 | mock USDT `approve` | investor A | 278,543 | 420,000 | [`0xf94c5a…6c020d`](https://explore.testnet.tempo.xyz/tx/0xf94c5a1f35f251efa766df2e54a717deeb19382e8b943044d2de3afd5b6c020d) |
| 12 | **`settle`** (100 shares for 10,000 mock USDT, fee 50) | operator | 913,528 | 2,120,000 | [`0xa260f8…c14152`](https://explore.testnet.tempo.xyz/tx/0xa260f8cd9e918a189c62031a00a8facf27bfe66c1634f9fa49f6840b0fc14152) |
| 13 | cashback `withdraw` (10 mock USDT) | issuer | 74,971 | 500,000 | [`0xd0b7dd…00987b`](https://explore.testnet.tempo.xyz/tx/0xd0b7dd156383d2c47eb301712a2d25500041ebede87dc917611cf267a700987b) |
| | **Flow 2: fixed income, P2P deal** | | | | |
| 14 | `createAssetToken` (bond) | issuer | 3,953,524 | 6,310,000 | [`0xffea09…782da8`](https://explore.testnet.tempo.xyz/tx/0xffea094894e005ae093dc4f58417003f6b1709f09e1f7ef6669deaf66b782da8) |
| 15 | `submitListing` | issuer | 796,782 | 1,200,000 | [`0xbf41e8…c4e10f`](https://explore.testnet.tempo.xyz/tx/0xbf41e815e96efb7886c183d39addd6aedb3f79d33cff6fe18c402a0958c4e10f) |
| 16 | `quoteListing` (1,000 mock USDT) | listing authority | 803,735 | 1,210,000 | [`0x6f67b8…738aa0`](https://explore.testnet.tempo.xyz/tx/0x6f67b876be9f692c02286d57d34cbebdfe4a757d51e96b998fd4ea2353738aa0) |
| 17 | mock USDT faucet `mint` | issuer | 34,690 | 800,000 | [`0x9c0a95…5cafbe`](https://explore.testnet.tempo.xyz/tx/0x9c0a95423472ec894fbbfcfb1a6ed6526c032b3729825297d53f344f795cafbe) |
| 18 | mock USDT `approve` | issuer | 278,531 | 420,000 | [`0xb076c9…9d6924`](https://explore.testnet.tempo.xyz/tx/0xb076c944efb605ea2bc544333d33cb4f09c8661a68a66e91cdfb01ee2c9d6924) |
| 19 | `payListingFee` (listing approved) | issuer | 610,165 | 2,050,000 | [`0x219e6d…c01160`](https://explore.testnet.tempo.xyz/tx/0x219e6daca39994c0ab8023f95ab32637b0f2bc33acf70b210e2fbbe315c01160) |
| 20 | `requestIssuance` (batch 1) | issuer | 1,045,304 | 1,570,000 | [`0x84f09b…83babf`](https://explore.testnet.tempo.xyz/tx/0x84f09b3ae528bc1619d72f23e18fa2f4369d94456f5ca23513091a5aa783babf) |
| 21 | `approveIssuance` (registry mints) | listing authority | 557,464 | 860,000 | [`0x2c1788…116034`](https://explore.testnet.tempo.xyz/tx/0x2c178842981c16c3debeff87200d3c4acb6c7569f4cf71ce5f98274e94116034) |
| 22 | bonds `approve` | investor A | 278,624 | 800,000 | [`0x00e52a…686029`](https://explore.testnet.tempo.xyz/tx/0x00e52a89a1cc47945f03513264e499993b7259398059c0c2398ecd3cc6686029) |
| 23 | **`openDeal`** (escrows 50 bonds) | investor A | 2,379,048 | 3,950,000 | [`0x4182b6…16080a`](https://explore.testnet.tempo.xyz/tx/0x4182b6593d8e4eeca9648eb233a01b5380f73382017e6ce718f3cfd32a16080a) |
| 24 | mock USDT faucet `mint` | investor B | 34,702 | 810,000 | [`0xc97023…091ca1`](https://explore.testnet.tempo.xyz/tx/0xc970234d8f7520bb8b351acfe36fe32cbbe44b86767b7b3c458fb23592091ca1) |
| 25 | mock USDT `approve` | investor B | 33,543 | 420,000 | [`0xa6ee63…547a2c`](https://explore.testnet.tempo.xyz/tx/0xa6ee6391b3737377e3562522a19fa6525783154610915b4958d46deca6547a2c) |
| 26 | **`acceptDeal`** (pays 5,000 mock USDT, fee 25) | investor B | 192,546 | 1,410,000 | [`0x2d5f44…c36dc4`](https://explore.testnet.tempo.xyz/tx/0x2d5f44021bd433ac7520b00669b2840e4570c4b1c6dcc0201a09032493c36dc4) |
| 27 | cashback `withdraw` (5 mock USDT) | issuer | 70,671 | 500,000 | [`0x8cd02a…5e3275`](https://explore.testnet.tempo.xyz/tx/0x8cd02a31ca868d51d1d82171cabce88fcf153f0c1cad69927aa1e95b935e3275) |
| | **Flow 3: currency, P2P deal** | | | | |
| 28 | mock USDT faucet `mint` | investor B | 34,690 | 1,180,000 | [`0xded07b…7201fc`](https://explore.testnet.tempo.xyz/tx/0xded07b20d9cd423cf00c394ccaf4a52edc378723bc36b5908efe9ebbb57201fc) |
| 29 | mock USDT `approve` | investor B | 278,531 | 420,000 | [`0x6b5393…8851f7`](https://explore.testnet.tempo.xyz/tx/0x6b53930201b8937bb6a198b24223f9045285613e9db4ee6142dc50251a8851f7) |
| 30 | **`openDeal`** (escrows 1,000 mock USDT) | investor B | 2,134,053 | 3,950,000 | [`0xd7855b…c57574`](https://explore.testnet.tempo.xyz/tx/0xd7855b697e2566e6a42819fcfaac8dc69febe76f1d0f964bce133edb1ec57574) |
| 31 | mock BRL faucet `mint` | investor A | 531,302 | 1,180,000 | [`0xcb5bf9…605ea0`](https://explore.testnet.tempo.xyz/tx/0xcb5bf99af15a79a0d0376a1c13e9b6bb719ef5947848909eb27a8acabc605ea0) |
| 32 | mock BRL `approve` | investor A | 278,543 | 420,000 | [`0x54c275…aeecfa`](https://explore.testnet.tempo.xyz/tx/0x54c275a35cb9c801ba1bd2f48564318a288dc6036fe30d925944d0d7dcaeecfa) |
| 33 | **`acceptDeal`** (delivers 5,500 mock BRL, fee 5) | investor A | 176,520 | 1,760,000 | [`0x182514…c9084b`](https://explore.testnet.tempo.xyz/tx/0x182514e53c8e835d82ad5405e5a6f4625ca77af822c4207fd418dcd483c9084b) |

**Checked after the demo with read-only calls (2026-11-20):** the same end state as on Base
Sepolia and Robinhood Chain.
- All 33 receipts succeeded, each from the wallet of its role. Nonces: listing authority 6,
  operator 1, issuer 14, investor A 7, investor B 7; the deployer is still at 16.
- Equity: supply 1,000; investor A 100, investor B 900. Bond: supply 500; investor A 450,
  investor B 50; none left in the escrow. Both listings Approved.
- Mock USDT: investor A 5,970, investor B 9,950, issuer 15 (cashback). Mock BRL: investor B
  5,500.
- CashbackDistributor holds 2,065 mock USDT, all protocol balance (listing fees 2,000 + fees
  80 − cashback 15); no cashback left unwithdrawn.
- P2PEscrow `totalEscrowed` is 0 for mock USDT, mock BRL and the bond.

## Redeploying NiaraSettlement (settlement deadline)

The settlement deadline (commit `1f433db`) changes `settle`'s ABI, and NiaraSettlement is
not upgradeable: the contracts deployed on 2026-11-16 keep the old `settle`, with no
deadline. Replacing it takes a new NiaraSettlement and, because `P2PEscrow.settlement` is
immutable, a new P2PEscrow. `script/RedeploySettlement.s.sol` deploys both on the same
ListingRegistry, CashbackDistributor and fee token, and retires the old pair. Two settlement
contracts are never live at once.

**Status (2026-12-18): Base Sepolia, Robinhood Chain testnet and Tempo testnet are planned
and simulated; nothing has been broadcast.** Each chain still needs its own explicit request
(on Tempo, read "Tempo fees" first). Until a chain moves, the current `script/Demo.s.sol`
cannot run its equity flow there: it calls the new `settle`, which the old contract does not
have.

### Where NiaraSettlement is deployed, and what points at it

| Chain | NiaraSettlement | P2PEscrow | `settle` takes a deadline |
|---|---|---|---|
| Base Sepolia (84532) | `0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F` | `0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361` | no: redeploy planned below |
| Robinhood Chain testnet (46630) | the same address | the same address | no: redeploy planned below |
| Tempo testnet (42431) | the same address | the same address | no: redeploy planned below |
| HyperEVM testnet (998) | none | none | |
| Ethereum Sepolia (July 2026) | `0xd7DE…D178`, backed model, not v1 | none | not touched |

On each v1 chain these point at the NiaraSettlement:
- the CashbackDistributor, through `SETTLEMENT_ROLE` (recording fees). The P2PEscrow holds
  `ESCROW_ROLE` there.
- the P2PEscrow, through `settlement` (immutable): its source for the fee, the fee token and
  the distributor.
- the ListingRegistry, through `settlement` (a timelocked link): the fee token and
  distributor of listing fees.
- the contract's own roles: `SETTLEMENT_OPERATOR_ROLE` (the engine's operator,
  `0x59ff48062E4BfAb0F0DD94377b0C6f8203f078f3`) and `DEFAULT_ADMIN_ROLE` (the deployer).
- off-chain: the engine (`config/evm-testnets.json`, `public.chains.settlement_program` and
  its vendored ABI) and the `DEPLOYED_*_<chainid>` lines of the local `.env`.

### What the script does

**Phase 1, `run(uint256 chainId)`:** deploys the new NiaraSettlement and P2PEscrow (the same
fee, fee token, registry, distributor and timelock delays as the old pair) and proposes eight
actions. Four wire the new pair: `SETTLEMENT_ROLE` and `ESCROW_ROLE` on the distributor,
`SETTLEMENT_OPERATOR_ROLE` to the operator, and the registry link. Four retire the old pair:
revoking those two distributor roles, the operator's role and the deployer's admin role on
the old NiaraSettlement. Nothing changes yet: the old pair keeps trading during the
timelock.

**Phase 2, `executeRedeploy(uint256 chainId)`:** after the timelock, executes them in a fixed
order:
1. The old pair's three trading roles are revoked, the operator's first.
2. The new pair's three roles are granted and the registry link moves.
3. The new wiring is checked. This happens in forge's local run, before anything is sent:
   if the check fails, nothing is broadcast.
4. Last and irreversibly, the deployer gives up its admin role on the old NiaraSettlement.
   It is the last transaction, so with `--slow` (below) it is never sent after a failed one.

Nobody can then ever grant a role on the old contract again. A second run skips what is
done.

**`verify(uint256 chainId)`:** read-only check of the result.

Every entry point takes the chain id and reverts `WrongChain` on any other.
`script/RedeploySettlementRehearsal.s.sol` runs both phases in one dry run with a simulated
clock jump. It refuses to run in a broadcast.

Why the old contract cannot come back: once its distributor role is revoked, every
`settle` reverts. A settlement always charges a fee (50 bps rounded up, never zero), and
recording it needs that role. With no admin left, the fee can never be set to zero either.
This holds even for an operator the script does not know about.

What stays with the old pair:
- The old P2PEscrow keeps its admin and treasury, so stray tokens can still be swept.
- Its `cancelDeal` and `expireDeal` read nothing the migration changes, so every deposit
  there can always be refunded. Its `acceptDeal` reverts once `ESCROW_ROLE` is gone.
- Its `openDeal` cannot be switched off, so a deal opened there after the migration can only
  be refunded.
- On 2026-12-18 it escrows nothing: `totalEscrowed` and the balance are 0 for mock USDT,
  mock BRL, tEQTY and tBOND.

The 18 transactions of the rehearsal against Base Sepolia (2026-12-18), all from the
deployer, chain id 84532. The rehearsals against Robinhood Chain testnet and Tempo testnet
send the same 18 calls in the same order, at nonces 22 to 39 on Robinhood and 16 to 33 on
Tempo:

| # | Nonce | Contract | Call |
|---|---|---|---|
| 1 | 22 | new NiaraSettlement | create (deployer, distributor, registry, mock USDT, 3600) |
| 2 | 23 | new P2PEscrow | create (deployer, new NiaraSettlement, registry, 3600) |
| 3 | 24 | CashbackDistributor | `proposeGrantRole(SETTLEMENT_ROLE, new NiaraSettlement)` |
| 4 | 25 | CashbackDistributor | `proposeGrantRole(ESCROW_ROLE, new P2PEscrow)` |
| 5 | 26 | new NiaraSettlement | `proposeGrantRole(SETTLEMENT_OPERATOR_ROLE, operator)` |
| 6 | 27 | ListingRegistry | `proposeSetSettlement(new NiaraSettlement)` |
| 7 | 28 | CashbackDistributor | `proposeRevokeRole(SETTLEMENT_ROLE, old NiaraSettlement)` |
| 8 | 29 | CashbackDistributor | `proposeRevokeRole(ESCROW_ROLE, old P2PEscrow)` |
| 9 | 30 | old NiaraSettlement | `proposeRevokeRole(SETTLEMENT_OPERATOR_ROLE, operator)` |
| 10 | 31 | old NiaraSettlement | `proposeRevokeRole(DEFAULT_ADMIN_ROLE, deployer)` |
| 11 | 32 | old NiaraSettlement | `executeRevokeRole(SETTLEMENT_OPERATOR_ROLE, operator)` |
| 12 | 33 | CashbackDistributor | `executeRevokeRole(SETTLEMENT_ROLE, old NiaraSettlement)` |
| 13 | 34 | CashbackDistributor | `executeRevokeRole(ESCROW_ROLE, old P2PEscrow)` |
| 14 | 35 | CashbackDistributor | `executeGrantRole(SETTLEMENT_ROLE, new NiaraSettlement)` |
| 15 | 36 | CashbackDistributor | `executeGrantRole(ESCROW_ROLE, new P2PEscrow)` |
| 16 | 37 | new NiaraSettlement | `executeGrantRole(SETTLEMENT_OPERATOR_ROLE, operator)` |
| 17 | 38 | ListingRegistry | `executeSetSettlement(new NiaraSettlement)` |
| 18 | 39 | old NiaraSettlement | `executeRevokeRole(DEFAULT_ADMIN_ROLE, deployer)` |

### Simulation (2026-12-18, nothing broadcast)

- **Phase 1 dry run** (`--sig "run(uint256)" 84532 --rpc-url base_sepolia`, no
  `--broadcast`): chain 84532, transactions 1 to 10 above. Their gas limits add up to
  6,632,843 at the default 130% multiplier, which is 0.0000730 test ETH at 0.011 gwei. The
  deployer holds 0.00294 test ETH. The preflight budget is `PHASE1_DEPLOYER_GAS` = 6,000,000
  of forge's own estimate.
- **Rehearsal of both phases:** all 18 transactions. `verifyMigration` passes and no execute
  is left.
- **Fork test** (`test/fork/RedeploySettlementBaseSepolia.t.sol`, `--fork-url base_sepolia`,
  block 73388819): both phases on the real state, then:
  - the old NiaraSettlement rejects the operator and has no admin left;
  - the new one settles 1 tEQTY for 25 mock USDT (fee 0.125) with a deadline, emits the
    `Settled` event the engine already filters, and refuses an expired match;
  - a tBOND deal executes on the new escrow;
  - a deal opened in the old escrow can only be cancelled.

  The test is skipped unless the fork is Base Sepolia, so a plain `forge test` never reaches
  the network.
- **Predicted addresses**, valid only while the deployer's nonce is still 22:
  NiaraSettlement `0xfDEF67ED2B3b0B30e16dB4834a7Ff74eB0C5c8dE`, P2PEscrow
  `0x003134CA646a56885D903bccf60036D7278d51d7`. Phase 1 prints the real ones.

**Robinhood Chain testnet and Tempo testnet (2026-12-18).** These ran with forge 1.11.0, and
with Windows forge 1.7.1 where noted:
- the phase 1 dry run (`--sig "run(uint256)" <chain id>`, no `--broadcast`);
- the two-phase rehearsal;
- a replay of all 18 calls on each chain's own node with `eth_simulateV1`, phase 1 in one
  block and phase 2 in a block one timelock later;
- the fork tests.

Balances and nonces are as read that day.

| | Robinhood Chain testnet | Tempo testnet |
|---|---|---|
| `cast chain-id` | 46630 | 42431 |
| Deployer nonce, balance | 22, 0.00537 test ETH | 16, 999,999.96 pathUSD |
| Timelock delay (all four contracts) | 3600 s | 3600 s |
| `--gas-estimate-multiplier` | 200 | 200 with forge 1.11.0, 700 with forge 1.7.1 |
| Phase 1 gas limits (10 transactions) | 10,126,526 (forge 1.11.0), 10,204,380 (forge 1.7.1) | 52,084,682 (forge 1.11.0, x200), 45,142,307 (forge 1.7.1, x700) |
| At most, at the current max fee | 0.000203 test ETH (0.02 gwei) | 0.067 pathUSD (1.28e9 attodollars per gas) |
| Phase 1 gas used on the node | 5,068,844 (NiaraSettlement 1,839,035, P2PEscrow 2,802,608) | 25,618,868 (NiaraSettlement 9,608,035, P2PEscrow 13,971,008) |
| Phase 2 gas used on the node | 30,937 to 53,397 per execute | 43,671 to 48,319 per execute |
| Gas preflight, phase 1 | ok: needs 0.00024 test ETH | ok: needs 0.015 pathUSD |
| Rehearsal | 18 calls, nonces 22 to 39; `verifyMigration` passes | 18 calls, nonces 16 to 33; `verifyMigration` passes |
| Fork test | `RedeploySettlementRobinhood.t.sol`: 3 of 3 pass | `RedeploySettlementTempo.t.sol`: 3 of 3 pass |
| New NiaraSettlement (predicted) | `0xfDEF67ED2B3b0B30e16dB4834a7Ff74eB0C5c8dE` | `0x1cdc41ce1b19cB2dabD07d1e413AC5736782c33F` |
| New P2PEscrow (predicted) | `0x003134CA646a56885D903bccf60036D7278d51d7` | `0x3F1C65FDd5e5Ac347C097A1464B9e29F7bf91ad5` |

- **Robinhood shares Base Sepolia's predicted addresses**, because the deployer is at nonce
  22 on both chains. Both chains' predictions hold only while that nonce is unchanged.
- **Nothing is missing.** The deployer can pay on both chains, and the listing authority
  and operator sign nothing in the redeploy.
- **Robinhood, the low limit of transaction 5.** Forge 1.11.0 knows chain 46630 as an
  Arbitrum chain, so its dry run asks the node for every gas limit. Forge 1.7.1 does not
  know the chain and uses its own estimate. In 1.11.0's dry run, transaction 5
  (`proposeGrantRole` on the new NiaraSettlement) gets only 47,394. The node priced a call to
  a contract that does not exist yet as a plain transfer (23,697 x 200%), and replayed with
  that limit, the call runs out of gas.

  It is a dry-run artifact. For such chains forge 1.11.0's broadcast code
  (`crates/script/src/broadcast.rs`) sends one transaction at a time, waits for each
  receipt, and re-estimates the next with the node just before sending. By then the
  contract exists.

  Forge 1.7.1 signs its own estimates x 200: 113,164 for transaction 5, and all 18 calls
  succeed on the node with its limits.
- **Tempo, phase 1 multiplier.** Forge 1.11.0 simulates Tempo with Tempo's own gas schedule
  (each new storage slot costs about 230k more), so 200 is enough. Its 700 would push both
  creations to its 30,000,000 cap, the whole block's general limit. Forge 1.7.1 prices
  Ethereum gas and needs 700, as in the phase 1 of 2026-11-16.

  Never pass `--tempo.nonce-key`: it moves a forge 1.11.0 broadcast to a lane nonce, while
  the addresses above come from the protocol nonce.
- **Tempo, phase 2 limits.** Granting a role creates a storage slot. On Tempo an
  `executeGrantRole` needs 296,270 gas while it runs (measured on a fork with forge 1.11.0),
  but its receipt shows about 48k after the end-of-transaction refund. In the node replay the
  three `executeGrantRole` calls run out of gas at a 150,000 limit and succeed at 300,000.

  Forge 1.7.1 asks the node for every Tempo transaction just before sending it. On
  2026-11-20 that gave the same calls limits of 591k, which used 48k.

  For the phase 2 dry run on Tempo, use multiplier 200 and check that each
  `executeGrantRole` has a limit of at least 300,000. If any is lower, do not broadcast with
  that forge; use forge 1.7.1.

### Steps (run by hand, one at a time)

Before phase 2, stop the engine's base-sepolia worker. Make sure no base-sepolia match is
pending or settling: the new contract's replay guard starts empty.

```bash
cast chain-id --rpc-url base_sepolia                                            # must print 84532
cast nonce 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url base_sepolia    # 22: the predicted addresses hold
```

Phase 1, dry run first, then broadcast:

```bash
forge script script/RedeploySettlement.s.sol --sig "run(uint256)" 84532 --rpc-url base_sepolia --account niara-evm-deployer
forge script script/RedeploySettlement.s.sol --sig "run(uint256)" 84532 --rpc-url base_sepolia --account niara-evm-deployer --broadcast --slow
```

`--slow` makes forge send each transaction only after the previous one is confirmed and
succeeded. Without it forge sends them back to back, so if a step failed on-chain, the
irreversible revocation of the old admin could already be on its way. Copy the two
`REDEPLOYED_*_84532` lines it prints into `.env`. Wait until the timestamp it
prints (one hour), then run phase 2, dry run first:

```bash
forge script script/RedeploySettlement.s.sol --sig "executeRedeploy(uint256)" 84532 --rpc-url base_sepolia --account niara-evm-deployer
forge script script/RedeploySettlement.s.sol --sig "executeRedeploy(uint256)" 84532 --rpc-url base_sepolia --account niara-evm-deployer --broadcast --slow
forge script script/RedeploySettlement.s.sol --sig "verify(uint256)" 84532 --rpc-url base_sepolia
```

Then move the two addresses into `DEPLOYED_SETTLEMENT_ADDRESS_84532` and
`DEPLOYED_ESCROW_ADDRESS_84532`, empty the `REDEPLOYED_` lines, and check the whole
deployment with `forge script script/Deploy.s.sol --sig "verify()" --rpc-url base_sepolia`.

Source verification on Basescan is optional and separate. Use the addresses phase 1
printed:

```bash
forge verify-contract <new NiaraSettlement> src/NiaraSettlement.sol:NiaraSettlement --chain 84532 --watch \
  --constructor-args $(cast abi-encode "constructor(address,address,address,address,uint256)" \
  0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4 \
  0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f 0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457 3600)
forge verify-contract <new P2PEscrow> src/P2PEscrow.sol:P2PEscrow --chain 84532 --watch \
  --constructor-args $(cast abi-encode "constructor(address,address,address,uint256)" \
  0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 <new NiaraSettlement> 0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f 3600)
```

### Consequences

- **Allowances are per spender**, so every trader approves the new contracts:
  - order book: sellers approve the equity (tEQTY) and buyers approve mock USDT to the new
    NiaraSettlement;
  - P2P: each party approves its leg (tBOND, mock USDT or mock BRL) to the new P2PEscrow.

  The engine's wallets are investor B (`0xEda1…9E06`, seller, tEQTY) and investor A
  (`0x20fF…AE85`, buyer, mock USDT). On 2026-12-18 none of the six role wallets had any
  allowance left to the old pair on those four tokens on Base Sepolia, Robinhood Chain
  testnet or Tempo testnet, so there is nothing to revoke.

  To renew on each chain, every approval goes to that chain's new address:
  - investor B approves tEQTY to the new NiaraSettlement, and investor A approves mock USDT
    to it;
  - the P2P parties approve their leg (tBOND, mock USDT or mock BRL) to the new P2PEscrow.

  The balances there allow the engine's test trades: investor A holds 5,970 mock USDT, 100
  tEQTY and 450 tBOND; investor B holds 9,950 mock USDT, 5,500 mock BRL, 900 tEQTY and 50
  tBOND, on both Robinhood and Tempo.
- **Engine:**
  - the new NiaraSettlement address;
  - the vendored ABI rebuilt from this commit: `settle` gains `uint64 deadline` and its
    selector changes from `0x42c4c017` to `0x332ce398`;
  - two new errors to map: `ZeroDeadline()` (`0xf728a305`) and
    `SettlementExpired(bytes16,uint64,uint256)` (`0x73e78319`);
  - the deadline is `expiresAt - 1`: the contract's deadline is inclusive and the spec's
    `expiresAt` is exclusive;
  - `Settled` is unchanged (topic0 `0x78158ae8…8fae4d`);
  - settlement logs start at the new contract's deployment block. The registry did not
    move, so the listing sync's `fromBlock` stays as it is.
- **Database:** once a chain's phase 2 is verified, its `public.chains.settlement_program`
  becomes the new NiaraSettlement. The engine's listing sync writes it from
  `config/evm-testnets.json` (`contracts.settlement` of that chain), or directly. Each
  chain's `quote_asset` stays mock USDT, `0x4ED579b02B53d050624c0F04Fb1F4D9b1d347457`.

  | Row `id` | `settlement_program` (predicted; use the address phase 1 prints) | `quote_asset` |
  |---|---|---|
  | `base-sepolia` | `0xfDEF67ED2B3b0B30e16dB4834a7Ff74eB0C5c8dE` | unchanged |
  | `robinhood-testnet` | `0xfDEF67ED2B3b0B30e16dB4834a7Ff74eB0C5c8dE` | unchanged |
  | `tempo-testnet` | `0x1cdc41ce1b19cB2dabD07d1e413AC5736782c33F` | unchanged |

  For example: `update public.chains set settlement_program = '<new NiaraSettlement>' where id = 'robinhood-testnet';`

  In `config/evm-testnets.json` the engine moves the chain's `contracts.settlement` to the
  new address. Settlement logs start at the new contract's creation block, while the listing
  registry's `fromBlock` stays.
- **This README:** once broadcast, the new addresses, transactions and their build
  provenance go under "v1 deployments".

## HyperEVM testnet: full deployment plan (simulated, nothing broadcast)

HyperEVM testnet (998) has no Niara deployment. This is the plan for the v1 stack: deploy
phase 1, phase 2, the mock currencies and the demo instruments the engine needs, with the
deadline version of NiaraSettlement. The figures below are a simulation; nothing has been
broadcast. Every step needs an explicit request, and the user runs `--broadcast`.

### What must be true before any broadcast

1. **The deployer is a HyperCore user.** On 2026-12-18 it is not: the info API's
   `userRole` returns `"missing"`, and `spotClearinghouseState` shows no balance. The only HyperCore trace
   is 0.0001 HYPE under `evmEscrows`, a field the docs do not describe; it is probably HYPE
   the deployer sent to the HYPE system address (`0x2222…2222`). Hyperliquid's dual-block page: "Like any
   action, this requires an existing Core user to send." and "Like any EOA, the deployer
   address can be converted to a Core user by receiving a Core asset such as USDC." So the
   deployer receives a Core asset on HyperCore testnet (for example USDC sent from a Core
   account). Then check, in PowerShell:

   ```powershell
   Invoke-RestMethod -Method Post -Uri https://api.hyperliquid-testnet.xyz/info -ContentType 'application/json' -Body '{"type":"userRole","user":"0x7667C862d1586D3D15298d38a7a8FBD7afC214c3"}'   # role must be "user"
   ```

2. **Big blocks are on for the deployer.** The dual-block page: "Fast block duration is set
   to 1 seconds with a 3M gas limit." and "Slow block duration is set to 1 minute with a 30M
   gas limit." Phase 1 has two transactions above 3M: ListingRegistry (limit 5,266,314) and
   P2PEscrow (3,643,390).

   "Developers can deploy larger contracts as follows: Submit action `{"type":
   "evmUserModify", "usingBigBlocks": true}` to direct HyperEVM transactions to big blocks
   instead of small blocks." Turn it on with steps 1 to 4 of "HyperEVM big blocks" in
   "Network quirks" (`script/hyperevm/BigBlocks.s.sol`, a signature from the deployer's
   keystore, the request to the exchange endpoint). Then check that
   `cast rpc eth_usingBigBlocks 0x7667C862d1586D3D15298d38a7a8FBD7afC214c3 --rpc-url hyperevm_testnet`
   prints `true`. On 2026-12-18 it prints `false`.

   "Note that this user state flag is set on the HyperCore user level, and must be unset
   again to target small blocks." So after phase 1, run
   `forge script script/hyperevm/BigBlocks.s.sol --sig "runDisable()"` and the same steps.
   Phase 2 and the demo fit small blocks.
3. **With forge 1.11.0, add `--disable-block-gas-limit` to phase 1** (the dry run and the
   broadcast). Without it the run fails inside forge before anything is sent: the fork's
   latest block is a small block, and forge 1.11.0 runs the ListingRegistry creation with
   exactly 3,000,000 gas, which runs out. `--block-gas-limit 30000000` does not change that.

   Forge 1.7.1 (Windows) does not need the flag. Both versions produce the same 11
   transactions with the same gas limits. Neither re-estimates on chain 998, so forge signs
   the limits below.
4. **The listing authority holds HYPE before phase 2.** It signs the two currency listings
   and holds 0 today: it needs at least 0.0000572 HYPE. The demo's top-up comes later (step 4
   below), so it cannot cover phase 2.

### Simulation (2026-12-18)

The phase 1 dry run with forge 1.11.0 (`--disable-block-gas-limit`) and with forge 1.7.1,
plus the fork test `test/fork/HyperEVMDeployPlan.t.sol` (below):

| | |
|---|---|
| `cast chain-id` | 998 |
| Deployer nonce, balance | 1, 0.0081978 HYPE |
| Latest block gas limit | 3,000,000 (small block); `eth_bigBlockGasPrice` 0.1 gwei, as the base fee |
| Timelock delay | 3600 s (`TIMELOCK_DELAY`) on all four contracts |
| `--gas-estimate-multiplier` | 130 (forge's default; the preflight's default for 998) |
| Phase 1 | 11 transactions, nonces 1 to 11; gas limits 15,749,600; at most 0.00315 HYPE at 0.2 gwei |
| Gas preflight, phase 1 | ok: needs 0.00338 HYPE |

**Predicted addresses (PLANNED, valid only while the deployer's nonce is 1).** Phase 1
prints the real ones.

| Nonce | Contract | Address | Gas limit |
|---|---|---|---|
| 1 | Mock USDT (test token, no value) | `0x262422490d3829556aFFAC970B9B2B7D093d500B` | 861,697 |
| 2 | Mock BRL (test token, no value) | `0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f` | 861,666 |
| 3 | ListingRegistry | `0x4b10fF1a44Aca4118F75b1f326cC2EE46b73ADD4` | 5,266,314 (big block) |
| (3) | AssetTokenFactory, created by the registry | `0x2C95957803a24c7aa177a323Ce605bC27eb3834b` | |
| 4 | CashbackDistributor | `0x14C6F9DeD6C97F67149B4305c57331F9d3820B6F` | 2,346,843 |
| 5 | NiaraSettlement (with the deadline) | `0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361` | 2,390,745 |
| 6 | P2PEscrow | `0xEDdFc43FE0aB66af60935467dBD8fA4b232663EA` | 3,643,390 (big block) |
| 7 to 11 | the five proposals: `SETTLEMENT_ROLE`, `ESCROW_ROLE`, `LISTING_REGISTRY_ROLE`, `SETTLEMENT_OPERATOR_ROLE`, `proposeSetSettlement` | | 73,478 to 77,819 |

**Warning: these addresses mean different contracts on the other chains.** On Base Sepolia,
Robinhood and Tempo the deployer started at nonce 0. On HyperEVM nonce 0 is already spent,
probably by that HYPE transfer to HyperCore. This is unverified: the public RPC keeps no
history and the chain has no working explorer. So every address shifts by one:
- `0x2624…500B` is mock BRL elsewhere, and mock USDT here;
- `0x14C6…0B6F` is the old NiaraSettlement elsewhere, and the CashbackDistributor here;
- `0xd4b7…E361` is the old P2PEscrow elsewhere, and NiaraSettlement here.

Every configuration (the engine's `config/evm-testnets.json`, `public.chains`, `.env`)
takes HyperEVM's addresses from its own phase 1 output. Never copy them from another chain.
The alternative is a fresh deployer at nonce 0 for 998, which would make a different
wallet admin there. That is a decision for the user before phase 1.

**Funding, from the fork test's preflight figures** (maximum costs at forge's max fee of
0.2 gwei, twice today's base fee):

| Phase | Deployer | Listing authority | Others |
|---|---|---|---|
| Phase 1 | 0.00338 HYPE | | |
| Phase 2 | 0.0000975 | 0.0000572 (holds 0: **missing**) | |
| Demo `run()` (top-up and three flows) | 0.004914 (0.004875 of it is the five top-ups of 0.000975) | covered by the top-up | operator, issuer, investors: covered by the top-up |

- If every phase cost its maximum, the deployer would need 0.0083915 HYPE: 0.000194 more
  than it holds, or 0.000255 more if it also funds the listing authority.
- Spent at today's base fee, phase 1 costs about 0.0012 HYPE (12.06M gas, "Network
  quirks"). The whole plan then leaves the deployer about 0.0019 HYPE.
- Each phase's preflight checks the real balance before it sends anything.

**Fork test** (`forge test --match-path test/fork/HyperEVMDeployPlan.t.sol --fork-url
hyperevm_testnet --disable-block-gas-limit -vv`, block 72591857, both tests pass). With the
real role wallets and the deployer at its real nonce:
- phase 1 puts every contract at the address above;
- after the timelock, phase 2 passes `verifyWiring`;
- the three demo flows then run and check themselves:
  - tEQTY is listed as Equity, issued, settled through NiaraSettlement (fee 50 mock USDT)
    and its cashback withdrawn;
  - tBOND is listed as FixedIncome and dealt through P2PEscrow;
  - a mock BRL for mock USDT deal executes.

The test is skipped unless the fork is 998. Without the flag it fails under forge 1.11.0,
for the reason in point 3.

### What the engine needs on 998

All values are predicted. The demo instruments come from the factory at its nonces 1 and 2,
so they hold only if the demo is the first to create instruments there.

| Item | Value |
|---|---|
| Mock USDT (quote asset, fee token) | `0x262422490d3829556aFFAC970B9B2B7D093d500B` |
| Mock BRL (currency, P2P only) | `0x883081A2f4D1860aa92f03Cb3FE0f0aDcEc0C58f` |
| tEQTY, Niara Demo Equity (TEST), Equity, order book, 18 decimals | `0xdD9784a2c9118c90eC43F1d908E922a454B20C51` |
| tBOND, Niara Demo Bond 2030 (TEST), FixedIncome, P2P only | `0x9bC96eA2FC8C255E37B04aC45EE1DFCD9901D938` |
| `public.chains` row `hyperevm-testnet` | `settlement_program` = `0xd4b7c1b5DE8AccAf78efFF467e5a33e82B6cE361`, `quote_asset` = `0x262422490d3829556aFFAC970B9B2B7D093d500B` |
| `config/evm-testnets.json`, `hyperevm-testnet` | `contracts`: listingRegistry `0x4b10…ADD4`, settlement `0xd4b7…E361`, cashbackDistributor `0x14C6…0B6F`; `quoteAsset` `0x2624…500B`; operator `0x59ff…78f3`; `fromBlock` = phase 1's first block; `lotSizes` keyed by the addresses above |

The engine's settle used 204,428 gas on Base Sepolia, so the operator stays on small blocks.

## Historical: the July 2026 Sepolia deployment (backed model)

The transactions below are the record of the first Sepolia deployment (2026-07-22),
made with the previous versions of `script/Deploy.s.sol` and `script/Demo.s.sol`, and with
`script/PresentationDemo.s.sol`, which deployed and exercised the backed model
(`AssetToken` + `BackingGateway`) and read the deployer key from `.env`. Those versions
were replaced by the v1 scripts above and `PresentationDemo.s.sol` was removed (all three
are in the git history, last at commit `e8daf42`); the contracts they deployed predate
the `ListingRegistry` and are not the v1 exchange.

**Build provenance** (checked on 2026-12-18): the runtime code of the six contracts in the
table below, read from Sepolia with `cast code`, is byte-identical to a build of `56645fa`,
CBOR metadata included. The only bytes masked were AssetToken's two immutables, which hold
deployment values. `src/`, `test/mocks/`, `lib/` and `remappings.txt` are the same from
`61c45ae` through `31b1f8f`, so any commit in that range builds the same code. The HEAD
checked out at broadcast is **not determined**: no broadcast record for chain 11155111
exists, and the code fixes only the sources, not the commit. The **nPRES** AssetToken in
the second demo's `settle` log below is **not determined** either: the README records no
address for it, so there is no code to compare.

### Demo transactions (Sepolia)

Real run of `script/Demo.s.sol` on 2026-07-22. Contract addresses (deploy phase 1 +
phase 2):

| Contract | Address |
|---|---|
| MockUSDT | [`0x8737...b112`](https://sepolia.etherscan.io/address/0x87374912f372378f94af3f93b36e06126e53b112#code) |
| MockWBTC | [`0xA202...8bb7`](https://sepolia.etherscan.io/address/0xa202111580a6d9afa3f0f7e48fe49de650528bb7#code) |
| CashbackDistributor | [`0x2A08...A1bE`](https://sepolia.etherscan.io/address/0x2a08c09d10f5d6b15c176241317e9ad20d5da1be#code) |
| NiaraSettlement | [`0xd7DE...D178`](https://sepolia.etherscan.io/address/0xd7deabcac261cbdc9bb898baf8e60da1355bd178#code) |
| BackingGateway | [`0x6C90...835c`](https://sepolia.etherscan.io/address/0x6c90bc018d9fc396093cc0394801f4de175e835c#code) |
| AssetToken (nDEMO) | [`0xcE92...b37f`](https://sepolia.etherscan.io/address/0xce920ba910c1ecb8e767f37933b38520892eb37f#code) |

Seller/issuer: `0x8763606AE3C03733AF248cfEF549573e3073101a` (deployer). Buyer:
`0x5E6b075b52684dC3a4d84d13465F02273c05e3eC` (account derived automatically by the
script, for this demo only).

Transaction sequence, in the order it happened:

| # | Step | Transaction | Amounts |
|---|---|---|---|
| 1 | `requestBacking` | [`0x677d...bfeba`](https://sepolia.etherscan.io/tx/0x677d8911650268013fcfa186fece5efe672b0b6ec079f2347d0771006fabfeba) | Backing request for 1,000 nDEMO |
| 2 | `attestBacking` | [`0x30dc...ea8033`](https://sepolia.etherscan.io/tx/0x30dc02748869c5f5286d30c54c7382ef95ad803728fdfb8a301a55edcfea8033) | 1,000 nDEMO attested (custody confirmed) |
| 3 | `mintAttested` | [`0x7290...da23fb`](https://sepolia.etherscan.io/tx/0x729053bb2d16cfee77e8227f26f4c5cf3e2e20a997ba29545cb8ae3559da23fb) | 1,000 nDEMO minted to the seller |
| 4 | Buyer funding (ETH) | [`0x201e...9d5e513`](https://sepolia.etherscan.io/tx/0x201e8bfa9138093dc244a5d3019925199e5059dc7a420615eefe9af6f9d5e513) | 0.01 ETH, only for the buyer's own gas |
| 5 | Buyer funding (USDT) | [`0xd840...781b1b5`](https://sepolia.etherscan.io/tx/0xd840a3a18250caa7670cdfee4d670eee06de57be02250cc462aa7ec16781b1b5) | `MockUSDT.mint`: 10,000 demo USDT |
| 6 | `approve` (AssetToken, seller) | [`0x59b7...e0cae`](https://sepolia.etherscan.io/tx/0x59b7f334df0f24fc62bf3662c575779d898b307578bf86840f3a9e9f336e0cae) | Approval of 100 nDEMO for `NiaraSettlement` |
| 7 | `approve` (USDT, buyer) | [`0x65ff...b522c`](https://sepolia.etherscan.io/tx/0x65fffb2329315038ff1f8c0a207c7a9ade519e21f67933ed952723d49b8b522c) | Approval of 10,000 USDT for `NiaraSettlement` |
| 8 | `settle` | [`0x1e1d...d17b33e`](https://sepolia.etherscan.io/tx/0x1e1ddcc072a7770e9d6e8725b0b6f8a91e129b7b036bc01b22a28d701d17b33e) | 100 nDEMO ↔ 10,000 USDT; **fee retained: 50 USDT** (0.5%) |
| 9 | `withdraw` (cashback) | [`0x87fd...8e0795a6`](https://sepolia.etherscan.io/tx/0x87fdcf2607af747e9a5256f18b6fb7db2895de942d05b3d6bd4f16a38e0795a6) | Issuer withdraws **5 USDT** of cashback (10% of the 50 USDT fee) |

Checked on-chain after the demo: `cashbackBalance(nDEMO, USDT)` went back to 0, and the
issuer/seller's final USDT balance is 9,955 USDT (9,950 net from the sale + 5 of
withdrawn cashback), exactly as expected.

---

## Second demo: roles in distinct wallets (`script/PresentationDemo.s.sol`)

Version for **public presentation**, designed to make explicit that the cashback goes
to a third party outside the trade, not to the buyer or the seller. The key difference
from the first demo (which stays intact, documented above, and was not changed): there
the same deployer held every role; here **each role is its own wallet**:

| Role | Address | Note |
|---|---|---|
| Admin (deployer / governance) | `0x8763606AE3C03733AF248cfEF549573e3073101a` | the usual one; governance only, does not take part in the flow |
| Operator | `0xe37e5C7ee77119CE789f22Df50ccB8ebDFb665eD` | `requestBacking`, `mintAttested`, `settle` |
| Custodian | `0xD3d3323ce7Bce15A27CA38C12c9C2Cef21020252` | `attestBacking` |
| **Issuing company** | `0xf8Eb1CDC6edDE176ee8Dcb57D4BB8Be464e120F8` | `issuerWallet`: receives and withdraws the cashback; **neither buyer nor seller** |
| Seller | `0xdF60E0Da8071028BD2C90656848854De5A5B0b7F` | delivers the `AssetToken` at settlement |
| Buyer | `0xc1051639110730DE92D717d5F0Bd7dC229FAD8AA` | pays at settlement |

The 5 role wallets are derived deterministically from a label (`makeAddrAndKey`,
depending on no private key other than the deployer's) and funded with 0.003 ETH each,
only to pay their own gas.

⚠️ **Important**: this script **reuses the same six contracts already deployed** by the
first demo (addresses in the previous section); it deploys nothing new. It only
**reassigns**, through the timelock, `OPERATOR_ROLE`/`CUSTODIAN_ROLE`
(`BackingGateway`)/`SETTLEMENT_OPERATOR_ROLE` (`NiaraSettlement`) to the wallets above,
**additively**, without revoking the original deployer's roles, and **changes the
`issuerWallet`** of the `AssetToken` (`nDEMO`) from the deployer's wallet to the
"issuing company" above. That change is permanent from now on (the contract design
allows issuer rotation; see "Design decisions"): the cashback credited in the first
demo had already been withdrawn before this change, so nothing in the history
documented above is affected; only cashback generated **from now on** goes to the new
issuing company.

### Phase 1: reassignment scheduled (completed on 2026-07-22)

| # | Action | Transaction |
|---|---|---|
| 1 | `proposeGrantRole` OPERATOR_ROLE→operator | [`0x32b7...019003`](https://sepolia.etherscan.io/tx/0x32b7bbb76050d21473ef1d6737cb0da84880bba44e8e9a3dd88e3116a4019003) |
| 2 | `proposeGrantRole` CUSTODIAN_ROLE→custodian | [`0x4faa...2d3db`](https://sepolia.etherscan.io/tx/0x4faa10237506e3f58b7d28b9e27211b288beccc5474004892ab249bed2e2d3db) |
| 3 | `proposeGrantRole` SETTLEMENT_OPERATOR_ROLE→operator | [`0x02d7...c06246`](https://sepolia.etherscan.io/tx/0x02d789f80ed10648faf2c3506870ed3ccd83607042dc3aa9466a0e8f99c06246) |
| 4 | `proposeSetIssuerWallet` → issuing company | [`0xee29...160882`](https://sepolia.etherscan.io/tx/0xee299db2fa36beabe9e1d56db589dedb8b53571fb5253cddde09ed3208160882) |
| 5-9 | Funding (0.003 ETH each) of the 5 role wallets | [`0xe1f8...9ce62`](https://sepolia.etherscan.io/tx/0xe1f82c0f718169e4f635de78f5e996c78aa1a006336c00f8868edb571c99ce62), [`0x8ab3...c63e75e`](https://sepolia.etherscan.io/tx/0x8ab38a707d803e270395cef88161d58ee448f06a35c383e05c945f730c63e75e), [`0x7750...90a9b8b`](https://sepolia.etherscan.io/tx/0x7750722b0646f091a6454fae5e9604c76acb21e5e5a8f49d0b7c7054390a9b8b), [`0x88a4...9181d1b`](https://sepolia.etherscan.io/tx/0x88a48101086b83297c11978b758bca9db8d6f86ed06aebef0bf4f67359181d1b), [`0xb670...455227`](https://sepolia.etherscan.io/tx/0xb670dee3fa219bd90c4823ea15fd471624354fe4eda9d1a1906395f282455227) |

### Phase 2: reassignment executed (completed on 2026-07-22)

Confirmed on-chain before broadcasting: the `executeAfter` of all 4 proposals had
already passed (`1784754288`) relative to the block timestamp at the time
(`1784754612`). After execution, also confirmed on-chain: the new roles were granted,
the deployer's old roles remain intact (additive reassignment, not a migration), and
`AssetToken.issuerWallet()` now points to the issuing company.

| # | Action | Transaction |
|---|---|---|
| 1 | `executeGrantRole` OPERATOR_ROLE→operator | [`0x205a...3e32c`](https://sepolia.etherscan.io/tx/0x205a98d2c7711913a5310878e2d3db9657e99587ebe63c8122c860382a43e32c) |
| 2 | `executeGrantRole` CUSTODIAN_ROLE→custodian | [`0x932b...5c7ef5`](https://sepolia.etherscan.io/tx/0x932b45385f16b04d1ef0de0c002017979112e3ee56ce31c04597535c1c5c7ef5) |
| 3 | `executeGrantRole` SETTLEMENT_OPERATOR_ROLE→operator | [`0xc1ed...92c30e3`](https://sepolia.etherscan.io/tx/0xc1ed525034b5c49ecfcebc9dcde40832295899203c495a7315f30de4192c30e3) |
| 4 | `executeSetIssuerWallet` → issuing company | [`0x7b76...b3481a6`](https://sepolia.etherscan.io/tx/0x7b76b708331827ae23aa91e82b97ff12d95afca1e71f47cdf1775bb0ab3481a6) |

### Demo (completed on 2026-07-22)

Each step was signed by the wallet of the corresponding role, not by the deployer
(except the demo USDT `mint` to the buyer, which any account can do on the mock):

| # | Step | Signed by (role) | Transaction |
|---|---|---|---|
| 1 | `requestBacking` | Operator `0xe37e...65eD` | [`0x357d...02c599`](https://sepolia.etherscan.io/tx/0x357d5ff52a1b8072cac139f6200e1b13910804f13443ef2904ecd39ec002c599) |
| 2 | `attestBacking` | Custodian `0xD3d3...20252` | [`0x0776...1053a`](https://sepolia.etherscan.io/tx/0x077646d2ab9dbb57698f81332c2ed8920e1bcaf06b7cf963c9741b89cae1053a) |
| 3 | `mintAttested` | Operator `0xe37e...65eD` | [`0x5307...9a08ca`](https://sepolia.etherscan.io/tx/0x5307b7e415581c9065e570c3f0ed87a1108dc5e3f9c7907fc505a57c7e9a08ca) |
| 4 | Demo USDT `mint` to the buyer | Admin/deployer `0x8763...3101a` | [`0x95a4...84d2a`](https://sepolia.etherscan.io/tx/0x95a4b6c60bb490a4aa8eaf42d466a76029b98e9b4ed10632aca733f0e8884d2a) |
| 5 | `approve` (AssetToken) | Seller `0xdF60...B0b7F` | [`0xa667...9e67`](https://sepolia.etherscan.io/tx/0xa6675e20c66243e8e61b00df6c79ccb6f6ff87b3ef677e76b699aa00b7ae9e67) |
| 6 | `approve` (USDT) | Buyer `0xc105...AD8AA` | [`0x5a9d...968e9`](https://sepolia.etherscan.io/tx/0x5a9dfe7e79828e1e6c0483289f82a1c2d8b2b1bab3ba801d8a17b82b709968e9) |
| 7 | **`settle`** | Operator `0xe37e...65eD` | [`0x5bad8660e43bb277517e6de57490ca5ffe77a8a5684122cd978f1dcaf2ecf5a6`](https://sepolia.etherscan.io/tx/0x5bad8660e43bb277517e6de57490ca5ffe77a8a5684122cd978f1dcaf2ecf5a6) |
| 8 | `withdraw` (cashback) | **Issuing company** `0xf8Eb...20F8` | [`0xc6e8...e9224`](https://sepolia.etherscan.io/tx/0xc6e87439dc3e0c77da96b3915574c82a04df578b2c3616cf18692c2fbd2e9224) |

#### The `settle` transaction, log by log

Transaction `0x5bad8660e43bb277517e6de57490ca5ffe77a8a5684122cd978f1dcaf2ecf5a6` emits
exactly **6 events**, in the order the contract fires them:

1. `Transfer` (AssetToken nPRES): seller → buyer, **100 nPRES**
2. `Transfer` (USDT): buyer → seller, **9,950 USDT** (net payment, fee already deducted)
3. `Transfer` (USDT): buyer → `CashbackDistributor`, **50 USDT** (the whole fee, in the settlement currency itself)
4. `CashbackCredited` (CashbackDistributor): `issuer = 0xf8Eb1CDC6edDE176ee8Dcb57D4BB8Be464e120F8` (**the issuing company, neither buyer nor seller**), **5 USDT**
5. `FeeRecorded` (CashbackDistributor): `feeAmount = 50 USDT`, `cashbackAmount = 5 USDT`, `eligible = true`
6. `Settled` (NiaraSettlement): summarizes the whole settlement: 100 nPRES ↔ 10,000 USDT, `feeCharged = 50 USDT`

**The numbers add up:**

```
Trade:                 100 nPRES  ↔  10,000 USDT
Fee (0.5% of 10,000):                    50 USDT
  Cashback (10% of the fee, to the issuing company):   5 USDT
  Protocol revenue (90% of the fee):                   45 USDT
Seller receives:       10,000 − 50 =  9,950 USDT
```

#### On-chain confirmation that the cashback went to a third party

Final USDT balances, read directly from the contracts after the demo:

| Account | USDT balance | What it is |
|---|---|---|
| **Issuing company** `0xf8Eb...20F8` | **5.000000** (5 USDT) | Exactly the withdrawn cashback; it received nothing from the trade itself |
| Seller `0xdF60...B0b7F` | 9,950.000000 (9,950 USDT) | Only the net from the sale, no cashback mixed in |
| Buyer `0xc105...AD8AA` | 0 | Paid exactly the 10,000 USDT it was funded with |
| `cashbackBalance(nPRES, USDT)` | 0 | This round's cashback fully withdrawn |
| `protocolBalance(USDT)` | 90.000000 (90 USDT) | Accumulated across both demos: 45 USDT from this one + 45 USDT from the first (never withdrawn by the treasury) |

The issuing company, which never took part in the trade as buyer or seller, is the only
account that received the cashback, confirming exactly what the second demo set out to
show: the cashback goes to a third party (the real asset's issuer), not to one of the
trading parties.

---

## Structure

```
src/
  governance/
    TimelockedAccessControl.sol
  interfaces/
    IAssetToken.sol
    IBackingGateway.sol
    ICashbackDistributor.sol
    INiaraSettlement.sol
  AssetToken.sol
  BackingGateway.sol
  NiaraSettlement.sol
  CashbackDistributor.sol
  P2PEscrow.sol
script/
  NiaraScriptBase.sol    (chain guard: the five testnets only; deployed addresses per chain)
  tokens/
    TestnetMockToken.sol (test tokens with no value: mock USDT and mock BRL)
  Deploy.s.sol           (phase 1: deploy + propose the wiring; phase 2 via --sig "executeWiring()")
  Demo.s.sol             (three flows as real transactions, six distinct role wallets)
  LocalSimulation.s.sol  (both deploy phases + the demo in one dry run, local Anvil only)
  RedeploySettlement.s.sol (replaces NiaraSettlement and P2PEscrow, retires the old pair; two timelocked phases)
  RedeploySettlementRehearsal.s.sol (both redeploy phases in one dry run; never broadcast)
  hyperevm/
    HyperCoreL1Action.sol (HyperCore L1-action hashing: msgpack, connectionId, EIP-712 digest)
    BigBlocks.s.sol      (prepares the big-blocks switch for signing; sends nothing)
test/
  mocks/
    MockUSDT.sol                 (6 decimals)
    MockWBTC.sol                 (8 decimals)
    MockBackingGateway.sol       (adjustable totalAttested, to isolate the AssetToken tests)
    MaliciousReentrantToken.sol  (for reentrancy tests)
    MaliciousHookToken.sol       (records what a re-entry saw, for cross-function reentrancy tests)
    TimelockHarness.sol          (minimal concrete instance of TimelockedAccessControl)
  AssetToken.t.sol
  BackingGateway.t.sol
  NiaraSettlement.t.sol
  CashbackDistributor.t.sol
  TimelockedAccessControl.t.sol
  Integration.t.sol              (full flow: backing → settlement → cashback → redemption)
  Invariant.t.sol + invariant/Handler.sol  (stateful fuzzing of the core invariants)
  script/DeployScript.t.sol      (both deployment phases run in-process, on each chain id)
  script/DemoScript.t.sol        (the three demo flows run in-process on a scripted deployment)
  script/LocalSimulation.t.sol   (the rehearsal's Anvil-only guard; the scripts' environment readers)
  script/GasPreflight.t.sol      (the gas preflight and the deploy phases' gas needs)
  script/HyperCoreL1Action.t.sol (HyperCore hashing against the official SDK's signature vectors)
  script/RedeploySettlementScript.t.sol (both redeploy phases in-process: order, idempotency, the retired pair)
  fork/RedeploySettlementForkBase.sol      (both redeploy phases on a fork of a v1 chain; abstract)
  fork/RedeploySettlementBaseSepolia.t.sol (that rehearsal on a Base Sepolia fork; skipped otherwise)
  fork/RedeploySettlementRobinhood.t.sol   (the same on a Robinhood Chain testnet fork)
  fork/RedeploySettlementTempo.t.sol       (the same on a Tempo testnet fork)
  fork/HyperEVMDeployPlan.t.sol            (deploy phases 1 and 2 and the demo on a HyperEVM testnet fork)
  P2PEscrow.t.sol                (every path of the escrow, hostile tokens, log order)
  P2PEscrowInvariant.t.sol + invariant/EscrowHandler.sol
                                 (stateful fuzzing of the escrow: Solana invariants 6 and 7)
```
