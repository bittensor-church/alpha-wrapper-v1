// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { Vm } from "forge-std/Test.sol";
import { AlphaVault } from "src/AlphaVault.sol";
import { AlphaVaultLens } from "src/AlphaVaultLens.sol";
import { DepositMailbox } from "src/DepositMailbox.sol";
import { SubnetClone } from "src/SubnetClone.sol";
import { MockValidatorRegistry } from "./mocks/MockValidatorRegistry.sol";
import { VaultReads } from "src/libraries/VaultReads.sol";
import { MockStaking, CHAIN_MIN_STAKE, CHAIN_MIN_TRANSFER, CHAIN_NOMINATOR_MIN_STAKE } from "./mocks/MockStaking.sol";
import { MockAddressMapping } from "./mocks/MockAddressMapping.sol";
import { MockSubnetPrecompile } from "./mocks/MockSubnetPrecompile.sol";
import { MockAlpha, DEFAULT_ALPHA_PRICE_E18 } from "./mocks/MockAlpha.sol";
import { MockNeuron } from "./mocks/MockNeuron.sol";
import { MockBalanceTransfer } from "./mocks/MockBalanceTransfer.sol";
import { CloneOwner } from "src/CloneOwner.sol";
import { RegistryTestHelper } from "./helpers/RegistryTestHelper.sol";
import { IAlphaVaultAbi } from "src/interfaces/IAlphaVaultAbi.sol";
import { STAKING_LIST_PAGE, STAKING_PRECOMPILE } from "src/interfaces/IStaking.sol";
import { ADDRESS_MAPPING_PRECOMPILE } from "src/interfaces/IAddressMapping.sol";
import { ALPHA_PRECOMPILE } from "src/interfaces/IAlpha.sol";
import { NEURON_PRECOMPILE } from "src/interfaces/INeuron.sol";
import { BALANCE_TRANSFER_PRECOMPILE } from "src/interfaces/IBalanceTransfer.sol";
import { SUBNET_PRECOMPILE } from "src/interfaces/ISubnet.sol";

abstract contract AlphaVaultTestBase is RegistryTestHelper, IAlphaVaultAbi {
    AlphaVault public vault;
    AlphaVaultLens public lens;
    DepositMailbox public mailboxLogic;
    SubnetClone public subnetLogic;
    MockValidatorRegistry public registry;

    address public alice = makeAddr("alice");
    address public bob = makeAddr("bob");
    address public strangerDonor = makeAddr("strangerDonor");
    address public subnetOwner = makeAddr("subnetOwner");

    bytes32 public hotkey1 = keccak256("hotkey1");
    bytes32 public hotkey2 = keccak256("hotkey2");
    bytes32 public hotkey3 = keccak256("hotkey3");
    bytes32 public hotkey4 = keccak256("hotkey4");
    bytes32 public hotkey5 = keccak256("hotkey5");

    string internal constant VAULT_URI = "https://example.com/{id}.json";
    uint256 internal constant RECOVERY_WINDOW = 6 hours;
    uint256 internal constant BACKING_SLACK_RAO = 1_000;
    bytes32 internal constant PARKING_HOTKEY = keccak256("parking-hotkey");

    uint256 public constant NETUID1 = 1;
    uint256 public constant NETUID2 = 2;

    uint16 public constant NETUID1_BPS_HK1 = 3334;
    uint16 public constant NETUID1_BPS_HK2 = 3333;
    uint16 public constant NETUID1_BPS_HK3 = 3333;

    uint16 public constant NETUID2_BPS_HK2 = 6000;
    uint16 public constant NETUID2_BPS_HK1 = 4000;

    uint256 internal constant STAKING_LIST_CAP = 96;
    uint256 internal constant REPLACEMENT_OPENS_AT = 64;
    uint256 internal constant VALIDATOR_CAP = 10;

    uint256 internal constant DUST_THRESHOLD = CHAIN_NOMINATOR_MIN_STAKE;

    // The vault keeps one TAO RAO above the threshold and rounds the leftover up: up to 2 RAO of value unsold.
    uint256 internal constant UNSWEPT_SALE_MARGIN = 2;

    /// @dev One alpha in RAO; chain stake is u64 RAO.
    uint256 internal constant ALPHA = 1e9;

    /// @dev A subnet issues at most 21M alpha, so no position can exceed it.
    uint256 internal constant MAX_SUBNET_ALPHA = 21_000_000 * ALPHA;

    uint256 internal constant ALPHA_PRICE = DEFAULT_ALPHA_PRICE_E18;

    /// @dev 0.04 alpha, worth the chain's 2e6 RAO unstake minimum at the default price.
    uint256 internal constant ALPHA_FLOOR = 4e7;

    /// @dev One TAO in native wei; the chain credits 1e9 wei per TAO RAO.
    uint256 internal constant TAO = 1 ether;

    /// @dev 0.002 alpha, worth the mock's 0.0001 TAO transfer minimum at 0.05 TAO per alpha.
    uint256 internal constant CRUMB = 2_000_000;

    uint256 public TOKEN1;
    uint256 public TOKEN2;

    /// @dev Every vault claims its own parking hotkey; a second deployment needs an unclaimed one.
    uint256 private _vaultDeployments;

    function setUp() public virtual {
        _etchStakingMock();
        vm.etch(ADDRESS_MAPPING_PRECOMPILE, address(new MockAddressMapping()).code);
        vm.etch(SUBNET_PRECOMPILE, address(new MockSubnetPrecompile()).code);
        vm.etch(ALPHA_PRECOMPILE, address(new MockAlpha()).code);
        vm.etch(NEURON_PRECOMPILE, address(new MockNeuron()).code);
        vm.etch(BALANCE_TRANSFER_PRECOMPILE, address(new MockBalanceTransfer()).code);
        MockSubnetPrecompile(SUBNET_PRECOMPILE).setRegisteredAt(uint16(NETUID1), 100);
        MockSubnetPrecompile(SUBNET_PRECOMPILE).setRegisteredAt(uint16(NETUID2), 200);
        _setSubnetOwner(NETUID1, subnetOwner);
        _setSubnetOwner(NETUID2, subnetOwner);
        // Etching copies code, not constructor storage; seed chain thresholds explicitly.
        MockStaking(STAKING_PRECOMPILE).setChainMinStake(CHAIN_MIN_STAKE);
        MockStaking(STAKING_PRECOMPILE).setChainMinTransfer(CHAIN_MIN_TRANSFER);
        MockStaking(STAKING_PRECOMPILE).setNominatorMinRequiredStake(DUST_THRESHOLD);

        mailboxLogic = new DepositMailbox();
        subnetLogic = new SubnetClone();

        registry = new MockValidatorRegistry();

        (vault, lens) = _deployVaultAndLens(address(registry));

        _setValidators(
            NETUID1, _hotkeys(hotkey1, hotkey2, hotkey3), _weights(NETUID1_BPS_HK1, NETUID1_BPS_HK2, NETUID1_BPS_HK3)
        );
        _setValidators(NETUID2, _hotkeys(hotkey2, hotkey1), _weights(NETUID2_BPS_HK2, NETUID2_BPS_HK1));

        TOKEN1 = vault.currentTokenId(NETUID1);
        TOKEN2 = vault.currentTokenId(NETUID2);
    }

    function _deployVaultAndLens(address _registry) internal returns (AlphaVault freshVault, AlphaVaultLens freshLens) {
        return _deployVaultAndLens(_registry, RECOVERY_WINDOW);
    }

    function _deployVaultAndLens(address _registry, uint256 recoveryWindow)
        internal
        returns (AlphaVault freshVault, AlphaVaultLens freshLens)
    {
        bytes32 parkingHotkey =
            _vaultDeployments == 0 ? PARKING_HOTKEY : keccak256(abi.encode(PARKING_HOTKEY, _vaultDeployments));
        _vaultDeployments++;
        freshVault = new AlphaVault(
            VAULT_URI, address(mailboxLogic), address(subnetLogic), _registry, recoveryWindow, parkingHotkey
        );
        freshLens = new AlphaVaultLens(freshVault);
    }

    function _setValidators(uint256 netuid, bytes32[] memory hks, uint16[] memory wts) internal {
        _recordHotkeyOwners(hks);
        registry.setValidators(netuid, hks, wts);
    }

    function _hotkeys(bytes32 a) internal pure returns (bytes32[] memory arr) {
        arr = new bytes32[](1);
        arr[0] = a;
    }

    function _hotkeys(bytes32 a, bytes32 b) internal pure returns (bytes32[] memory arr) {
        arr = new bytes32[](2);
        arr[0] = a;
        arr[1] = b;
    }

    function _hotkeys(bytes32 a, bytes32 b, bytes32 c) internal pure returns (bytes32[] memory arr) {
        arr = new bytes32[](3);
        arr[0] = a;
        arr[1] = b;
        arr[2] = c;
    }

    function _weights(uint16 a) internal pure returns (uint16[] memory arr) {
        arr = new uint16[](1);
        arr[0] = a;
    }

    function _weights(uint16 a, uint16 b) internal pure returns (uint16[] memory arr) {
        arr = new uint16[](2);
        arr[0] = a;
        arr[1] = b;
    }

    function _weights(uint16 a, uint16 b, uint16 c) internal pure returns (uint16[] memory arr) {
        arr = new uint16[](3);
        arr[0] = a;
        arr[1] = b;
        arr[2] = c;
    }

    /// @dev Salted hotkeys cannot collide with the named hotkey1..4 fixtures.
    function _setValidatorCount(uint256 netuid, uint256 count) internal returns (bytes32[] memory hks) {
        hks = _hotkeysFrom("validator", count);
        _setValidators(netuid, hks, _evenWeights(count));
    }

    function _stakeAcross(bytes32[] memory hks, bytes32 coldkey, uint256 netuid) internal view returns (uint256 total) {
        for (uint256 i; i < hks.length; ++i) {
            total += _getStakeForColdkey(hks[i], coldkey, netuid);
        }
    }

    function _vaultStakeAcross(bytes32[] memory hks, uint256 netuid) internal view returns (uint256) {
        return _stakeAcross(hks, _subnetColdkey(netuid), netuid);
    }

    function _countLogs(Vm.Log[] memory logs, bytes32 selector) internal view returns (uint256 count) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(vault) && logs[i].topics[0] == selector) ++count;
        }
    }

    function _toSubstrate(address addr) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("evm:", addr));
    }

    /// @dev Stake under the mailbox's own hotkey, the only hotkey a mailbox can hold alpha under.
    function _simulateAlphaDeposit(address user, uint256 netuid, uint256 amount) internal {
        bytes32 mailboxColdkey = _toSubstrate(_prepareMailbox(user, netuid));
        MockStaking mock = MockStaking(STAKING_PRECOMPILE);
        mock.setStake(
            mailboxColdkey, mailboxColdkey, netuid, mock.getStake(mailboxColdkey, mailboxColdkey, netuid) + amount
        );
    }

    function _stakingHotkeyCount(bytes32 coldkey) internal view returns (uint64 total) {
        (, total) = MockStaking(STAKING_PRECOMPILE).getStakingHotkeys(coldkey, 0, 1);
    }

    function _listedHotkeys(bytes32 coldkey) internal view returns (bytes32[] memory listed) {
        uint64 total = _stakingHotkeyCount(coldkey);
        listed = new bytes32[](total);
        for (uint64 offset; offset < total; offset += STAKING_LIST_PAGE) {
            (bytes32[] memory page,) =
                MockStaking(STAKING_PRECOMPILE).getStakingHotkeys(coldkey, offset, STAKING_LIST_PAGE);
            for (uint256 i; i < page.length; ++i) {
                listed[offset + i] = page[i];
            }
        }
    }

    /// @dev Entries a clone collected through rotations, each kept by a crumb on another subnet.
    function _fillListTo(bytes32 coldkey, uint256 target) internal {
        MockStaking mock = MockStaking(STAKING_PRECOMPILE);
        for (uint256 i = _stakingHotkeyCount(coldkey); i < target; ++i) {
            bytes32 hotkey = keccak256(abi.encode("crumb", coldkey, i));
            mock.setHotkeyOwned(hotkey, true);
            mock.setStake(hotkey, coldkey, NETUID2, CRUMB);
        }
        assertEq(_stakingHotkeyCount(coldkey), target);
    }

    /// @dev Mirrors the factory's derivations so a test can poison a candidate before creation.
    function _cloneCandidate(uint256 tokenId, bytes32 uid) internal view returns (address) {
        bytes32 salt = keccak256(abi.encode("subnet-v1", tokenId, uid));
        return
            Clones.predictDeterministicAddress(vault.cloneFactory().subnetLogic(), salt, address(vault.cloneFactory()));
    }

    function _cloneOwnerColdkey(uint256 netuid) internal view returns (bytes32) {
        return _toSubstrate(_ownerCandidate(vault.subnetClone(vault.currentTokenId(netuid))));
    }

    function _ownerCandidate(address clone) internal view returns (address) {
        bytes32 hotkey = _toSubstrate(clone);
        bytes memory initCode = abi.encodePacked(type(CloneOwner).creationCode, abi.encode(hotkey, address(vault)));
        return vm.computeCreate2Address(
            keccak256(abi.encode("owner-v1", hotkey)), keccak256(initCode), address(vault.cloneFactory())
        );
    }

    function _attestedHotkeys(uint256 netuid) internal view returns (bytes32[] memory hotkeys) {
        (hotkeys,) = vault.validatorRegistry().getValidators(netuid);
    }

    function _prepareMailbox(address user, uint256 netuid) internal returns (address mailbox) {
        vm.prank(user);
        (mailbox,) = vault.createMailbox(netuid, keccak256(abi.encode(user, netuid)));
    }

    function _mailboxColdkey(address user, uint256 netuid) internal view returns (bytes32) {
        return _toSubstrate(vault.getDepositAddress(user, netuid));
    }

    function _simulateEmissions(uint256 netuid, uint256 extraAlpha) internal {
        uint256 currentStake = _getVaultStake(hotkey1, netuid);
        MockStaking(STAKING_PRECOMPILE).setStake(hotkey1, _subnetColdkey(netuid), netuid, currentStake + extraAlpha);
    }

    function _wrap(address user, uint256 netuid) internal {
        _wrapHotkey(user, netuid, _attestedHotkeys(netuid)[0]);
    }

    function _wrapHotkey(address user, uint256 netuid, bytes32 chosenHotkey) internal {
        vm.prank(user);
        vault.wrap(netuid, chosenHotkey, 0);
    }

    function _getStake(bytes32 hotkey, address who, uint256 netuid) internal view returns (uint256) {
        return MockStaking(STAKING_PRECOMPILE).getStake(hotkey, _toSubstrate(who), netuid);
    }

    function _getStakeForColdkey(bytes32 hotkey, bytes32 coldkey, uint256 netuid) internal view returns (uint256) {
        return MockStaking(STAKING_PRECOMPILE).getStake(hotkey, coldkey, netuid);
    }

    function _subnetColdkey(uint256 netuid) internal view returns (bytes32) {
        return _toSubstrate(vault.subnetClone(vault.currentTokenId(netuid)));
    }

    function _getVaultStake(bytes32 hotkey, uint256 netuid) internal view returns (uint256) {
        return MockStaking(STAKING_PRECOMPILE).getStake(hotkey, _subnetColdkey(netuid), netuid);
    }

    function _plantVaultStake(bytes32 hotkey, uint256 netuid, uint256 amount) internal {
        uint256[] memory amounts = new uint256[](1);
        amounts[0] = amount;
        _plantVaultLayout(netuid, _hotkeys(hotkey), amounts);
    }

    function _plantVaultStakes(uint256 netuid, uint256 a, uint256 b, uint256 c) internal returns (uint256 total) {
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = a;
        amounts[1] = b;
        amounts[2] = c;
        _plantVaultLayout(netuid, _hotkeys(hotkey1, hotkey2, hotkey3), amounts);
        return a + b + c;
    }

    /// @dev A mock balance below the record looks like missing backing, and the record only shrinks
    ///      through a write-off that parks the position and spreads it by weight on release. Empty the
    ///      record instead and put the layout back: the vault counts the surplus as backing.
    function _plantVaultLayout(uint256 netuid, bytes32[] memory hotkeys, uint256[] memory amounts) internal {
        MockStaking mock = MockStaking(STAKING_PRECOMPILE);
        bytes32 cloneColdkey = _subnetColdkey(netuid);
        for (uint256 i; i < hotkeys.length; ++i) {
            mock.setStake(hotkeys[i], cloneColdkey, netuid, amounts[i]);
        }
        uint256 tokenId = vault.currentTokenId(netuid);
        if (lens.isBackingIntact(tokenId)) return;

        VaultReads.Slot[] memory slots = vault.recordedSlots(tokenId);
        uint256[] memory slotStakes = new uint256[](slots.length);
        for (uint256 i; i < slots.length; ++i) {
            slotStakes[i] = mock.getStake(slots[i].stakedUnder, cloneColdkey, netuid);
            mock.setStake(slots[i].stakedUnder, cloneColdkey, netuid, 0);
        }
        _catchRecordUpFor(tokenId);
        for (uint256 i; i < slots.length; ++i) {
            mock.setStake(slots[i].stakedUnder, cloneColdkey, netuid, slotStakes[i]);
        }
    }

    function _catchRecordUpFor(uint256 tokenId) internal {
        if (lens.isBackingIntact(tokenId)) return;
        _runOutRecoveryWindow(tokenId);
        uint256 netuid = uint16(tokenId);
        _reattestValidators(netuid);
        vault.rebalance(netuid);
    }

    /// @dev Lands the current set again under a new nonce, releasing a parked position.
    function _reattestValidators(uint256 netuid) internal {
        (bytes32[] memory hks, uint16[] memory wts) = registry.getValidators(netuid);
        _setValidators(netuid, hks, wts);
    }

    function _totalVaultStakeAcrossHotkeys(uint256 netuid) internal view returns (uint256) {
        uint256 total;
        total += _getVaultStake(hotkey1, netuid);
        total += _getVaultStake(hotkey2, netuid);
        total += _getVaultStake(hotkey3, netuid);
        return total;
    }

    function _userStakeAcrossHotkeys(bytes32 coldkey, uint256 netuid) internal view returns (uint256 total) {
        total += _getStakeForColdkey(hotkey1, coldkey, netuid);
        total += _getStakeForColdkey(hotkey2, coldkey, netuid);
        total += _getStakeForColdkey(hotkey3, coldkey, netuid);
        total += _getStakeForColdkey(hotkey4, coldkey, netuid);
        total += _getStakeForColdkey(hotkey5, coldkey, netuid);
    }

    function _userStakeAcrossHotkeys(address user, uint256 netuid) internal view returns (uint256) {
        return _userStakeAcrossHotkeys(_toSubstrate(user), netuid);
    }

    function _setRegBlock(uint256 netuid, uint64 blockNum) internal {
        MockSubnetPrecompile(SUBNET_PRECOMPILE).setRegisteredAt(uint16(netuid), blockNum);
    }

    function _setRegistrations(uint256 netuid, uint64 registrations) internal {
        MockSubnetPrecompile(SUBNET_PRECOMPILE).setRegisteredSubnetCounter(uint16(netuid), registrations);
    }

    /// @dev The chain steps the registration counter and stamps a new block on every registration.
    function _reregisterSubnet(uint256 netuid) internal {
        MockSubnetPrecompile subnet = MockSubnetPrecompile(SUBNET_PRECOMPILE);
        subnet.setRegisteredSubnetCounter(uint16(netuid), subnet.getRegisteredSubnetCounter(uint16(netuid)) + 1);
        subnet.setRegisteredAt(uint16(netuid), uint64(block.number) + 500);
    }

    function _setTransfersEnabled(uint256 netuid, bool value) internal {
        MockSubnetPrecompile(SUBNET_PRECOMPILE).setTransfersEnabled(uint16(netuid), value);
    }

    function _setDissolving(uint256 netuid, bool value) internal {
        MockSubnetPrecompile(SUBNET_PRECOMPILE).setDissolving(uint16(netuid), value);
    }

    function _setSubnetOwner(uint256 netuid, address owner) internal {
        MockSubnetPrecompile(SUBNET_PRECOMPILE).setSubnetOwner(uint16(netuid), _toSubstrate(owner));
    }

    function _registerSubnet(uint256 netuid, bytes32 hotkey) internal {
        _setValidators(netuid, _hotkeys(hotkey), _weights(BPS_BASE));
        _setRegBlock(netuid, 300);
        _setSubnetOwner(netuid, subnetOwner);
    }

    function _simulateTaoAwardedOnDissolution(uint256 tokenId, uint256 taoAmount) internal {
        address clone = vault.subnetClone(tokenId);
        bytes32 cloneColdkey = _toSubstrate(clone);
        MockStaking(STAKING_PRECOMPILE).clearPositions(cloneColdkey, uint16(tokenId));
        vm.deal(clone, clone.balance + taoAmount);
    }

    function _simulateDissolutionCompleted(uint256 netuid) internal {
        _setRegBlock(netuid, 0);
        _setDissolving(netuid, false);
    }

    function _simulateNewNetworkRegistered(uint256 tokenId, uint256 taoInClone) internal {
        _simulateTaoAwardedOnDissolution(tokenId, taoInClone);
        _reregisterSubnet(uint16(tokenId));
    }

    /// @dev The registration block survives the start of asynchronous dissolution cleanup.
    function _simulateDissolutionStarted(uint256 netuid) internal {
        _setDissolving(netuid, true);
    }

    function _setAlphaPrice(uint256 netuid, uint256 alphaPriceE18) internal {
        MockAlpha(ALPHA_PRECOMPILE).setAlphaPrice(uint16(netuid), alphaPriceE18);
    }

    /// @dev A realistic alpha price, 0.001-0.2 TAO per alpha, in whole RAO as the precompile reports it.
    function _wholeRaoPrice(uint256 priceRao) internal pure returns (uint256) {
        return bound(priceRao, 1e6, 2e8) * 1e9;
    }

    function _largestUnsweptSale(uint256 balance, uint256 request, uint256 priceE18) internal pure returns (uint256) {
        if (priceE18 == 0) return 0;
        uint256 sweptBelow = DUST_THRESHOLD * 1e18 / priceE18;
        if (balance <= sweptBelow) return 0;
        return balance - sweptBelow < request ? balance - sweptBelow : request;
    }

    function _recordedHotkeys(uint256 tokenId) internal view returns (bytes32[] memory hotkeys) {
        VaultReads.Slot[] memory slots = vault.recordedSlots(tokenId);
        hotkeys = new bytes32[](slots.length);
        for (uint256 i; i < slots.length; ++i) {
            hotkeys[i] = slots[i].stakedUnder;
        }
    }

    function _taoExitSellsWithin(bytes32[] memory hotkeys, uint256 assets, uint256 excludedSlots, uint256 netuid)
        internal
        view
        returns (bool)
    {
        uint256 price = _alphaPriceRead(netuid);
        for (uint256 i; i < hotkeys.length; ++i) {
            uint256 balance = (excludedSlots >> i) & 1 == 0 ? _getVaultStake(hotkeys[i], netuid) : 0;
            if (balance == 0) continue;
            if (balance <= assets) return true;
            if (_largestUnsweptSale(balance, assets, price) * price / 1e18 >= CHAIN_MIN_STAKE + UNSWEPT_SALE_MARGIN) {
                return true;
            }
        }
        return false;
    }

    function _alphaPriceRead(uint256 netuid) internal view returns (uint256) {
        return MockAlpha(ALPHA_PRECOMPILE).getAlphaPrice(uint16(netuid));
    }

    function _setAlphaPriceReadsZero(uint256 netuid) internal {
        // The chain retains a nonzero price below the EVM reader's precision.
        _setAlphaPrice(netuid, 0.5e9);
    }

    function _zeroPaySlots(bytes32[] memory hotkeys, uint256 netuid) internal view returns (uint256 excluded) {
        MockStaking staking = MockStaking(STAKING_PRECOMPILE);
        bytes32 coldkey = _subnetColdkey(netuid);
        for (uint256 i; i < hotkeys.length; ++i) {
            uint256 held = staking.getStake(hotkeys[i], coldkey, netuid);
            if (held != 0 && staking.quoteTaoOut(uint16(netuid), held) == 0) excluded |= 1 << i;
        }
    }

    /// @dev A refused precompile dispatch returns no data, unlike every vault error.
    function _expectChainRefusal() internal {
        vm.expectRevert(bytes(""));
    }

    function _setRemoveStakeRate(uint256 num, uint256 denom) internal {
        MockStaking(STAKING_PRECOMPILE).setRemoveStakeRate(num, denom);
    }

    function _setRemoveStakeCap(uint256 maxAlpha) internal {
        MockStaking(STAKING_PRECOMPILE).setRemoveStakeCap(maxAlpha);
    }

    function _setDustThreshold(uint256 thresholdTao) internal {
        MockStaking(STAKING_PRECOMPILE).setNominatorMinRequiredStake(thresholdTao);
    }

    function _depositAndWrap(address user, uint256 netuid, uint256 amount) internal returns (uint256 shares) {
        _simulateAlphaDeposit(user, netuid, amount);
        _wrap(user, netuid);
        shares = vault.balanceOf(user, vault.currentTokenId(netuid));
    }

    function _setRemoveStakeReverts(bool v) internal {
        MockStaking(STAKING_PRECOMPILE).setRemoveStakeReverts(v);
    }

    function _setRemoveStakeRevertsFor(bytes32 hotkey, bool v) internal {
        MockStaking(STAKING_PRECOMPILE).setRemoveStakeRevertsFor(hotkey, v);
    }

    function _donateToClone(address clone, uint256 amount) internal {
        vm.deal(clone, clone.balance + amount);
    }

    function _claimQuotedAmount(address user, uint256 tokenId) internal returns (uint256 delivered) {
        uint256 quoted = lens.claimableTaoOf(user, tokenId);
        assertGt(quoted, 0, "nothing quoted to claim");
        uint256 balanceBefore = user.balance;
        vm.prank(user);
        vault.claimTao(tokenId, payable(user));
        delivered = user.balance - balanceBefore;
        assertEq(delivered, quoted);
    }

    function _lastSeen(uint256 tokenId) internal view returns (bytes32[] memory) {
        return lens.lastSeenHotkeys(tokenId);
    }

    /// @dev Makes the ownership precompile report an owner for this hotkey.
    function _simulateHotkeyOwnerPresent(bytes32 hotkey) internal {
        MockStaking(STAKING_PRECOMPILE).setHotkeyDeleted(hotkey, false);
        _recordHotkeyOwner(hotkey);
    }

    /// @dev A validator's hotkey swap keeps its coldkey, so the successor gets the same owner.
    function _simulateSameOwner(bytes32 fromHotkey, bytes32 toHotkey) internal {
        MockStaking mock = MockStaking(STAKING_PRECOMPILE);
        mock.setHotkeyDeleted(toHotkey, false);
        mock.setHotkeyOwner(toHotkey, mock.ownerOf(fromHotkey));
    }

    function _squatterColdkey(bytes32 hotkey) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked("squatter:", hotkey));
    }

    /// @dev A stranger claims the hotkey.
    function _simulateSquatter(bytes32 hotkey) internal {
        MockStaking(STAKING_PRECOMPILE).setHotkeyOwner(hotkey, _squatterColdkey(hotkey));
        MockStaking(STAKING_PRECOMPILE).setHotkeyDeleted(hotkey, false);
    }

    /// @dev Moves every coldkey's stake on the key without changing the successor precompile's response.
    function _simulateOffVaultSwap(uint256 netuid, bytes32 fromHotkey, bytes32 toHotkey) internal {
        require(fromHotkey != toHotkey, "swap needs distinct hotkeys");
        MockStaking(STAKING_PRECOMPILE).moveHotkeyPositions(fromHotkey, toHotkey, netuid);
        _simulateSameOwner(fromHotkey, toHotkey);
    }

    /// @dev The precompile reports a successor while the old hotkey still has an owner.
    function _simulatePerSubnetSwap(uint256 netuid, bytes32 fromHotkey, bytes32 toHotkey) internal {
        _simulateOffVaultSwap(netuid, fromHotkey, toHotkey);
        MockStaking(STAKING_PRECOMPILE).clearHotkeySuccessor(toHotkey, netuid);
        MockStaking(STAKING_PRECOMPILE).setHotkeySuccessor(fromHotkey, netuid, toHotkey);
    }

    /// @dev The precompile reports a successor and no owner for the old hotkey.
    function _simulateFollowedSwap(uint256 netuid, bytes32 fromHotkey, bytes32 toHotkey) internal {
        _simulatePerSubnetSwap(netuid, fromHotkey, toHotkey);
        MockStaking(STAKING_PRECOMPILE).setHotkeyDeleted(fromHotkey, true);
    }

    function _buildSwapTrail(uint256 netuid, bytes32 fromHotkey, uint256 hops) internal returns (bytes32 tip) {
        bytes32 previous = fromHotkey;
        for (uint256 i; i < hops; ++i) {
            tip = keccak256(abi.encode("trail-hop", fromHotkey, i));
            MockStaking(STAKING_PRECOMPILE).setHotkeySuccessor(previous, netuid, tip);
            previous = tip;
        }
        _simulateOffVaultSwap(netuid, fromHotkey, tip);
    }

    function _drainTheFirstSlot(address holder, uint256 netuid) internal {
        uint256 tokenId = vault.currentTokenId(netuid);
        bytes32 followed = vault.recordedSlots(tokenId)[0].stakedUnder;
        uint256 burn =
            (vault.balanceOf(holder, tokenId) * (_getVaultStake(followed, netuid) + 1e6)) / lens.locatedStake(tokenId);
        vm.prank(holder);
        vault.unwrapForTao(tokenId, burn, 0);
        assertEq(_getVaultStake(followed, netuid), 0, "the slot has to be empty for this to mean anything");
    }

    /// @dev Declares the shortfall, waits out the window and writes it off, leaving the token parked.
    function _runOutRecoveryWindow(uint256 tokenId) internal {
        vault.syncBacking(tokenId);
        vm.warp(lens.writeOffDeadline(tokenId));
        vault.syncBacking(tokenId);
    }

    function _parkedStake(uint256 netuid) internal view returns (uint256) {
        return _getVaultStake(vault.parkingHotkey(), netuid);
    }

    /// @dev The chain's sweep of a nomination below its minimum during a price crash deletes the pile unpaid.
    function _sweepDuringCrash(uint256 netuid, bytes32 hotkey) internal returns (uint256 swept) {
        swept = _getVaultStake(hotkey, netuid);
        uint256 price = MockAlpha(ALPHA_PRECOMPILE).chainAlphaPrice(uint16(netuid));
        _setAlphaPrice(netuid, 1);
        MockStaking(STAKING_PRECOMPILE)
            .sweepSmallNomination(hotkey, vault.subnetClone(vault.currentTokenId(netuid)), netuid);
        _setAlphaPrice(netuid, price);
    }

    /// @dev Alice's position, swept, recovered from a stranger and parked.
    function _parkedPosition(uint256 amount) internal returns (uint256 shares, uint256 parkedAtNonce) {
        shares = _depositAndWrap(alice, NETUID1, amount);
        uint256 swept = _sweepDuringCrash(NETUID1, hotkey1);
        vault.syncBacking(TOKEN1);
        _strangerReturns(NETUID1, hotkey4, swept);
        vault.recoverStray(TOKEN1, hotkey4);
        vault.syncBacking(TOKEN1);
        (, parkedAtNonce) = vault.recovery(TOKEN1);
    }

    /// @dev A crumb on the other subnet keeps the hotkey listed, so the transfer lands under the reject-growth flag.
    function _strangerReturns(uint256 netuid, bytes32 hotkey, uint256 amount) internal {
        MockStaking mock = MockStaking(STAKING_PRECOMPILE);
        bytes32 cloneColdkey = _subnetColdkey(netuid);
        mock.setStake(hotkey, cloneColdkey, netuid == NETUID1 ? NETUID2 : NETUID1, CRUMB);
        mock.setHotkeyOwned(hotkey, true);
        _simulateHotkeyOwnerPresent(hotkey);
        _strangerTransfer(hotkey, cloneColdkey, netuid, amount);
    }

    function _strangerTransfer(bytes32 hotkey, bytes32 coldkey, uint256 netuid, uint256 amount) internal {
        MockStaking(STAKING_PRECOMPILE).setStake(hotkey, _toSubstrate(strangerDonor), netuid, amount);
        vm.prank(strangerDonor);
        MockStaking(STAKING_PRECOMPILE).transferStake(coldkey, hotkey, netuid, netuid, amount);
    }

    function _cutTheEdge(bytes32 fromHotkey, bytes32 toHotkey) internal {
        _simulateOffVaultSwap(NETUID1, fromHotkey, toHotkey);
        MockStaking(STAKING_PRECOMPILE).setHotkeyDeleted(fromHotkey, true);
    }
}
