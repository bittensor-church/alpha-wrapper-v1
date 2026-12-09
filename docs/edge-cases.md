# Edge cases

Hotkey swaps, ownerless hotkeys and missing backing have a separate
[recovery runbook](recovery.md). This page covers other chain constraints.

## Subnet dissolution

Subtensor dissolves a subnet asynchronously, burns its alpha and distributes the
TAO refund to stake holders, including the vault clone. Pricing an incomplete refund
would misallocate it, so the vault blocks operations priced on the dissolving
generation with `SubnetInDissolutionBlackoutPeriod`.

After cleanup, the old token permanently redeems for its clone's unreserved TAO.
`unwrap` pays pro rata in whole RAO; sub-RAO slices revert
`ClaimBelowNativePrecision` without burning shares. Combining shares with another
holder can clear that rounding boundary. With no unreserved refund, `unwrap`
reverts `NothingToUnwrap` and `previewUnwrap` returns `(0, 0)`.
`sharePrice`, `previewWrap` and `sharesForAlpha` reject dissolved positions.
Accrued `claimTao` entitlements remain available.

A later subnet using the same netuid has a separate token and clone. The old
refund stays redeemable through its cleanup: the vault tells generations apart
by the chain's registration counter.

A refund on an unwrapped deposit's mailbox is collected with
`reclaimTaoFromMailbox(netuid)`.

## Disabled alpha transfers

Disabling alpha transfers blocks wrapping, live alpha exits and alpha mailbox
reclaims. The vault reads the switch first and reverts `AlphaTransfersDisabled`,
so shares and stake are preserved and the caller keeps the gas the chain would
have taken. `unwrapForTao` and `reclaimMailboxAlphaAsTao` unstake instead and stay
available, subject to backing, minimums and pool execution.

## Locked alpha

A coldkey can conviction-lock its alpha on a subnet. The chain refuses to
unstake locked alpha, and a same-subnet transfer carries the lock along once the
sender's unlocked alpha is spent. Accounts refuse incoming locked alpha by
default, but a coldkey swap carries the source's locks onto any account that is
not a hotkey.

The vault keeps locked alpha out of backing:

- Mailboxes and subnet clones are created through `createMailbox` before they
  are funded. Creation rejects a candidate that carries a lock, swap history,
  hotkey ownership or staking-list entries, or that owns the subnet it is
  created for (`CloneContaminated`; retry with a fresh UID), then makes each
  accepted account a hotkey, a mailbox its own and a subnet clone its owner
  contract's, because the chain refuses coldkey swaps into existing hotkeys
  even at zero stake, and has both refuse staking-list growth by others.
- `wrap` reverts `LockedDeposit` while the caller's mailbox holds a lock.
- Priced operations and quotes revert `LockedBacking` while the subnet clone
  holds a lock. The lock blocks the clone as a whole, because the locked stake
  can sit under any of its hotkeys.
- `reclaimAlphaFromMailbox` refuses a locked mailbox when the destination
  rejects locks; `reclaimMailboxAlphaAsTao` refuses any locked mailbox. Both fail
  before the chain can refuse and burn the forwarded gas.
- A mailbox may become a subnet owner and receive locked alpha, which blocks
  deposits from it.

## Minimum stake size and rounding

The chain uses TAO-denominated minimums: higher for partial unstakes, lower for
transfers and same-subnet moves. The vault applies the higher one to every move,
transfer and partial sale as a conservative floor, so alpha worth less waits until
it grows. A precompile rejection consumes forwarded gas.

- Small deposits revert `DepositTooSmall`; top up the mailbox to retry.
- Small alpha exits revert `WithdrawTooSmall`. Internal moves can instead fail
  `GatherBelowFloor` or `ConsolidationBelowFloor`.
- Small weight-alignment moves are skipped. Current share value uses total stake;
  the changed allocation can affect future emissions.
- On a zero EVM price read, deposit, gather and consolidation checks defer to
  the chain; weight-alignment moves skip.

Full stake drains on the TAO exit bypass the minimum. Partial exits must clear
the post-fee minimum, so a small holder can need a top-up or combined shares on
the TAO route too. See [exit options](user-guide.md#native-tao-market-sale).

## Dust sweeps and rotation leftovers

After a partial unstake, the chain may sell a below-threshold remainder, or
delete it unpaid if the sale fails.
The vault avoids sales that would sweep other holders' backing into the caller's
payout. If a sweep still happens, the caller keeps its TAO and the remaining
holders bear the swept alpha. Unsold alpha is refunded as shares, except a
full-supply exit discards a sub-floor remainder.

A dropped validator's dust can block consolidation if no balance is large enough
to carry it. A later deposit can supply that balance because it lands before
consolidation. A full-supply TAO exit avoids consolidation, subject to its own
checks.

The chain's root can raise the minimum a nominator may hold and sweep every
smaller position. A vault slot swept that way arrives as TAO on the clone,
claimable by holders, or is deleted unpaid if the sale fails. Either way the
record reads short and the lens reports the undeclared-shortfall sentinel. A
watcher handles it under the [recovery runbook](recovery.md#watcher-runbook).

## Stray TAO and alpha

Unsolicited TAO on a live clone enters a per-share claim index at the next share
balance change or claim. Claims survive full
exits and pay whole RAO, retaining finer residue.

TAO arriving at zero supply stays unassigned until shares exist. Unindexed TAO
present when dissolution starts, and later arrivals, instead back the dissolved
refund. Already-indexed claim liabilities stay separate.

Third-party alpha under tracked hotkeys increases backing. A clone admits
third-party alpha only onto a hotkey it already lists; alpha it holds on another
subnet is an [accepted risk](security-model.md#other-accepted-risks). Mailbox
wraps collect only the mailbox's own hotkey. Other vault alpha joins the position
through `syncBacking` while backing is missing or through `recoverStray`, under the
[recovery runbook](recovery.md#watcher-runbook);
alpha recovered after a write-off follows the
[late-recovery policy](security-model.md#recovery-window-tradeoff-and-late-recovery-attack).

A full-supply `unwrapForTao` attempts to sell all located alpha, including any
left when supply was zero; the last holder receives the proceeds. An alpha
`unwrap` still uses virtual-offset pricing.
