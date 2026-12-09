# Deployment

Each integrator deploys and operates its own vault, and chooses its
validator-selection strategy, registry governance and operational controls first.

1. Choose or implement an `IValidatorRegistry`. The included
   `PlaceholderValidatorRegistry` is an example only; see the
   [README](../README.md#validator-registry) before relying on it.
2. Deploy and configure the registry for every subnet in scope.
3. Deploy the vault set with `script/DeployAlpha.s.sol`, pointed at that registry.
4. Run the verification checks below, then record the addresses and code hashes.

## Registry

`PlaceholderValidatorRegistry(initialOwner)` assigns each subnet one validator at 100%
weight. Updates take effect immediately. Ownership transfers use OpenZeppelin
`Ownable2Step`.

```sh
forge create src/PlaceholderValidatorRegistry.sol:PlaceholderValidatorRegistry \
  --rpc-url <url> --private-key <key> --broadcast \
  --constructor-args <initialOwner>

cast send <registry> 'setValidator(uint256,bytes32)' <netuid> <hotkey> \
  --rpc-url <url> --private-key <owner-key>
```

The hotkey must have an owner record. Downstream `IValidatorRegistry`
implementations must publish only nonzero, distinct hotkeys and weights that sum
to 10000, keep the nonce nonzero once a set is published, and step it by one on
every update.

## Vault set

The deployment script reads four environment variables:

| Variable | Meaning | Default |
| --- | --- | --- |
| `VALIDATOR_REGISTRY` | Address of the deployed registry. | required |
| `VAULT_URI` | ERC-1155 metadata URI, with `{id}` substitution. | `https://example.com/metadata/{id}.json` |
| `RECOVERY_WINDOW` | Length of the recovery window, in seconds; at most 365 days. | 21600 (6 hours) |
| `PARKING_HOTKEY` | An unused 32-byte account id the vault claims for its own coldkey. | required |

Deployment reverts `ParkingHotkeyUnavailable` when another coldkey already owns
`PARKING_HOTKEY` and `RecoveryWindowOutOfRange` when the window is zero or over
365 days.

```sh
forge script script/DeployAlpha.s.sol --rpc-url <url> --private-key <key> --broadcast
```

The script deploys the mailbox and clone logic, the vault with its `CloneFactory`,
the lens, and the two linked libraries. The vault links `VaultClones` and
`VaultAllocation`, the lens `VaultAllocation`, and `VaultAllocation` `VaultClones`;
a manual deploy passes `--libraries src/libraries/<File>.sol:<Library>:<address>`
for each.

`validatorRegistry`, `recoveryWindow`, `parkingHotkey` and `cloneFactory` are
immutable.

## Verification after deployment

- `lens.vault()` returns the vault address.
- `vault.validatorRegistry()`, `vault.recoveryWindow()` and
  `vault.parkingHotkey()` return the intended values.
- `getHotkeyOwner(parkingHotkey)` on the staking precompile `0x0805` returns the
  vault's own coldkey, which is `addressMapping(vault)` on the address-mapping
  precompile `0x080C`, and `getRejectStakingHotkeyGrowth` of that coldkey is true.
- The library addresses embedded in the deployed vault, lens and `VaultAllocation`
  bytecode equal the deployed `VaultClones` and `VaultAllocation` addresses.
- Every address, its runtime code hash and the commit it was built from go into
  the table at the end of this page.

## Runtime compatibility

The vault reads and writes chain state through precompiles. It requires a
chain that honors the rules below, as the Subtensor runtime of the localnet
image pinned in `.github/workflows/e2e.yml` does.

| Precompile | Function | Rule relied on |
| --- | --- | --- |
| Staking `0x0805` | `getHotkeyOwner` | Reports a hotkey's owner record, which an all-subnet hotkey swap carrying the stake away clears; stake operations require that record. |
| Staking `0x0805` | `getHotkeySuccessor` | The edge a per-subnet swap, or an all-subnet swap where the old hotkey held a seat, writes on the old hotkey; it clears when that hotkey becomes a swap destination or registers on the subnet again, or the subnet dissolves. |
| Staking `0x0805` | `getRejectLockedAlpha` | Accounts reject incoming locked alpha by default, and this flag reports that setting. |
| Staking `0x0805` | `getColdkeyRoot` | Reports whether an account carries coldkey-swap history. A swap records none on a destination that already holds settings or state of its own, or when its source has swapped away before. |
| Staking `0x0805` | `getDefaultMinStake` | The minimum a partial unstake enforces, at or above the minimum on same-subnet moves and transfers; the vault applies it to every move, transfer and partial sale. |
| Staking `0x0805` | `getNominatorMinRequiredStake` | The minimum a nominator may hold; the chain can sell smaller positions, or delete them unpaid if the sale fails. |
| Staking `0x0805` | `moveStake` | A same-subnet move enforces the chain's transfer minimum, which is the lower of the two minimums. A move onto a hotkey the caller does not list is refused once its staking list holds 256 entries. |
| Staking `0x0805` | `transferStake` | Delivers alpha to another coldkey on the same subnet; the chain's transfer minimum applies. A receiver reserved as a coldkey-swap destination refuses it. Any other receiver always admits a hotkey it already lists; otherwise only while its list is under the third-party cap and, once it refuses list growth, only a hotkey it owns. |
| Staking `0x0805` | `transferStakeAndHotkey` | Delivers alpha to another coldkey on the same subnet onto a different hotkey, under the same admission rule and minimum. |
| Staking `0x0805` | `setRejectStakingHotkeyGrowth` | Makes the calling account refuse staking-list growth by other accounts; a hotkey it associates to itself still joins its list. |
| Staking `0x0805` | `getStakingHotkeys` | Reports an account's staking list length and one page of at most 64 entries. An entry stays while the account holds stake under that hotkey on any subnet, or a root-dividend record for the pair; dissolving a subnet removes the stake there and leaves the entry. A hotkey swap that carries the account's stake lists the hotkey it lands under. |
| Staking `0x0805` | `removeStake` | A partial unstake enforces the default minimum stake and lowers the caller's `getStake` by at most the requested amount; a full drain of a position clears it, on any subnet. |
| Subnet `0x0803` | `getNetworkRegistrationBlock` | Zero while a netuid is unregistered. |
| Subnet `0x0803` | `getRegisteredSubnetCounter` | Steps on every registration and survives dissolution, so it tells subnet generations apart. |
| Subnet `0x0803` | `getSubnetCapacityConfig` | Its tenth field is the owner's alpha-transfer switch. |
| Subnet `0x0803` | `getSubnetMetadata` | Its second field is the coldkey that owns the subnet. The chain can pay that coldkey its share of emissions as locked alpha, which it cannot refuse. A coldkey that owns no hotkey becomes the owner only through a coldkey swap. |
| Neuron `0x0804` | `tryAssociateHotkey` | Assigns the caller's coldkey as owner only when the hotkey has none, and succeeds silently otherwise. A newly owned hotkey joins the caller's staking list, so the call is refused once that list holds 256 entries. It is also refused for a hotkey reserved as a coldkey-swap destination, which anyone can reserve while it has no owner, and for a hotkey under the chain's hashed or post-quantum account schemes, which only an account of at least that scheme may own. |
| Balance transfer `0x0800` | `transferAll` | Moves the caller's whole free balance to a Substrate account, signed as the caller, crediting it directly. With keep-alive off the amount includes the existential deposit the EVM balance hides, so a fresh destination always admits it and shows what the source showed. |

Two further rules sit outside any single function: the chain refuses a coldkey
swap into an account that is itself a hotkey, which is what keeps mailboxes and
subnet clones clean, and a rejected precompile call consumes all forwarded gas,
which is why the vault checks conditions before calling.

## Deployed artifacts

Each deployment adds a row.

| Network | Contract | Address | Code hash | Deployed at commit |
| --- | --- | --- | --- | --- |
| | | | | |
