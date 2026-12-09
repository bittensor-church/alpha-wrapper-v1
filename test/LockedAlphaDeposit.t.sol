// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import { Clones } from "@openzeppelin/contracts/proxy/Clones.sol";
import { DepositScenarios } from "./helpers/DepositScenarios.sol";
import { CloneBase } from "src/CloneBase.sol";
import { CloneFactory } from "src/CloneFactory.sol";
import { IAlpha, ALPHA_PRECOMPILE } from "src/interfaces/IAlpha.sol";
import { IStaking, STAKING_PRECOMPILE } from "src/interfaces/IStaking.sol";
import { LockedDeposit, LockedBacking, MailboxNotPrepared, SubnetCloneNotPrepared } from "src/VaultErrors.sol";
import { IAlphaVaultAbi } from "src/interfaces/IAlphaVaultAbi.sol";

contract LockedAlphaDepositTest is DepositScenarios {
    bytes32 internal constant UID = keccak256("random-uid-1");
    bytes32 internal constant NEXT_UID = keccak256("random-uid-2");

    /// @dev The runtime size of an EIP-1167 minimal proxy.
    uint256 private constant MINIMAL_PROXY_SIZE = 45;

    function _create(address user, bytes32 uid) private returns (address mailbox, address clone) {
        vm.prank(user);
        return vault.createMailbox(NETUID1, uid);
    }

    /// @dev Mirrors the factory's derivation so a test can poison a candidate before creation.
    function _mailboxCandidate(address user, bytes32 uid) private view returns (address) {
        bytes32 salt = keccak256(abi.encode("mailbox-v1", user, NETUID1, uid));
        return
            Clones.predictDeterministicAddress(vault.cloneFactory().mailboxLogic(), salt, address(vault.cloneFactory()));
    }

    function _expectCreationRefused(address candidate) private {
        _expectCreationRefused(candidate, UID);
    }

    function _expectCreationRefused(address candidate, bytes32 uid) private {
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IAlphaVaultAbi.CloneContaminated.selector, candidate));
        vault.createMailbox(NETUID1, uid);
    }

    /// @dev One of the three accounts a first creation prepares: the mailbox, the subnet clone or its owner contract.
    function _candidate(uint256 kind, bytes32 uid) private view returns (address) {
        kind = bound(kind, 0, 2);
        if (kind == 0) return _mailboxCandidate(alice, uid);
        address clone = _cloneCandidate(TOKEN1, uid);
        return kind == 1 ? clone : _ownerCandidate(clone);
    }

    function _strangerStakesFor(address candidate) private {
        _recordHotkeyOwner(hotkey5);
        _strangerTransfer(hotkey5, _toSubstrate(candidate), NETUID2, CRUMB);
    }

    function _assertMailboxProtected(address mailbox) private view {
        bytes32 coldkey = _toSubstrate(mailbox);
        _assertProtected(mailbox, coldkey);
        bytes32[] memory owned = mock.getOwnedHotkeys(coldkey);
        assertEq(owned.length, 1, "a mailbox owns its own account as a hotkey");
        assertEq(owned[0], coldkey);
    }

    /// @dev A subnet clone's hotkey belongs to a contract that owns nothing else and never acts again.
    function _assertCloneProtected(address clone) private view {
        bytes32 coldkey = _toSubstrate(clone);
        (, bytes32 owner) = mock.getHotkeyOwner(coldkey);
        _assertProtected(clone, owner);
        assertEq(owner, _toSubstrate(vault.cloneFactory().cloneOwnerOf(coldkey)), "the factory's owner contract");
        assertTrue(owner != _toSubstrate(address(vault)), "the vault does not own a subnet clone's hotkey");
        assertEq(mock.getOwnedHotkeys(coldkey).length, 0, "a subnet clone owns no hotkey");
        bytes32[] memory owned = mock.getOwnedHotkeys(owner);
        assertEq(owned.length, 1, "the owner owns the clone's hotkey and nothing else");
        assertEq(owned[0], coldkey);
        assertEq(_stakingHotkeyCount(owner), 1, "the owner lists the one hotkey it claimed");
    }

    function _assertProtected(address clone, bytes32 expectedOwner) private view {
        bytes32 coldkey = _toSubstrate(clone);
        (bool exists, bytes32 owner) = mock.getHotkeyOwner(coldkey);
        assertEq(clone.code.length, MINIMAL_PROXY_SIZE, "a deployed minimal proxy");
        assertTrue(exists, "the clone's account is a hotkey");
        assertEq(owner, expectedOwner);
        assertTrue(mock.getRejectLockedAlpha(coldkey));
        assertTrue(mock.getRejectStakingHotkeyGrowth(coldkey), "a clone refuses staking-list growth by others");
    }

    function test_CreateMailbox_PublishesAProtectedMailboxAndClone() public {
        assertEq(vault.getDepositAddress(alice, NETUID1), address(0));
        assertEq(vault.subnetClone(TOKEN1), address(0));
        (address mailbox, address clone) = _create(alice, UID);
        assertEq(mailbox, _mailboxCandidate(alice, UID));
        assertEq(clone, _cloneCandidate(TOKEN1, UID));
        assertEq(vault.getDepositAddress(alice, NETUID1), mailbox);
        assertEq(vault.subnetClone(TOKEN1), clone);
        assertEq(CloneBase(mailbox).wrapper(), address(vault));
        assertEq(CloneBase(clone).wrapper(), address(vault));
        _assertMailboxProtected(mailbox);
        _assertCloneProtected(clone);
        (bytes32[] memory listed, uint64 total) = mock.getStakingHotkeys(_toSubstrate(mailbox), 0, 1);
        assertEq(total, 1, "a mailbox lists the hotkey it claimed");
        assertEq(listed[0], _toSubstrate(mailbox));
        assertEq(_stakingHotkeyCount(_toSubstrate(clone)), 0, "a subnet clone lists nothing until it stakes");
        (, bytes32 owner) = mock.getHotkeyOwner(_toSubstrate(clone));
        assertEq(owner, _toSubstrate(_ownerCandidate(clone)), "the owner is the contract derived from the clone");
        assertEq(_stakingHotkeyCount(_toSubstrate(address(vault))), 1, "the vault lists parking only");
    }

    function test_Vault_ListsParkingOnly_HoweverManyClonesItCreates() public {
        _registerSubnet(99, hotkey5);
        _create(alice, UID);
        vm.prank(alice);
        vault.createMailbox(NETUID2, UID);
        vm.prank(alice);
        vault.createMailbox(99, UID);

        bytes32 vaultColdkey = _toSubstrate(address(vault));
        assertEq(_stakingHotkeyCount(vaultColdkey), 1);
        bytes32[] memory owned = mock.getOwnedHotkeys(vaultColdkey);
        assertEq(owned.length, 1, "the vault owns the parking hotkey and nothing else");
        assertEq(owned[0], PARKING_HOTKEY);
    }

    function test_RevertWhen_CloneOwnerCandidateIsPreclaimed() public {
        address candidate = _ownerCandidate(_cloneCandidate(TOKEN1, UID));
        mock.setHotkeyOwner(_toSubstrate(candidate), _toSubstrate(bob));
        _expectCreationRefused(candidate);

        (, address clone) = _create(alice, NEXT_UID);
        _assertCloneProtected(clone);
    }

    function test_Constructor_RefusesStakingListGrowthAndListsOnlyParking() public view {
        bytes32 vaultColdkey = _toSubstrate(address(vault));
        assertTrue(mock.getRejectStakingHotkeyGrowth(vaultColdkey), "the vault refuses staking-list growth by others");
        assertEq(_listedHotkeys(vaultColdkey), _hotkeys(PARKING_HOTKEY), "parking is the vault's only entry");
    }

    function test_RevertWhen_MailboxCandidateAcceptsLockedAlpha() public {
        address mailbox = _mailboxCandidate(alice, UID);
        mock.setAcceptsLockedAlpha(_toSubstrate(mailbox), true);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IAlphaVaultAbi.CloneProtectionFailed.selector, mailbox));
        vault.createMailbox(NETUID1, UID);
    }

    function test_Wrap_ReadsAlphaPriceOnce() public {
        _simulateAlphaDeposit(alice, NETUID1, 100 * ALPHA);
        vm.expectCall(ALPHA_PRECOMPILE, abi.encodeCall(IAlpha.getAlphaPrice, (uint16(NETUID1))), 1);
        _wrap(alice, NETUID1);
        assertEq(vault.balanceOf(alice, TOKEN1), 100e18, "a first deposit mints 1e9 shares per RAO");
    }

    function test_CreateMailbox_ReusesSharedCloneAndIgnoresLaterUidForExistingAddresses() public {
        (address aliceMailbox, address clone) = _create(alice, UID);
        (address bobMailbox, address shared) = _create(bob, NEXT_UID);
        assertEq(shared, clone);
        assertTrue(aliceMailbox != bobMailbox);
        (address sameMailbox, address sameClone) = _create(alice, NEXT_UID);
        assertEq(sameMailbox, aliceMailbox);
        assertEq(sameClone, clone);
        _assertMailboxProtected(bobMailbox);
    }

    function test_CreateMailbox_NewGenerationReusesMailboxButCreatesNewSubnetClone() public {
        (address mailbox, address oldClone) = _create(alice, UID);
        _reregisterSubnet(NETUID1);
        (address sameMailbox, address newClone) = _create(alice, UID);
        assertEq(sameMailbox, mailbox);
        assertTrue(newClone != oldClone);
        assertEq(vault.subnetClone(TOKEN1), oldClone);
        _assertCloneProtected(newClone);
    }

    function test_RevertWhen_WrappingBeforeTheCloneIsPrepared() public {
        vm.prank(alice);
        vm.expectRevert(SubnetCloneNotPrepared.selector);
        vault.wrap(NETUID1, hotkey1, 0);
    }

    function test_RevertWhen_WrappingWithoutAMailbox() public {
        _create(bob, UID);
        vm.prank(alice);
        vm.expectRevert(MailboxNotPrepared.selector);
        vault.wrap(NETUID1, hotkey1, 0);
    }

    function test_RevertWhen_MailboxCandidateIsPreclaimed() public {
        address candidate = _mailboxCandidate(alice, UID);
        mock.setHotkeyOwner(_toSubstrate(candidate), _toSubstrate(bob));
        _expectCreationRefused(candidate);
    }

    function test_RevertWhen_SubnetCloneCandidateIsPreclaimed() public {
        address candidate = _cloneCandidate(TOKEN1, UID);
        mock.setHotkeyOwner(_toSubstrate(candidate), _toSubstrate(bob));
        _expectCreationRefused(candidate);
    }

    function test_CreateMailbox_FreshUidSidestepsPreclaimedCandidates() public {
        mock.setHotkeyOwner(_toSubstrate(_mailboxCandidate(alice, UID)), _toSubstrate(bob));
        mock.setHotkeyOwner(_toSubstrate(_cloneCandidate(TOKEN1, UID)), _toSubstrate(bob));

        (address mailbox, address clone) = _create(alice, NEXT_UID);

        assertEq(mailbox, _mailboxCandidate(alice, NEXT_UID));
        assertEq(clone, _cloneCandidate(TOKEN1, NEXT_UID));
        _assertMailboxProtected(mailbox);
        _assertCloneProtected(clone);
    }

    function test_RevertWhen_CloneCandidateIsASwapDestination() public {
        address candidate = _cloneCandidate(TOKEN1, UID);
        mock.setColdkeyRoot(_toSubstrate(candidate), _toSubstrate(bob));
        _expectCreationRefused(candidate);
    }

    function test_RevertWhen_CloneCandidateOwnsOtherHotkeys() public {
        address candidate = _cloneCandidate(TOKEN1, UID);
        mock.setHotkeyOwner(hotkey5, _toSubstrate(candidate));
        _expectCreationRefused(candidate);
    }

    function testFuzz_RevertWhen_CandidateOwnsTheSubnet(bytes32 uid, uint256 kind) public {
        address candidate = _candidate(kind, uid);
        _setSubnetOwner(NETUID1, candidate);
        _expectCreationRefused(candidate, uid);
    }

    function testFuzz_CreateMailbox_FreshUidSidestepsACandidateThatOwnsTheSubnet(bytes32 uid, uint256 kind) public {
        _setSubnetOwner(NETUID1, _candidate(kind, uid));
        bytes32 freshUid = keccak256(abi.encode(uid));

        (address mailbox, address clone) = _create(alice, freshUid);

        assertEq(mailbox, _mailboxCandidate(alice, freshUid));
        assertEq(clone, _cloneCandidate(TOKEN1, freshUid));
        _assertMailboxProtected(mailbox);
        _assertCloneProtected(clone);
    }

    function testFuzz_CreateMailbox_AcceptsACandidateThatOwnsAnotherSubnet(bytes32 uid, uint256 kind) public {
        _setSubnetOwner(NETUID2, _candidate(kind, uid));

        (address mailbox, address clone) = _create(alice, uid);

        assertEq(mailbox, _mailboxCandidate(alice, uid));
        assertEq(clone, _cloneCandidate(TOKEN1, uid));
        _assertMailboxProtected(mailbox);
        _assertCloneProtected(clone);
    }

    function test_RevertWhen_MailboxCandidateAlreadyStakes() public {
        address candidate = _mailboxCandidate(alice, UID);
        _strangerStakesFor(candidate);
        _expectCreationRefused(candidate);
    }

    function test_RevertWhen_CloneCandidateAlreadyStakes() public {
        address candidate = _cloneCandidate(TOKEN1, UID);
        _strangerStakesFor(candidate);
        _expectCreationRefused(candidate);
    }

    function test_CreateMailbox_FreshUidSidestepsStakingCandidates() public {
        _strangerStakesFor(_mailboxCandidate(alice, UID));
        _strangerStakesFor(_cloneCandidate(TOKEN1, UID));

        (address mailbox, address clone) = _create(alice, NEXT_UID);

        _assertMailboxProtected(mailbox);
        _assertCloneProtected(clone);
    }

    /// @dev Stake and conviction may use different hotkeys; neither may enter backing through a poisoned candidate.
    function test_RevertWhen_CloneCandidateHoldsLockedAlphaOnAnotherHotkey() public {
        address candidate = _cloneCandidate(TOKEN1, UID);
        bytes32 coldkey = _toSubstrate(candidate);
        mock.setStake(hotkey5, coldkey, NETUID1, 40 * ALPHA);
        mock.setLockedAlpha(coldkey, NETUID1, hotkey1, 40 * ALPHA);
        _expectCreationRefused(candidate);
    }

    function test_FullyExitedCloneHoldingOnlyTao_StaysProtected() public {
        (, address clone) = _create(alice, UID);
        uint256 shares = _depositAndWrap(alice, NETUID1, 100 * ALPHA);
        vm.prank(alice);
        vault.unwrap(TOKEN1, shares, _toSubstrate(alice), 0);
        _donateToClone(clone, TAO);
        assertEq(_totalVaultStakeAcrossHotkeys(NETUID1), 0);
        _assertCloneProtected(clone);
    }

    function test_RevertWhen_MailboxHoldsLockedAlpha() public {
        _simulateAlphaDeposit(alice, NETUID1, 100 * ALPHA);
        mock.setLockedAlpha(_mailboxColdkey(alice, NETUID1), NETUID1, hotkey5, 1);
        vm.expectCall(STAKING_PRECOMPILE, abi.encodeWithSelector(IStaking.transferStakeAndHotkey.selector), 0);
        vm.prank(alice);
        vm.expectRevert(LockedDeposit.selector);
        vault.wrap(NETUID1, hotkey1, 0);
    }

    function test_RevertWhen_BackingHoldsLockedAlpha() public {
        uint256 shares = _depositAndWrap(alice, NETUID1, 40 * ALPHA);
        _simulateAlphaDeposit(bob, NETUID1, ALPHA);
        mock.setLockedAlpha(_subnetColdkey(NETUID1), NETUID1, hotkey5, 1);
        vm.expectRevert(LockedBacking.selector);
        lens.totalStake(TOKEN1);
        vm.prank(bob);
        vm.expectRevert(LockedBacking.selector);
        vault.wrap(NETUID1, hotkey1, 0);
        vm.prank(alice);
        vm.expectRevert(LockedBacking.selector);
        vault.unwrap(TOKEN1, shares, _toSubstrate(alice), 0);
        vm.prank(alice);
        vm.expectRevert(LockedBacking.selector);
        vault.unwrapForTao(TOKEN1, shares, 0);
    }

    function test_RevertWhen_NonVaultCallsTheFactory() public {
        CloneFactory factory = vault.cloneFactory();
        vm.prank(bob);
        vm.expectRevert(CloneFactory.NotVault.selector);
        factory.deployMailbox(alice, uint16(NETUID1), UID);
        vm.prank(bob);
        vm.expectRevert(CloneFactory.NotVault.selector);
        factory.deployCloneOwner(hotkey5, uint16(NETUID1));
    }
}
