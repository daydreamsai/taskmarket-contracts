# Rev033 -- Campaign close guard and edge-case fixes

## Status

Implemented and deployed on 2026-12-14 on Base Sepolia (84532), Tempo Moderato (42431), Base (8453)
and Tempo (4217), in that order, from one commit with a solc build; each diamond reads
`diamondVersion()` 33. Rev033 is one facet cut (`Rev033Upgrade`) on every chain: it replaces
`CampaignFacet` and `SettlementFacet`, adds six `CampaignFacet` selectors (21 in all; the
`SettlementFacet` serves 9) and appends four fields to `AppStorage`. The old facets route nothing.
After each cut the owner lowered the minimum unit price from the 0.10 USDC default to 0.001
(`setCampaignMinUnitPrice(1000)`, change 6).

| Chain                | Diamond                                      | CampaignFacet                                | SettlementFacet                              |
| -------------------- | -------------------------------------------- | -------------------------------------------- | -------------------------------------------- |
| Base 8453            | `0xDDc6cC3e4D11c1f3527B867C7DAD4ED9869C33f7` | `0xabe49Ea052C91181c2aEcaAC3f00697aDd3Ddf3c` | `0xEf10708d966eE53e0f99af37fF9EB5B08D253EA4` |
| Tempo 4217           | `0xF4f4a00011B080EbC1E599A765D8bCE7557B97e7` | `0x4Ebb10CB481e5c8c53Be90EcF5F07d6b9A2AcbC8` | `0x73308162C2627f6678d50F750537D3065cF95306` |
| Base Sepolia 84532   | `0x0A24E9c3b9E31B8258329e187470ACc16497Cec7` | `0xF689748F473B9e7ed48E02Ee0FFFE094EF71E014` | `0xe0ebB7D87ec7C6aEdf15879C73D9E73eD9CB681F` |
| Tempo Moderato 42431 | `0xd9f2210Dcf1AabA46804e83876606E229323F29b` | `0x03E32465711F7d99bAC4f5bD888AB1fDd0523E9a` | `0x75c59E084D19887db4bCa863F99AbbC7DDCdbF65` |

## Motivation

A security review of rev032 campaign mode found five defects. None lets anyone take funds that are
not theirs, but each breaks a promise the rev032 document makes to entrants, to the requester, or to
the escrow books:

- **A settler weakened just before a close.** The settler is fixed only once a campaign is
  closing. A requester could revoke the settler or cut its allowance and then close at once: the
  pending entries were neither paid nor visibly rejected, and `finishCampaign` refunded the held
  units. The rev032 document said this could not happen. (Change 1.)
- **Unbounded rejection by the settler.** Rejections did not count against the settler's
  allowance, so a capped settler, a compromised one included, could reject every pending entry,
  even while settlement was paused or the campaign was closing, when the requester cannot revoke
  it. (Change 2.)
- **Completed feedback for a campaign left undecided.** A campaign that paid one entry and then
  lapsed with entries still pending, by expiry, by `finishCampaign` or by running out of budget,
  gave the requester the `completed` feedback. (Change 3.)
- **A blocklisted requester stopped the campaign from ending.** Every ending refunds the rest of
  the budget to the requester. A USDC-blocklisted requester made that transfer revert, so the last
  settle batch of a closing campaign (and with it the last entry's payment), `finishCampaign` and
  `refundExpired` all reverted and the held units were stuck. (Change 4.)
- **A global pause eats the settle windows.** `closingUntil` and the settle grace after expiry are
  absolute times. A diamond pause across either takes that time away from the settler. (Change 5,
  operational.)

## Changes

### 1. `closeCampaign` waits a decision window after the settler is weakened

**Rule.** `setCampaignSettler` records the time of any change that weakens the settler in
`campaignSettlerWeakenedAt[taskId]`. A change weakens the settler when there was a settler and the
change:

- replaces it with another address, or revokes it (zero); or
- keeps it with less room than it has left: a cap where there was none, or a new cap below the old
  cap less what the settler has used of it (`settlerPaid`). Room, not the raw cap, decides, because
  a re-set counts from zero: a cap of 100 with 95 used leaves 5, so re-setting it to 50 gives the
  settler more room and is no weakening.

Naming a settler where there was none, giving it as much room or more, lifting the cap, and setting
the same settler and cap again are not weakenings and record nothing.

While any entry is pending, `closeCampaign` reverts `SettlerChangeTooRecent(closableAt)` until
`closableAt = campaignSettlerWeakenedAt + decisionWindowSecs` (the seven-day default when zero),
measured with `block.timestamp < closableAt`. The revert reports `closableAt` capped at the settle
grace's end, so a client never waits for a time after which `closeCampaign` refuses anyway
(`SettleGraceOver`); a wait that runs past the grace means no close. With no entry pending, nothing
is at risk and the close goes through at once. A campaign never weakened
(`campaignSettlerWeakenedAt` zero) is never held.

**The simplest rule, written down.** The wait always runs from the last weakening. Restoring a
settler within the window, or naming a stronger one, does not clear it or shorten it; a later
weakening moves it later. This is stricter than comparing the settler now with the one in effect a
window ago (which would let a restored settler close at once), and needs one timestamp per campaign
instead of a history of settlers. The setter itself is never delayed, so a requester can always
revoke a settler it suspects straight away; only the close waits.

**What the hold-back now guarantees.** The hold-back covers the settler of record at the close, and
that settler cannot have been weakened in the decision window before it. A requester who stops
settlement must do so on chain (`CampaignSettlerSet`) a full decision window before closing, during
which the campaign stays open, entrants and the platform can see it, and nothing is refunded. It
still does not guarantee payment: the requester may reject entries (visibly), and a requester who
revokes the settler and never closes recovers the pending entries' units at expiry through
`refundExpired`, as before, now without the completed feedback (change 3). If the window would end
after the settle grace, the campaign cannot be closed and ends by `refundExpired`.

**Weakenings before the cut are not recorded.** The field is new and reads zero on every campaign at
the cut, so a settler weakened under rev032 in the window before the cut does not hold a close made
after it.

**Gas.** `closeCampaign` reads one more slot; `setCampaignSettler` writes one more slot on a
weakening.

### 2. A settler's rejections count against its allowance

`rejectCampaignEntries` called by the settler counts each rejection it makes in `settlerPaid`, the
counter its payouts use, and skips an entry as `AllowanceExhausted` once `settlerPaid` reaches a
nonzero `settlerAllowance`, exactly as a settle batch does. A separate rejection allowance was not
added: one cap over everything the settler decides is the simpler model, and needs no new parameter
or storage. The requester's own rejections are never counted. The field keeps its name,
`settlerPaid`, so the `getCampaign` ABI is unchanged; it counts payouts and rejections since the
settler was last set.

**The compromised-settler bound.** A settler with allowance `A` can make at most `A` payouts and
rejections combined since it was last set, and each payout only to a worker who signed its own
entry, at the frozen price, to the payout address bound at entry. While the campaign is open the
requester can revoke it at any time. While closing it cannot be revoked, so a capped settler can turn
down at most the allowance it has left. With no cap (zero, the default) a compromised settler can
still reject every pending entry; the money goes back to the requester, never to the settler, and a
requester who wants rejection bounded sets an allowance.

### 3. Completed feedback only when no entry is left pending

The requester's one `completed` feedback is sent only when the campaign ends having paid an entry
and with no entry pending: every entry was paid or rejected. That holds for every ending: a batch
that spends the budget, a close or batch that leaves nothing pending, `finishCampaign`, and
`refundExpired`. A campaign that ends with entries still pending sends the requester no feedback.

No existing key fits that ending. `requester_timeout` is the decision-lapse key, sent when a Bounty
or Benchmark requester leaves submitted work unjudged past its window; its default is -100 and it
blames the requester. Entries can be left pending at a campaign's end for reasons that are not the
requester's: the budget ran out before every entrant could be paid, a Proven entrant fell below the
thresholds, a payout was blocked, or the platform's settler stopped. So rev033 sends nothing there,
rather than send a key that says something false. The status is unchanged: Accepted when any entry
was paid, otherwise Cancelled, or Expired through `refundExpired`.

### 4. A refund the token refuses is parked for the requester

Every campaign refund to the requester, the close refund, the end refund in `CampaignFacet` and the
expiry refund in `refundExpired`, goes through `LibCampaign.refundRequester`. It adds the refund to
the settlement record and tries the transfer. If the transfer reverts or returns false (a
USDC-blocklisted requester, or a paused token), it does not revert: it adds the amount to
`campaignRefundsOwed[requester]` and to `campaignRefundsParked`, and emits
`CampaignRefundParked(taskId, requester, amount)`. The action that ended or closed the campaign
completes, so the last settle batch pays its entry, `finishCampaign` and `refundExpired` end the task,
and a close with a blocked requester still holds its units.

**Escrow.** The task's escrow record releases as usual (an ended task owes nothing), and
`refundRequester` adds the parked amount to `totalLiabilities` in the same call, so the parked money
stays a liability of the diamond until it is claimed. Each money-moving call still ends with
`balanceOf(diamond) >= totalLiabilities`. Across every campaign action, `totalLiabilities` equals what
the open tasks hold plus `campaignRefundsParked`.

**Claim.** `claimCampaignRefund(requester)` pays everything parked for `requester` to `requester`,
and only to it. Anyone may call it, so a requester whose address can receive again, or anyone on its
behalf, can push the payment. It reverts `NothingToClaim` when nothing is owed, and lets a failed
transfer revert, leaving the amount owed. It lowers `campaignRefundsParked` and `totalLiabilities` by
the amount, emits `CampaignRefundClaimed(requester, amount)` and checks solvency. It is refused while
the diamond is paused and under a relayed payment, and takes the reentrancy lock. The claim cannot
name another recipient: the refund is the requester's money, and redirecting a blocklisted address's
funds elsewhere is not the protocol's call.

Other modes keep reverting `RefundFailed` on a refused refund; only campaigns, whose endings
entrants depend on, park. A campaign has no project, so its refund is always a direct transfer.

### 5. Global pauses and the settle windows (operational)

`closingUntil` and the settle grace after expiry stay absolute. A global pause blocks settlement and
rejection, so a pause across either window takes that time from the settler and from the requester.
Extending the windows by the pause length would need the diamond to record each pause's start and
total in `AdminFacet` and every window read to add it, a change across facets that rev033 does not
make. The operational rule instead: **no global pause may last longer than the minimum decision
window** (the terms minimum window, 24 hours by default; `termsBounds()`), and a pause should be as
short as the work needs. The rev033 runbook carries it.

### 6. The minimum unit price is an owner-set parameter

Rev032 compiled the minimum unit price into `CampaignFacet` (`LibCampaign.MIN_UNIT_PRICE`, 100000,
0.10 USDC), so changing it took a facet cut. Requesters paying many agents a little (a daily survey
at 0.02 per entry, say) could not price below 0.10, and how low a floor is worth allowing differs by
chain and moves with gas prices.

Rev033 replaces the constant with `campaignMinUnitPrice`, a field appended to `AppStorage`:

- **Default.** Zero means unset and reads as `LibCampaign.DEFAULT_MIN_UNIT_PRICE`, 100000 (0.10
  USDC), the rev032 floor. The cut writes nothing, so it changes no live behaviour.
- **Setter.** `setCampaignMinUnitPrice(uint256 newMinimum)`, diamond owner only
  (`LibDiamond.enforceIsContractOwner`, the same role as `setMaxCampaignBatch`). It reverts
  `CampaignMinUnitPriceTooLow()` below `LibCampaign.MIN_UNIT_PRICE_FLOOR`, 1 base unit, so the
  minimum is never zero, and `CampaignMinUnitPriceTooHigh()` above `LibCampaign.MIN_UNIT_PRICE_CEILING`,
  1000000 (1 USDC, ten times the default and over 5,000 times a worst-case payout's gas on Tempo). The
  ceiling is a sanity bound: a decimals slip (`1000e6`) or a stolen owner key cannot price every new
  campaign out of the chain, while a chain whose gas costs more can still raise the minimum. It emits `CampaignMinUnitPriceSet(previous, current)` with both effective
  values (the default while unset).
- **Getter.** `campaignMinUnitPrice()` returns the effective value.
- **Enforcement.** `createCampaign` reverts `UnitPriceTooLow` below the effective value. The minimum
  applies only at creation: a running campaign keeps its unit price, and raising the minimum does not
  touch its entries or payouts.

After the cut the owner sets 1000 (0.001 USDC) on each chain with `setCampaignMinUnitPrice(1000)`,
per the rev033 runbook.

The floor exists so a payout is worth the gas of sending it. Measured on Tempo in December 2026: a
live three-entry settle batch used 720,210 gas and cost 433 fee-token base units (0.000433 USD; the fee
is gas times 600000000 over 10^12), and a first payout to a new recipient costs at most about 300,000
gas, or 0.00018 USD. 0.001 is over five times that worst case, and batches share their overhead. Gas
per entry on Base costs far less. The settler pays this gas, not the requester, so the floor also
bounds what a cheap campaign can make its settler spend: at most about a fifth of the budget at
0.001 on Tempo. The owner weighs that before setting a value lower still; the 1-unit floor is a
safety bound, not a recommended price.

The floor does not stop sybil entries: one wallet enters once, and campaigns that need more gate entry
with requirements and a track record (Proven) and reject before paying.

## What is cut

| Component        | Rev033                                                                                         |
| ---------------- | ---------------------------------------------------------------------------------------------- |
| Diamond facets   | `CampaignFacet` and `SettlementFacet` replaced; six selectors Added to the new `CampaignFacet` |
| Other facets     | Unchanged                                                                                      |
| Hooks and vaults | Unchanged                                                                                      |

## Storage and layout

`AppStorage` gains four fields at its end, after `maxCampaignBatch`, in this order:

- `campaignSettlerWeakenedAt` (`mapping(bytes32 => uint256)`): the last weakening time per campaign,
  zero for never (change 1);
- `campaignRefundsOwed` (`mapping(address => uint256)`): parked refunds per requester (change 4);
- `campaignRefundsParked` (`uint256`): their sum, included in `totalLiabilities` (change 4);
- `campaignMinUnitPrice` (`uint256`): the owner-set minimum unit price, zero for unset, which reads as
  100000 (change 6).

No field moves. `ITMPCampaign.Campaign` is unchanged (its `settlerPaid` counts rejections too, change
2). `appstorage-layout.snapshot.json` is refreshed with the four fields. All four read zero at the
cut, so nothing is initialised.

## API changes

Added to `ITMPCampaign`, served by `CampaignFacet`:

- `claimCampaignRefund(address requester)`;
- `setCampaignMinUnitPrice(uint256 newMinimum)`, diamond owner only;
- views `campaignRefundOwed(address requester)`, `campaignRefundsParked()`,
  `campaignSettlerWeakenedAt(bytes32 taskId)` and `campaignMinUnitPrice()`;
- events `CampaignRefundParked(bytes32 indexed taskId, address indexed requester, uint256 amount)`,
  `CampaignRefundClaimed(address indexed requester, uint256 amount)` and
  `CampaignMinUnitPriceSet(uint256 previous, uint256 current)`;
- errors `SettlerChangeTooRecent(uint256 closableAt)`, `NothingToClaim()`,
  `CampaignMinUnitPriceTooLow()` and `CampaignMinUnitPriceTooHigh()`.

Behaviour changes on existing selectors: `closeCampaign` (change 1), `rejectCampaignEntries` (change
2), the end of a campaign in `settleCampaign`, `rejectCampaignEntries`, `closeCampaign` and
`finishCampaign` (changes 3 and 4), `setCampaignSettler` (records weakenings), and `refundExpired` for a
campaign (changes 3 and 4), and `createCampaign` checks the owner-set minimum instead of a compiled
one (change 6), 0.10 until the owner sets it. No selector changes or is removed.

## Sizes

Built with solc 0.8.24 via-IR (`make contract evm size-check`), runtime code of 24,576:
`CampaignFacet` 21,221 to 22,310 bytes before change 6's setter and getter, which CI's size check
measures, and `SettlementFacet` 23,699 to 23,617.

## Upgrade

On every chain: `make upgrade <chain> rev033` runs `Rev033Upgrade`. On a diamond at rev032 it pauses
the diamond, Replaces `CampaignFacet`'s fifteen rev032 selectors and `SettlementFacet`'s whole set
with new facets, Adds the six rev033 selectors on the new `CampaignFacet`, sets `diamondVersion` to
33 and unpauses; the runbook sets `FORGE_KEEP_PAUSED=true` so the verify reads run while paused and
the owner unpauses after them. On Tempo each of the three entries is its own transaction, as at
rev031 and rev032.

The step refuses a diamond not at rev032, and refuses a diamond that is already paused unless
`FORGE_RESUME_PAUSED=true`, so it never unpauses a diamond someone else paused. It is resumable: a
rerun at rev033 sends no cut; a Tempo rerun that finds the six selectors already routed by a split
cut that stopped part way Replaces them onto its own new facet instead of adding them, so every
campaign selector ends on one facet; and a Tempo rerun that finds every entry landed (every campaign
and settlement selector on a facet running this build's code, so the replaced facets route nothing)
sends no cut and only bumps the version. A fresh deploy routes the whole `CampaignFacet` and stamps 33.

The pause across the cut is short (two transactions on Base and four on Tempo, plus the verify reads)
and within change 5's rule.

**No rollback once a campaign exists.** Routing the rev032 facets back would strand any parked
refund (rev032 has no claim, though the amount stays counted in `totalLiabilities`), ignore the
recorded weakenings and reopen the four gaps. Every chain has campaign mode on, so the cut has to be
right the first time; a defect found after it is fixed forward in a later revision.

## Tests

- `evm/test/Rev033Campaign.t.sol`: the close guard: revoke then close and an allowance cut then close
  each wait exactly one decision window, a cap with less room moves the wait and a raised cap does
  not, a lower cap that leaves more room (100 with 95 used, re-set to 50) is no weakening, the
  reported time is capped at the settle grace,
  replacement is a weakening, a close with nothing pending goes through at once, restoring the
  settler does not clear the wait, naming a settler where none was and raising, lifting or repeating
  the cap record nothing, and after the window the held units are refunded as before. Rejections: a
  settler's rejections count with its payouts and are skipped as `AllowanceExhausted` once spent,
  the requester's are not counted, an uncapped settler's are counted without a cap, and a capped
  settler rejects no more than its allowance while closing. Feedback: none after expiry, exhaustion
  or `finishCampaign` with entries pending; `completed` once every entry is decided, after a close and
  after expiry. Parked refunds: a blocklisted requester does not stop the close, the last settle batch
  (which pays its entry), `finishCampaign` or `refundExpired`; the parked amount stays in
  `totalLiabilities` and the balance equals the liabilities throughout; the settlement record counts
  it; the claim reverts while the requester is blocked, pays only the requester once it is not,
  reverts `NothingToClaim` after, adds up across campaigns, and is refused while the diamond is
  paused.
- `evm/test/CampaignSolvency.t.sol`: the fuzzed sequence gains settler weakenings and restorations,
  a requester blocklisted and unlisted at random (half the runs start blocked) and claims. After every
  step the balance equals `totalLiabilities`, which equals what the open tasks hold plus
  `campaignRefundsParked`, and every unit funded is paid, held, refunded or parked. At the end the
  campaign can always be ended and every parked refund claimed, leaving only the bystander Bounty owed.
- `evm/test/Rev033Upgrade.t.sol`: the cut puts all twenty-one campaign selectors on one new facet that
  serves nothing else, replaces `SettlementFacet`, keeps every other route, lands the same routing
  through the Tempo split cut and after a split cut that stopped after its Add, only bumps the
  version on a Tempo rerun after every entry landed (the old facets route nothing), refuses a diamond
  not at rev032, refuses a paused diamond unless `FORGE_RESUME_PAUSED` is set, leaves the diamond
  paused under `FORGE_KEEP_PAUSED` with a rerun refusing rather than unpausing it, keeps each entry
  far under Tempo's transaction cap, a rerun sends no cut, and the unset minimum reads 100000 after the
  cut. Stub facets stand in for the rev032
  campaign and settlement facets, so the old facets run other code than this build's, as on a chain.
  `DiamondSelectorParity` walks a diamond through every step to rev033, and `FacetSelectors.t.sol`
  checks the rev033 selectors collide with no routed selector.
- `evm/test/Rev033Campaign.t.sol` also covers the minimum unit price (change 6): unset it reads
  100000 and a create one base unit below reverts `UnitPriceTooLow`; the owner sets it, the getter
  follows and `CampaignMinUnitPriceSet` carries the previous and current effective values; 0 is
  refused with `CampaignMinUnitPriceTooLow`, the 1000000 ceiling is accepted and one above it refused
  with `CampaignMinUnitPriceTooHigh`, leaving the value unchanged, and a non-owner is refused; a create below a stored
  minimum reverts and one at it is created and pays its price; lowered to 1000, a campaign at 1000
  is created and pays 1000; and raising the minimum leaves a running campaign's price and payouts
  alone.
- The rev032 campaign suites (`Campaign.t.sol`, `CampaignGas.t.sol`, `CampaignSolvency.t.sol`) pass
  unchanged apart from the solvency test's additions, `Campaign.t.sol`'s below-minimum price, read
  from `campaignMinUnitPrice()`, and its no-dust fuzz, which lowers the minimum to the 1-unit floor
  and fuzzes prices from there.

## Affected files

| File (under `packages/contracts/`)                                                                                                                                                              | Change                                                                                                                                                       |
| ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `evm/src/facets/CampaignFacet.sol`                                                                                                                                                              | Close guard (1), counted rejections (2), feedback (3), parked refunds and the claim (4), the minimum's setter, getter and check (6)                          |
| `evm/src/facets/SettlementFacet.sol`                                                                                                                                                            | `refundExpired` parks a campaign refund (4) and sends feedback only with none pending (3)                                                                    |
| `evm/src/libraries/LibCampaign.sol`                                                                                                                                                             | `refundRequester`, `transfer`, `decisionWindow` (1, 4); `MIN_UNIT_PRICE` replaced by `DEFAULT_MIN_UNIT_PRICE`, `MIN_UNIT_PRICE_FLOOR` and `minUnitPrice` (6) |
| `evm/src/interfaces/ITMPCampaign.sol`                                                                                                                                                           | Functions, events and errors above                                                                                                                           |
| `evm/src/libraries/LibAppStorage.sol`                                                                                                                                                           | Four appended fields                                                                                                                                         |
| `evm/src/libraries/LibRevision.sol`                                                                                                                                                             | `CURRENT_REVISION` 33                                                                                                                                        |
| `evm/script/upgrades/Rev033Upgrade.s.sol`                                                                                                                                                       | New                                                                                                                                                          |
| `evm/script/lib/FacetSelectors.sol`                                                                                                                                                             | `selectorsAddedRev033`; `campaignFacetSelectors` is the rev032 set plus it                                                                                   |
| `evm/appstorage-layout.snapshot.json`                                                                                                                                                           | The four fields                                                                                                                                              |
| `evm/abi/TaskMarket.json`, `evm/abi/generated/TaskMarket.ts`                                                                                                                                    | The added functions, events and errors                                                                                                                       |
| `evm/test/Rev033*.t.sol`, `evm/test/Campaign.t.sol`, `evm/test/CampaignSolvency.t.sol`, `evm/test/Rev032Upgrade.t.sol`, `evm/test/DiamondSelectorParity.t.sol`, `evm/test/FacetSelectors.t.sol` | Tests                                                                                                                                                        |
