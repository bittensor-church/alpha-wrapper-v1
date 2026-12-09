"""The deployed-localnet handle every scenario drives.

Environment bundles the addresses and ids produced by
bootstrap.build_environment() with typed on-chain getters (stakes, shares,
prices, quotes) and scenario actions (vault sends, deposits, share transfers,
validator rotations, revert assertions).
"""
import math
import re
import secrets
import time
from dataclasses import dataclass
from typing import List, Optional, Tuple

from . import chain, config, extrinsics, substrate, validators


def random_bytes32() -> str:
    """A fresh 32-byte value, hex-encoded: a creation UID or an unused hotkey."""
    return "0x" + secrets.token_hex(32)


def read_stake(hotkey_pubkey: str, coldkey_pubkey: str, netuid: int, block: Optional[int] = None) -> int:
    """Alpha stake (RAO) for a single (hotkey, coldkey, netuid) from the
    staking precompile, live or as of `block`."""
    return int(chain.cast_call(
        config.STAKING_PRECOMPILE, "getStake(bytes32,bytes32,uint256)(uint256)",
        hotkey_pubkey, coldkey_pubkey, netuid, block=block,
    ))


@dataclass
class Environment:
    netuids: List[int]
    token_ids: List[int]
    # Flat, parallel lists: index = subnet_index * VALIDATORS_PER_SUBNET + validator_index.
    hotkey_pubkeys: List[str]
    hotkey_ss58s: List[str]
    vault_address: str
    lens_address: str
    validator_registry_address: str
    wrapper_substrate_coldkey: str
    observation_block_start: int
    registry_block_start: int
    registry_block_end: int
    registry_update_receipts: List[dict]
    weighted_registry: bool = False

    def netuid_of(self, token_id: int) -> int:
        """The subnet a token of the bootstrap generation belongs to."""
        return self.netuids[self.token_ids.index(token_id)]

    def subnet_hotkey_pubkeys(self, subnet_index: int) -> List[str]:
        """The three validator hotkeys registered on the subnet at `subnet_index`."""
        start = subnet_index * config.VALIDATORS_PER_SUBNET
        return self.hotkey_pubkeys[start:start + config.VALIDATORS_PER_SUBNET]

    def subnet_hotkey_ss58s(self, subnet_index: int) -> List[str]:
        """The ss58 addresses of `subnet_hotkey_pubkeys(subnet_index)`, in the same order."""
        start = subnet_index * config.VALIDATORS_PER_SUBNET
        return self.hotkey_ss58s[start:start + config.VALIDATORS_PER_SUBNET]

    def stake(self, hotkey_pubkey: str, coldkey_pubkey: str, netuid: int, block: Optional[int] = None) -> int:
        """Alpha stake (RAO) for a single (hotkey, coldkey, netuid) from the
        staking precompile, live or as of `block`."""
        return read_stake(hotkey_pubkey, coldkey_pubkey, netuid, block)

    def total_stake_across(
        self, coldkey_pubkey: str, netuid: int, hotkey_pubkeys: List[str], block: Optional[int] = None,
    ) -> int:
        """Total alpha stake (RAO) for a coldkey summed across hotkeys on a subnet."""
        return sum(
            self.stake(hotkey_pubkey, coldkey_pubkey, netuid, block)
            for hotkey_pubkey in hotkey_pubkeys
        )

    def stake_change(self, coldkey_pubkey: str, netuid: int, hotkey_pubkeys: List[str], block: int) -> int:
        """How much the coldkey's stake across `hotkey_pubkeys` grew in `block` (negative when
        it shrank)."""
        return (
            self.total_stake_across(coldkey_pubkey, netuid, hotkey_pubkeys, block)
            - self.total_stake_across(coldkey_pubkey, netuid, hotkey_pubkeys, block - 1)
        )

    def wait_for_stake_above(
        self, baseline: int, coldkey_pubkey: str, netuid: int, hotkey_pubkeys: List[str], timeout: float,
    ) -> int:
        """Block until the coldkey's stake across `hotkey_pubkeys` exceeds `baseline`, as an epoch's
        emission makes it; returns the stake reached."""
        deadline = time.monotonic() + timeout
        while (stake := self.total_stake_across(coldkey_pubkey, netuid, hotkey_pubkeys)) <= baseline:
            if time.monotonic() > deadline:
                raise AssertionError(
                    f"stake on netuid {netuid} is {stake} RAO after {timeout}s, not above {baseline}"
                )
            chain.wait_for_blocks(1, timeout=config.BLOCK_TIMEOUT_SECONDS)
        return stake

    def vault_shares(
        self, token_id: int, holder: Optional[str] = None, block: Optional[int] = None,
    ) -> int:
        """ERC1155 share balance of `holder` (default: the wrapper user), live or as of
        `block`."""
        return int(chain.cast_call(
            self.vault_address, "balanceOf(address,uint256)(uint256)",
            holder or config.WRAPPER_USER_ADDRESS, token_id, block=block,
        ))

    def vault_total_supply(self, token_id: int, block: Optional[int] = None) -> int:
        """Total shares of a token id, live or as of `block`."""
        return int(chain.cast_call(
            self.vault_address, "totalSupply(uint256)(uint256)", token_id, block=block,
        ))

    def vault_total_stake(self, token_id: int, block: Optional[int] = None) -> int:
        """The lens's count of the alpha (RAO) backing a token id, live or as of `block`."""
        return int(chain.cast_call(
            self.lens_address, "totalStake(uint256)(uint256)", token_id, block=block,
        ))

    def backing_intact(self, token_id: int) -> bool:
        """Whether the vault can account for the alpha it expects under every validator
        it records."""
        return chain.cast_call(
            self.lens_address, "isBackingIntact(uint256)(bool)", token_id,
        ).strip() == "true"

    def write_off_deadline(self, token_id: int) -> int:
        """Write-off deadline of a declared shortfall; max uint256 while a shortfall is
        undeclared, 0 while backing is intact. Expiry lets syncBacking write the deficit
        off; it does not reopen the token by itself."""
        return int(chain.cast_call(
            self.lens_address, "writeOffDeadline(uint256)(uint256)", token_id,
        ))

    def sync_backing(self, token_id: int, label: Optional[str] = None) -> dict:
        """Secure located backing and start, collect into, or finalize a fixed recovery window."""
        return self.vault_send(
            4_000_000, "syncBacking failed", "syncBacking(uint256)", token_id, label=label,
        )

    def awaiting_attestation(self, token_id: int) -> bool:
        """Whether the position rests on the parking hotkey with deposits and alignment shut
        until the registry publishes a newer set."""
        return chain.cast_call(
            self.vault_address, "awaitingAttestation(uint256)(bool)", token_id,
        ).strip() == "true"

    def parking_hotkey(self) -> str:
        return chain.cast_call(self.vault_address, "parkingHotkey()(bytes32)")

    def registry_nonce(self, netuid: int) -> int:
        """Validator updates the registry has landed for the subnet."""
        return int(chain.cast_call(self.validator_registry_address, "nonces(uint256)(uint256)", netuid))

    def mailbox_address(self, netuid: int, user: Optional[str] = None) -> str:
        """Accepted mailbox address for `user`; zero until explicit preparation."""
        return chain.cast_call(
            self.vault_address, "getDepositAddress(address,uint256)(address)",
            user or config.WRAPPER_USER_ADDRESS, netuid,
        )

    def mailbox_coldkey(self, netuid: int, user: Optional[str] = None) -> str:
        """Substrate coldkey a user's mailbox stakes under, also the id of its own hotkey."""
        return substrate.h160_to_substrate_b32(self.mailbox_address(netuid, user))

    def mailbox_deposit(self, netuid: int, user: Optional[str] = None, block: Optional[int] = None) -> int:
        """Alpha (RAO) on the mailbox's own hotkey, which is what a wrap collects, live or as
        of `block`."""
        coldkey = self.mailbox_coldkey(netuid, user)
        return self.stake(coldkey, coldkey, netuid, block)

    def candidate_addresses(
        self, token_id: int, netuid: int, uid: str, user: Optional[str] = None,
    ) -> Tuple[str, str]:
        """The subnet clone and mailbox a creation with this UID would deploy, derived the way
        the factory does."""
        factory = chain.cast_call(self.vault_address, "cloneFactory()(address)")
        clone_salt = chain.cast_keccak(chain.cast_abi_encode("f(string,uint256,bytes32)", "subnet-v1", token_id, uid))
        mailbox_salt = chain.cast_keccak(chain.cast_abi_encode(
            "f(string,address,uint256,bytes32)", "mailbox-v1", user or config.WRAPPER_USER_ADDRESS, netuid, uid,
        ))
        clone = chain.create2_clone_address(factory, chain.cast_call(factory, "subnetLogic()(address)"), clone_salt)
        mailbox = chain.create2_clone_address(
            factory, chain.cast_call(factory, "mailboxLogic()(address)"), mailbox_salt,
        )
        return clone, mailbox

    def clone_address(self, token_id: int) -> str:
        """Per-token subnet clone address holding the position's alpha."""
        return chain.cast_call(
            self.vault_address, "subnetClone(uint256)(address)", token_id,
        )

    def clone_coldkey(self, token_id: int) -> str:
        """Substrate coldkey a token's subnet clone stakes under, needed to read
        its on-chain stake."""
        return substrate.h160_to_substrate_b32(self.clone_address(token_id))

    def preview_wrap(self, token_id: int, assets: int, block: Optional[int] = None) -> int:
        """Shares a deposit of `assets` alpha would mint, the quote a caller sizes
        their `minSharesOut` from, live or as of `block`."""
        return int(chain.cast_call(
            self.lens_address, "previewWrap(uint256,uint256)(uint256)", token_id, assets, block=block,
        ))

    def preview_unwrap(self, token_id: int, shares: int, block: Optional[int] = None) -> Tuple[int, int]:
        """(alpha RAO, native-TAO wei) legs an unwrap of `shares` would pay out, live or as
        of `block`."""
        lines = chain.cast_call_lines(
            self.lens_address, "previewUnwrap(uint256,uint256)(uint256,uint256)",
            token_id, shares, block=block,
        )
        return int(lines[0]), int(lines[1])

    def shares_for_alpha(self, token_id: int, alpha: int, block: Optional[int] = None) -> int:
        """Smallest number of shares whose unwrap pays at least `alpha` RAO, live or as of `block`."""
        return int(chain.cast_call(
            self.lens_address, "sharesForAlpha(uint256,uint256)(uint256)", token_id, alpha, block=block,
        ))

    def chain_min_stake_tao(self) -> int:
        """The minimum a partial unstake enforces; the vault's floor for every move, transfer and partial sale."""
        return int(chain.cast_call(config.STAKING_PRECOMPILE, "getDefaultMinStake()(uint256)"))

    def nominator_min_stake_tao(self) -> int:
        return int(chain.cast_call(config.STAKING_PRECOMPILE, "getNominatorMinRequiredStake()(uint256)"))

    def chain_min_transfer_tao(self) -> int:
        """The minimum the chain enforces on every same-subnet move and transfer, in RAO."""
        constants = chain.cast_call_lines(
            config.RUNTIME_CONFIGURATION_PRECOMPILE,
            f"getSubtensorEconomicConstants()({','.join(['uint256'] * 13)})",
        )
        return int(constants[6]) // config.WEI_PER_RAO

    def hotkey_in_last_seen(self, token_id: int, hotkey_pubkey: str, block: Optional[int] = None) -> bool:
        """Whether the vault's record still references `hotkey_pubkey`, live or as of `block`."""
        remembered = chain.cast_call_raw(
            self.lens_address, "lastSeenHotkeys(uint256)(bytes32[])", token_id, block=block,
        )
        return hotkey_pubkey.removeprefix("0x").lower() in remembered.lower()

    def resolved_hotkeys(self, token_id: int) -> List[str]:
        """Each slot's hotkey as the vault resolves it now, which can differ from the record."""
        resolved = chain.cast_call_raw(
            self.lens_address, "resolvedBacking(uint256)((bytes32[],uint256[],bool[],uint256))", token_id,
        )
        return [hotkey.lower() for hotkey in re.findall(r"0x[0-9a-fA-F]{64}", resolved)]

    def alpha_price(self, netuid: int, block: Optional[int] = None) -> int:
        """Alpha price for a subnet (TAO per alpha, e18 scale), live or as of `block`."""
        return int(chain.cast_call(
            config.ALPHA_PRECOMPILE, "getAlphaPrice(uint16)(uint256)", netuid, block=block,
        ))

    def alpha_in_pool(self, netuid: int) -> int:
        """Alpha sitting in a subnet's pool (RAO), the chain's liquidity bound for swaps."""
        return int(chain.cast_call(
            config.ALPHA_PRECOMPILE, "getAlphaInPool(uint16)(uint64)", netuid,
        ))

    def lower_alpha_price(self, netuid: int, target_price: int) -> None:
        price = self.alpha_price(netuid)
        assert price > target_price, f"netuid {netuid}: alpha trades at {price}, not above {target_price}"
        extrinsics.set_subnet_alpha_in(netuid, self.alpha_in_pool(netuid) * price // target_price)
        lowered = self.alpha_price(netuid)
        assert target_price * 99 // 100 <= lowered <= target_price * 101 // 100, (
            f"netuid {netuid}: alpha trades at {lowered} after deepening the pool, wanted {target_price}"
        )
        print(f"  netuid {netuid}: alpha price {price} -> {lowered}")

    def alpha_to_tao_quote(self, netuid: int, alpha_rao: int, block: Optional[int] = None) -> int:
        """Chain's own alpha->TAO quote (RAO out) for selling `alpha_rao` on `netuid`, against
        live reserves or those at `block`. Pin the block when pricing a swap that already ran:
        the curve is concave, so a quote against post-swap reserves understates that swap's
        payout by its own price impact."""
        return int(chain.cast_call(
            config.ALPHA_PRECOMPILE, "simSwapAlphaForTao(uint16,uint64)(uint256)",
            netuid, alpha_rao, block=block,
        ))

    def current_token_id(self, netuid: int) -> int:
        return int(chain.cast_call(self.vault_address, "currentTokenId(uint256)(uint256)", netuid))

    def registration_counter(self, netuid: int) -> int:
        """How many times the chain has registered the netuid."""
        return int(chain.cast_call(
            config.SUBNET_PRECOMPILE, "getRegisteredSubnetCounter(uint16)(uint64)", netuid,
        ))

    def subnet_owner(self, netuid: int) -> str:
        """The subnet's owner coldkey, read through the precompile the factory reads."""
        return chain.cast_call_lines(
            config.SUBNET_PRECOMPILE, "getSubnetMetadata(uint16)(bytes,bytes32,bytes32,uint16,uint8)", netuid,
        )[1]

    def is_subnet_dissolving(self, netuid: int) -> Optional[bool]:
        """Whether the chain still reports the netuid mid-dissolution; None when
        the probe fails (the RPC can flap while the chain tears a subnet down)."""
        probe = chain.probe_call(config.SUBNET_PRECOMPILE, "isSubnetDissolving(uint16)(bool)", netuid)
        if probe.returncode != 0:
            return None
        return probe.stdout.strip() == "true"

    def wait_for_dissolution_cleanup(self, netuid: int, timeout: float = 120) -> None:
        """Block until the chain finishes draining a dissolved netuid.

        The dissolve extrinsic only starts the drain, and the vault freezes the
        subnet's flows until it completes, so scenarios must wait it out before
        asserting refunds. A failed probe counts as still dissolving."""
        deadline = time.monotonic() + timeout
        while self.is_subnet_dissolving(netuid) is not False:
            if time.monotonic() > deadline:
                raise AssertionError(
                    f"netuid {netuid} still dissolving (or subnet precompile unreachable) after {timeout}s"
                )
            chain.wait_for_blocks(1, timeout=config.BLOCK_TIMEOUT_SECONDS)

    def alpha_value_tao(self, netuid: int, alpha_rao: int, block: Optional[int] = None) -> int:
        """Spot TAO value (RAO) of an alpha amount at the oracle price, live or as of `block`."""
        return alpha_rao * self.alpha_price(netuid, block) // config.ALPHA_PRICE_SCALE

    def floor_boundary(self, netuid: int, floor_rao: int) -> Tuple[int, int]:
        """(alpha price, boundary): the smallest alpha-RAO deposit whose TAO value
        clears `floor_rao` at the current price."""
        price = self.alpha_price(netuid)
        assert price != 0, f"netuid {netuid}: alpha price reads 0 (oracle unavailable)"
        boundary = (floor_rao * config.ALPHA_PRICE_SCALE + price - 1) // price
        return price, boundary

    def user_tao_wei(self) -> int:
        """The wrapper user's native TAO balance, in wei."""
        return chain.cast_balance_wei(config.WRAPPER_USER_ADDRESS)

    @staticmethod
    def _gas_label(signature: str, message: str, label: Optional[str]) -> str:
        """What a call's gas is reported under: an explicit label, else the function
        name tagged with the scenario the assertion message names."""
        if label:
            return label
        name = signature.split("(")[0]
        tag = message.split(":")[0].strip() if ":" in message else ""
        return f"{name} [{tag}]" if 0 < len(tag) <= 28 else name

    def vault_broadcast(
        self, gas_limit: int, signature: str, *args,
        private_key: Optional[str] = None, label: Optional[str] = None,
    ) -> dict:
        """Broadcast a vault transaction and return its mined receipt. Every call reports its gas
        under `label`, defaulting to the function name being called."""
        receipt = chain.cast_send(
            self.vault_address, signature, *args,
            private_key=private_key or config.WRAPPER_USER_PRIVATE_KEY,
            gas_limit=gas_limit,
        )
        chain.report_gas(label or signature.split("(")[0], receipt, reverted=not chain.receipt_ok(receipt))
        return receipt

    def vault_send(
        self, gas_limit: int, message: str, signature: str, *args,
        private_key: Optional[str] = None, label: Optional[str] = None,
    ) -> dict:
        """Broadcast a vault transaction and assert it succeeded."""
        receipt = self.vault_broadcast(
            gas_limit, signature, *args,
            private_key=private_key, label=self._gas_label(signature, message, label),
        )
        assert chain.receipt_ok(receipt), self._revert_detail(message, receipt, signature, args)
        return receipt

    @staticmethod
    def _keep_clear_of_epoch(netuid: int, margin_seconds: float) -> None:
        """Wait out `netuid`'s next epoch when it is due within `margin_seconds`."""
        seconds_per_block, tempo, last_epoch = extrinsics.epoch_schedule(netuid)
        margin_blocks = 1 + math.ceil(margin_seconds / seconds_per_block)
        if last_epoch + tempo - chain.cast_block_number() <= margin_blocks:
            extrinsics.wait_for_epoch(netuid, timeout=(tempo + 2) * config.BLOCK_TIMEOUT_SECONDS)

    def vault_send_between_epochs(
        self, netuid: int, gas_limit: int, message: str, signature: str, *args,
        private_key: Optional[str] = None, label: Optional[str] = None,
    ) -> dict:
        """`vault_send` timed so that no epoch of `netuid` lands in the transaction's block:
        stake read either side of that block then differs only by what the call moved."""
        self._keep_clear_of_epoch(netuid, config.EPOCH_MARGIN_SECONDS)
        receipt = self.vault_send(gas_limit, message, signature, *args, private_key=private_key, label=label)
        block = chain.receipt_block_number(receipt, message)
        assert extrinsics.last_epoch_block(netuid, block) < block, (
            f"{message}: netuid {netuid} ran an epoch in block {block}, so stake read across it "
            "includes emissions"
        )
        return receipt

    def _revert_detail(self, message: str, receipt: dict, signature: str, args: tuple) -> str:
        """An unexpected revert reported by name, so a one-off CI failure is diagnosable
        without reproducing the scenario."""
        reason = chain.revert_reason(receipt, self.vault_address, signature, *args)
        return f"{message}: {reason or 'revert reason unavailable'}: {receipt}"

    def assert_vault_reverts_with(
        self, error_signature: str, gas_limit: int, message: str,
        signature: str, *args,
        error_args: Optional[tuple] = None,
        private_key: Optional[str] = None, sender: Optional[str] = None,
        label: Optional[str] = None,
    ) -> dict:
        """Assert a vault call fails with one designed custom error. An eth_call must revert
        with exactly that error, carrying `error_args` when the test knows them (an error that
        takes arguments matches on its selector alone without them). The broadcast must then be
        mined as failed within `config.REVERT_GAS_BOUND`, which a burned precompile dispatch or an
        out-of-gas run exceeds. Returns the broadcast receipt."""
        expected = chain.encoded_call(error_signature, *(error_args or ()))
        reverted = chain.revert_data(
            self.vault_address, signature, *args, sender=sender or config.WRAPPER_USER_ADDRESS,
        )
        assert reverted is not None, f"{message}: the call goes through instead of reverting {error_signature}"
        selector_only = error_args is None and not error_signature.endswith("()")
        assert reverted.startswith(expected) if selector_only else reverted == expected, (
            f"{message}: expected {error_signature} as {expected}, the call reverts with {reverted}"
        )
        receipt = self.vault_broadcast(
            gas_limit, signature, *args,
            private_key=private_key, label=self._gas_label(signature, message, label),
        )
        assert receipt.get("status") == "0x0", f"{message}: {receipt}"
        gas_used = chain.receipt_gas_used(receipt)
        assert gas_used <= config.REVERT_GAS_BOUND, (
            f"{message}: the mined revert used {gas_used} gas (bound {config.REVERT_GAS_BOUND}), "
            "as a burned precompile dispatch or an out-of-gas run would"
        )
        return receipt

    def assert_subnet_owner_candidate_refused(
        self, netuid: int, candidate: str, gas_limit: int, message: str, signature: str, *args,
    ) -> None:
        """Make `candidate` the subnet's owner and assert the vault call refuses it for that alone:
        the chain pays the owner at each epoch, and a paid candidate would be refused for its stake."""
        self._keep_clear_of_epoch(netuid, config.OWNER_CHECK_MARGIN_SECONDS)
        extrinsics.set_subnet_owner(netuid, substrate.h160_to_substrate_b32(candidate))
        self.assert_vault_reverts_with(
            "CloneContaminated(address)", gas_limit, message, signature, *args, error_args=(candidate,),
        )
        assert not extrinsics.staking_hotkeys(substrate.h160_to_ss58(candidate)), (
            f"{message}: an epoch paid the candidate before the call, so ownership alone was not shown"
        )

    def create_mailbox(self, netuid: int, private_key: Optional[str] = None) -> dict:
        """Prepare the caller's protected mailbox (and the subnet clone, for the first caller)
        under a fresh random UID."""
        return self.vault_send(
            2_000_000, f"createMailbox failed for netuid {netuid}", "createMailbox(uint256,bytes32)",
            netuid, random_bytes32(), private_key=private_key,
        )

    def transfer_shares(
        self, token_id: int, sender: str, recipient: str, shares: int, message: str,
        *, private_key: str,
    ) -> dict:
        """Move vault shares between holders, as a secondary-market sale would. Resizes
        a holder's slice without touching the alpha price or the vault's on-chain stake."""
        return self.vault_send(
            300_000, message, "safeTransferFrom(address,address,uint256,uint256,bytes)",
            sender, recipient, token_id, shares, "0x",
            private_key=private_key, label="safeTransferFrom (shares)",
        )

    def wrap(
        self, netuid: int, hotkey_pubkey: str, gas_limit: int, message: str,
        private_key: Optional[str] = None, label: Optional[str] = None, min_shares_out: int = 0,
    ) -> dict:
        """Wrap whatever the caller's mailbox holds on its own hotkey onto `hotkey_pubkey`, in a
        block that `deposited` can measure."""
        return self.vault_send_between_epochs(
            netuid, gas_limit, message, "wrap(uint256,bytes32,uint256)", netuid, hotkey_pubkey, min_shares_out,
            private_key=private_key, label=label,
        )

    def deposited(self, wrap_receipt: dict, netuid: int, user: Optional[str] = None) -> int:
        """Alpha (RAO) a wrap collected, read off the chain: the drop on the mailbox's own hotkey
        in the wrap's block."""
        block = chain.receipt_block_number(wrap_receipt, "wrap")
        coldkey = self.mailbox_coldkey(netuid, user)
        return -self.stake_change(coldkey, netuid, [coldkey], block)

    def deposit_and_wrap(
        self, netuid: int, hotkey_pubkey: str, hotkey_ss58: str,
        amount_rao: int, gas_limit: int, message: str,
        user: Optional[str] = None, private_key: Optional[str] = None,
        label: Optional[str] = None, min_shares_out: int = 0,
    ) -> dict:
        """Send alpha Alice stakes under `hotkey_ss58` to a user's mailbox, then wrap it
        onto that validator. Defaults to the wrapper user; pass `user` and
        `private_key` to run it for another holder. Returns the wrap receipt."""
        mailbox = self.mailbox_address(netuid, user)
        clone = self.clone_address(self.current_token_id(netuid))
        if int(mailbox, 16) == 0 or int(clone, 16) == 0:
            self.create_mailbox(netuid, private_key)
            mailbox = self.mailbox_address(netuid, user)
            assert int(mailbox, 16) != 0, "preparation did not create the intended user's mailbox"
        self.send_to_mailbox(netuid, hotkey_ss58, amount_rao, user)
        return self.wrap(
            netuid, hotkey_pubkey, gas_limit, message,
            private_key=private_key, label=label, min_shares_out=min_shares_out,
        )

    def send_to_mailbox(
        self, netuid: int, hotkey_ss58: str, amount_rao: int, user: Optional[str] = None,
    ) -> None:
        """Move Alice's stake under `hotkey_ss58` onto the user's mailbox hotkey."""
        mailbox_ss58 = substrate.h160_to_ss58(self.mailbox_address(netuid, user))
        print(f"  Sending {amount_rao} RAO from Alice -> mailbox {mailbox_ss58[:12]}...")
        extrinsics.transfer_stake_and_hotkey(mailbox_ss58, hotkey_ss58, mailbox_ss58, netuid, amount_rao)

    def replace_clone(self, token_id: int, uid: str, message: str, private_key: Optional[str] = None) -> dict:
        """Move the token's position to a fresh clone, in a block that stake reads either side of it can
        measure."""
        return self.vault_send_between_epochs(
            self.netuid_of(token_id), 4_000_000, message, "replaceClone(uint256,bytes32)", token_id, uid,
            private_key=private_key, label="replaceClone",
        )

    def clone_owner(self, token_id: int) -> str:
        """Substrate coldkey that owns the token's clone account as a hotkey."""
        owned, owner = chain.cast_call_lines(
            config.STAKING_PRECOMPILE, "getHotkeyOwner(bytes32)(bool,bytes32)", self.clone_coldkey(token_id),
        )
        assert owned == "true", "the clone's account is not a hotkey"
        return owner

    def clone_owner_address(self, token_id: int) -> str:
        """Owner contract that holds the token's clone account as a hotkey."""
        factory = chain.cast_call(self.vault_address, "cloneFactory()(address)")
        return chain.cast_call(factory, "cloneOwnerOf(bytes32)(address)", self.clone_coldkey(token_id))

    def set_validator(self, netuid: int, hotkey: str) -> None:
        validators.set_sole_validator(
            self.validator_registry_address, netuid, hotkey, weighted=self.weighted_registry,
        )

    def set_validators(self, netuid: int, hotkeys: List[str], weights: List[int]) -> None:
        """Publish a weighted set; the deployment must use the weighted registry."""
        assert self.weighted_registry, "the Placeholder registry attests one hotkey per subnet"
        validators.set_weighted_validators(self.validator_registry_address, netuid, hotkeys, weights)

    def crash_price_until_below(
        self, netuid: int, hotkey_pubkey: str, hotkey_ss58: str,
        alpha_rao: int, target_tao_rao: int, context: str,
    ) -> None:
        """Alice sells her stake under the hotkey in pool-bounded chunks until
        `alpha_rao` is worth less than `target_tao_rao` RAO. Chunks are capped at
        a quarter of the pool's alpha so a single sell cannot overshoot the
        target band. Alice's stake under one hotkey can move the price by about
        half, so deeper targets are out of reach."""
        for _ in range(18):
            if self.alpha_value_tao(netuid, alpha_rao) < target_tao_rao:
                return
            alice_stake = self.stake(hotkey_pubkey, config.ALICE_COLDKEY_PUBKEY, netuid)
            pool_alpha = self.alpha_in_pool(netuid)
            chunk = min(alice_stake // 3, max(pool_alpha // 4, 1))
            if chunk == 0:
                break
            try:
                extrinsics.remove_stake(hotkey_ss58, netuid, chunk)
            except extrinsics.ExtrinsicError as error:
                raise AssertionError(f"{context}: alpha sell rejected") from error
        assert self.alpha_value_tao(netuid, alpha_rao) < target_tao_rao, (
            f"{context}: could not crash the price "
            f"({alpha_rao} alpha RAO still worth >= {target_tao_rao} RAO)"
        )
