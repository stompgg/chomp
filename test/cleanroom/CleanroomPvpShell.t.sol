// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IEngineHook} from "../../src/IEngineHook.sol";
import {CleanroomEngine} from "../../src/cleanroom/CleanroomEngine.sol";
import {CleanroomShellBase} from "../../src/cleanroom/CleanroomShellBase.sol";
import {FrameLib} from "../../src/cleanroom/FrameLib.sol";
import {CleanroomDoublesBase} from "./CleanroomDoublesBase.sol";
import {ReplayData} from "./ReplayData.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice An end hook that records its calls and what winnerOf said inside them.
contract RecordingHook is IEngineHook {
    CleanroomEngine public engine;
    uint256 public calls;
    uint256 public lastHandle;
    uint256 public winnerSeen;

    constructor(CleanroomEngine e) {
        engine = e;
    }

    function getStepsBitmap() external pure returns (uint16) {
        return 0x08;
    }

    function onBattleStart(bytes32) external {}
    function onRoundStart(bytes32) external {}
    function onRoundEnd(bytes32) external {}

    function onBattleEnd(bytes32 key) external {
        ++calls;
        lastHandle = uint256(key);
        winnerSeen = engine.winnerOf(uint256(key));
    }
}

contract RevertingHook is IEngineHook {
    function getStepsBitmap() external pure returns (uint16) {
        return 0x08;
    }

    function onBattleStart(bytes32) external {}
    function onRoundStart(bytes32) external {}
    function onRoundEnd(bytes32) external {}

    function onBattleEnd(bytes32) external pure {
        revert("no");
    }
}

/// @notice Burns every unit of gas it is given.
contract GasBurnHook is IEngineHook {
    uint256 internal x;

    function getStepsBitmap() external pure returns (uint16) {
        return 0x08;
    }

    function onBattleStart(bytes32) external {}
    function onRoundStart(bytes32) external {}
    function onRoundEnd(bytes32) external {}

    function onBattleEnd(bytes32) external {
        while (true) {
            ++x;
        }
    }
}

/// @notice Returns (and reverts with) a megabyte of data.
contract ReturnBombHook {
    fallback() external {
        assembly {
            revert(0, 1000000)
        }
    }
}

/// @notice Shell fixes of the clean-room PvP engines (CleanroomShellBase and the two engines): end-hook
///         tolerance, stale-region settlement, staged-turn failure, signature binding, region bounds,
///         offer expiry and cancel, turn records for executed turns only, log-only replay.
///         Singles battles here play the 27-entry mainnet replay (catalog team 0, replay roster).
contract CleanroomPvpShellTest is CleanroomDoublesBase {
    uint256 constant R = 7;

    function _key(uint256 handle) internal view returns (bytes32) {
        return _signKey(address(cr), handle);
    }

    function _handleOf(uint256 region) internal view returns (uint256) {
        return (region << 16) | (uint256(vm.load(address(cr), _hdrSlot(region))) >> FrameLib.GEN_SHIFT & 0xFFFF);
    }

    function _hdrSlot(uint256 region) internal pure returns (bytes32) {
        return bytes32(uint256(keccak256("chomp.cleanroom.region")) + region * 128 + FrameLib.R_HDR);
    }

    function _start(uint256 region, address hook) internal returns (uint256 handle) {
        bytes memory cd = _crPvpStartCd(region, hook);
        vm.prank(p1);
        _callOrBubble(address(cr), cd);
        handle = _handleOf(region);
    }

    function _signTurn(uint256 handle, uint256 turnId, uint256 entry)
        internal
        view
        returns (uint256 packed, bytes32 r, bytes32 vs)
    {
        return _buildTurnSubmissionForDomain(
            _domainSeparatorFor("CleanroomEngine", address(cr)), _key(handle), uint64(turnId), entry, P0_PK, P1_PK
        );
    }

    /// @dev Submits replay entry `i` as a direct signed turn.
    function _submit(uint256 handle, uint256 i) internal returns (uint256 winnerPlusOne) {
        (uint256 packed, bytes32 r, bytes32 vs) = _signTurn(handle, i, ReplayData.entries()[i]);
        vm.prank(i % 2 == 0 ? p0 : p1);
        winnerPlusOne = cr.submitTurnAndExecute(handle, packed, r, vs);
    }

    /// @dev Plays the whole replay (the last turn ends the game: p1 wins).
    function _playReplay(uint256 handle) internal returns (uint256 w) {
        uint256 n = ReplayData.entries().length;
        for (uint256 i; i < n; i++) {
            w = _submit(handle, i);
        }
    }

    function _count(Vm.Log[] memory logs, address emitter, bytes32 topic0) internal pure returns (uint256 n) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == emitter && logs[i].topics.length > 0 && logs[i].topics[0] == topic0) {
                n++;
            }
        }
    }

    bytes32 constant HOOK_FAILED = keccak256("PvpHookFailed(uint256)");

    // ---- 1: the end hook may fail ----

    function _hookCase(address hook, bool expectFail) internal {
        uint256 h = _start(R, hook);
        vm.recordLogs();
        uint256 w = _playReplay(h);
        assertEq(w, 2, "the game ends");
        assertEq(cr.winnerOf(h), 2, "the winner is committed");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, address(cr), HOOK_FAILED), expectFail ? 1 : 0, "PvpHookFailed");
    }

    function test_revertingEndHookDoesNotBlockTheEnd() public {
        _hookCase(address(new RevertingHook()), true);
    }

    function test_gasBurningEndHookDoesNotBlockTheEnd() public {
        _hookCase(address(new GasBurnHook()), true);
    }

    function test_returnBombEndHookDoesNotBlockTheEnd() public {
        _hookCase(address(new ReturnBombHook()), true);
    }

    function test_workingEndHookRunsAfterTheWinnerIsCommitted() public {
        RecordingHook hook = new RecordingHook(cr);
        uint256 h = _start(R, address(hook));
        _hookCase2(h, hook);
    }

    function _hookCase2(uint256 h, RecordingHook hook) internal {
        vm.recordLogs();
        _playReplay(h);
        assertEq(hook.calls(), 1, "hook called once");
        assertEq(hook.lastHandle(), h);
        assertEq(hook.winnerSeen(), 2, "winnerOf inside the hook");
        assertEq(_count(vm.getRecordedLogs(), address(cr), HOOK_FAILED), 0, "no failure");
    }

    function test_forfeitAndStaleEndsTolerateAFailingHook() public {
        uint256 h = _start(R, address(new RevertingHook()));
        vm.prank(p0);
        cr.forfeitPvp(h, p1);
        assertEq(cr.winnerOf(h), 2);
        uint256 h2 = _start(R, address(new GasBurnHook()));
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        cr.endStalePvp(h2);
        assertEq(cr.winnerOf(h2), 1, "p0 credited");
    }

    /// @dev A caller that cannot cover the hook's cap plus the 63/64 holdback gets a revert, not a
    ///      silently starved hook.
    function test_endIsRefusedWithoutGasForTheHook() public {
        RecordingHook hook = new RecordingHook(cr);
        uint256 h = _start(R, address(hook));
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        (bool ok, bytes memory ret) = address(cr).call{gas: 600_000}(abi.encodeCall(cr.endStalePvp, (h)));
        assertFalse(ok);
        assertEq(bytes4(ret), CleanroomShellBase.NotEnoughGas.selector);
        assertEq(hook.calls(), 0);
        cr.endStalePvp(h);
        assertEq(hook.calls(), 1);
    }

    // ---- 2: a stale battle is settled before its region is reused ----

    function test_staleOverwriteSettlesTheOldBattle() public {
        RecordingHook hook = new RecordingHook(cr);
        uint256 h = _start(R, address(hook));
        _submit(h, 0);
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        vm.recordLogs();
        uint256 h2 = _start(R, address(0));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(h2 != h, "a new generation");
        assertEq(hook.calls(), 1, "old battle's hook called");
        assertEq(hook.lastHandle(), h);
        assertEq(hook.winnerSeen(), 1, "p0 credited, committed before the hook");
        uint256 ends;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(cr) && logs[i].topics.length == 2 && uint256(logs[i].topics[0]) == h) {
                ends++;
                assertEq(uint256(logs[i].topics[1]), 1, "PvpEnd winner");
            }
        }
        assertEq(ends, 1, "PvpEnd for the old battle");
        vm.expectRevert(CleanroomShellBase.StaleHandle.selector);
        cr.winnerOf(h);
    }

    function test_staleOverwriteWithAFailingHookStillStarts() public {
        uint256 h = _start(R, address(new RevertingHook()));
        vm.warp(vm.getBlockTimestamp() + 1 hours + 1);
        vm.recordLogs();
        uint256 h2 = _start(R, address(0));
        assertTrue(h2 != h);
        assertEq(_count(vm.getRecordedLogs(), address(cr), HOOK_FAILED), 1);
    }

    function test_liveRegionIsNotOverwritten() public {
        _start(R, address(0));
        bytes memory cd = _crPvpStartCd(R, address(0));
        vm.prank(p1);
        vm.expectRevert(CleanroomShellBase.RegionBusy.selector);
        address(cr).call(cd);
    }

    // ---- 5: region indices are bounded ----

    function test_regionIndexIsBounded() public {
        uint256 top = (uint256(1) << 24) - 1;
        _start(top, address(0)); // the last region is fine
        bytes memory cd = _crPvpStartCd(1 << 24, address(0));
        vm.prank(p1);
        vm.expectRevert(CleanroomShellBase.BadRegion.selector);
        address(cr).call(cd);
        // A handle longer than 40 bits names no region, even when its low bits match one that exists.
        uint256 h = _handleOf(top);
        vm.expectRevert(CleanroomShellBase.StaleHandle.selector);
        cr.winnerOf(h | (uint256(1) << 40));
        vm.expectRevert(CleanroomShellBase.StaleHandle.selector);
        cr.executeBuffered(h | (uint256(1) << 200));
        assertEq(cr.winnerOf(h), 0);
    }

    // ---- 4: turn signatures bind the battle, not just its 16-bit generation ----

    /// @dev After the generation wraps (65,536 starts in a region), an old battle's signed turn must not
    ///      verify in the new battle that carries the same generation: the key also binds the start time.
    function test_signatureDoesNotReplayAcrossGenerations() public {
        uint256 hA = _start(R, address(0));
        (uint256 packedA, bytes32 rA, bytes32 vsA) = _signTurn(hA, 0, ReplayData.entries()[0]);
        vm.prank(p0);
        cr.forfeitPvp(hA, p1);
        vm.warp(vm.getBlockTimestamp() + 5);
        uint256 hB = _start(R, address(0));
        assertTrue(hA != hB);
        // Emulate 65,535 more starts: battle B now carries battle A's generation.
        bytes32 slot = _hdrSlot(R);
        uint256 hdr = uint256(vm.load(address(cr), slot));
        hdr = (hdr & ~(uint256(0xFFFF) << FrameLib.GEN_SHIFT)) | ((hA & 0xFFFF) << FrameLib.GEN_SHIFT);
        vm.store(address(cr), slot, bytes32(hdr));
        assertEq(_handleOf(R), hA, "same handle again");
        vm.prank(p0);
        vm.expectRevert();
        cr.submitTurnAndExecute(hA, packedA, rA, vsA);
        vm.prank(p0);
        vm.expectRevert();
        address(cr).call(_compactTurnCd(R, packedA, rA, vsA));
        // Battle B's own signature still works.
        (uint256 packedB, bytes32 rB, bytes32 vsB) = _signTurn(hA, 0, ReplayData.entries()[0]);
        vm.prank(p0);
        cr.submitTurnAndExecute(hA, packedB, rB, vsB);
    }

    // ---- 6: offer deadline and cancel ----

    function test_expiredOfferIsRefused() public {
        uint64 deadline = uint64(vm.getBlockTimestamp() + 100);
        bytes memory cd = _crPvpStartCd(R, address(0), deadline);
        bytes memory dcd = _doublesStartCd(R, address(0), deadline);
        vm.warp(deadline + 1);
        vm.prank(p1);
        vm.expectRevert(CleanroomShellBase.OfferExpired.selector);
        address(cr).call(cd);
        vm.prank(p1);
        vm.expectRevert(CleanroomShellBase.OfferExpired.selector);
        address(dce).call(dcd);
        // At the deadline second it is still good.
        vm.warp(deadline);
        vm.prank(p1);
        _callOrBubble(address(cr), cd);
        vm.prank(p1);
        _callOrBubble(address(dce), dcd);
        assertEq(cr.offerNonces(p0), 1);
        assertEq(dce.offerNonces(p0), 1);
    }

    function test_offerDeadlineIsSigned() public {
        // A deadline other than the signed one fails the signature.
        bytes memory cd = _crPvpStartCd(R, address(0), uint64(vm.getBlockTimestamp() + 100));
        (bytes4 sel, bytes memory args) = (bytes4(cd), _slice(cd, 4));
        (uint256 region, CleanroomEngine.PvpOffer memory o, bytes32 r, bytes32 vs) =
            abi.decode(args, (uint256, CleanroomEngine.PvpOffer, bytes32, bytes32));
        o.deadline += 1;
        vm.prank(p1);
        vm.expectRevert(CleanroomShellBase.InvalidSignature.selector);
        address(cr).call(abi.encodePacked(sel, abi.encode(region, o, r, vs)));
    }

    function _slice(bytes memory b, uint256 from) internal pure returns (bytes memory out) {
        out = new bytes(b.length - from);
        for (uint256 i; i < out.length; i++) {
            out[i] = b[from + i];
        }
    }

    function test_cancelOffersVoidsOpenOffers() public {
        bytes memory cd = _crPvpStartCd(R, address(0));
        bytes memory dcd = _doublesStartCd(R, address(0));
        vm.prank(p0);
        cr.cancelOffers(5);
        vm.prank(p0);
        dce.cancelOffers(1);
        assertEq(cr.offerNonces(p0), 5);
        vm.prank(p1);
        vm.expectRevert(CleanroomShellBase.BadNonce.selector);
        address(cr).call(cd);
        vm.prank(p1);
        vm.expectRevert(CleanroomShellBase.BadNonce.selector);
        address(dce).call(dcd);
        // The nonce only moves forward.
        vm.prank(p0);
        vm.expectRevert(CleanroomShellBase.BadNonce.selector);
        cr.cancelOffers(5);
        vm.prank(p0);
        vm.expectRevert(CleanroomShellBase.BadNonce.selector);
        cr.cancelOffers(uint256(type(uint64).max) + 1);
        // A fresh offer at the new nonce works.
        _start(R, address(0));
        assertEq(cr.offerNonces(p0), 6);
    }
}
