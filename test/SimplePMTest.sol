// SPDX-License-Identifier: AGPL-3.0
pragma solidity ^0.8.0;

import {IEngine} from "../src/IEngine.sol";
import {SimplePM} from "../src/hooks/SimplePM.sol";
import {MockSimplePMEngine} from "./mocks/MockSimplePMEngine.sol";
import "forge-std/Test.sol";

contract ReentrantClaimer {
    SimplePM public pm;
    bytes32 public battleKey;
    bool public shouldReenter;

    constructor(SimplePM _pm) {
        pm = _pm;
    }

    function setup(bytes32 _battleKey, bool _shouldReenter) external {
        battleKey = _battleKey;
        shouldReenter = _shouldReenter;
    }

    function claim() external {
        address[] memory claimants = new address[](1);
        claimants[0] = address(this);
        pm.claimShares(battleKey, claimants);
    }

    function buySharesOnBehalf(bytes32 _battleKey, bool isP0) external payable {
        pm.buyShares{value: msg.value}(_battleKey, isP0);
    }

    receive() external payable {
        if (shouldReenter) {
            shouldReenter = false;
            address[] memory claimants = new address[](1);
            claimants[0] = address(this);
            pm.claimShares(battleKey, claimants);
        }
    }
}

contract ReentrantBuyer {
    SimplePM public pm;
    bytes32 public battleKey;
    bool public shouldReenter;

    constructor(SimplePM _pm) {
        pm = _pm;
    }

    function setup(bytes32 _battleKey, bool _shouldReenter) external {
        battleKey = _battleKey;
        shouldReenter = _shouldReenter;
    }

    function buySharesOnBehalf(bytes32 _battleKey, bool isP0) external payable {
        pm.buyShares{value: msg.value}(_battleKey, isP0);
    }

    function claim() external {
        address[] memory claimants = new address[](1);
        claimants[0] = address(this);
        pm.claimShares(battleKey, claimants);
    }

    receive() external payable {
        if (shouldReenter) {
            shouldReenter = false;
            pm.buyShares{value: msg.value}(battleKey, true);
        }
    }
}

// Accepts ETH only when toggled on, so a bulk claim can exercise the failed-transfer path.
contract ToggleReceiver {
    SimplePM public pm;
    bool public accept;

    constructor(SimplePM _pm) {
        pm = _pm;
    }

    function setAccept(bool _accept) external {
        accept = _accept;
    }

    function buy(bytes32 battleKey, bool isP0) external payable {
        pm.buyShares{value: msg.value}(battleKey, isP0);
    }

    receive() external payable {
        require(accept, "reject");
    }
}

contract SimplePMTest is Test {
    SimplePM public pm;
    MockSimplePMEngine public mockEngine;

    // Mirrors of the contract's events for vm.expectEmit.
    event sharesBought(bytes32 indexed battleKey, address indexed buyer, uint256 word0, uint256 word1);
    event sharesClaimed(bytes32 indexed battleKey, address indexed claimant, uint256 amount);

    // Independent re-implementation of the event's packing layout, so expectEmit cross-checks
    // the contract's bit math rather than reusing it.
    function _packWords(bool isP0, uint96 sharesMinted, uint96 p0Shares, uint96 p1Shares, uint96 totalDeposits)
        internal
        pure
        returns (uint256 word0, uint256 word1)
    {
        word0 = uint256(sharesMinted) | (uint256(p0Shares) << 96) | (isP0 ? uint256(1) << 192 : 0);
        word1 = uint256(p1Shares) | (uint256(totalDeposits) << 96);
    }

    bytes32 constant BATTLE_KEY = bytes32(uint256(1));

    address constant ALICE = address(0x1);
    address constant BOB = address(0x2);
    address constant CHARLIE = address(0x3);
    address constant P0 = address(0xA0);
    address constant P1 = address(0xB0);

    function setUp() public {
        mockEngine = new MockSimplePMEngine();
        pm = new SimplePM(IEngine(address(mockEngine)));

        // Default: valid battle at turn 0, p0=P0, p1=P1, no winner yet
        mockEngine.setStartTimestamp(BATTLE_KEY, 1);
        mockEngine.setTurnId(BATTLE_KEY, 0);
        mockEngine.setPlayers(BATTLE_KEY, P0, P1);

        vm.deal(ALICE, 100 ether);
        vm.deal(BOB, 100 ether);
        vm.deal(CHARLIE, 100 ether);
    }

    function _one(address who) internal pure returns (address[] memory claimants) {
        claimants = new address[](1);
        claimants[0] = who;
    }

    function _two(address a, address b) internal pure returns (address[] memory claimants) {
        claimants = new address[](2);
        (claimants[0], claimants[1]) = (a, b);
    }

    function _buy(address who, bool isP0, uint256 amount) internal {
        vm.prank(who);
        pm.buyShares{value: amount}(BATTLE_KEY, isP0);
    }

    /// @dev Claims for `who` alone and returns what they were paid.
    function _claim(address who) internal returns (uint256) {
        uint256 before = who.balance;
        pm.claimShares(BATTLE_KEY, _one(who));
        return who.balance - before;
    }

    function _assertShares(address who, uint256 p0, uint256 p1) internal view {
        (uint128 p0Balance, uint128 p1Balance) = pm.sharesPerUserForBattle(BATTLE_KEY, who);
        assertEq(p0Balance, p0, "p0 shares");
        assertEq(p1Balance, p1, "p1 shares");
    }

    function _assertMarket(uint256 p0, uint256 p1, uint256 deposits) internal view {
        (uint96 p0Shares, uint96 p1Shares, uint96 totalDeposits) = pm.marketForBattle(BATTLE_KEY);
        assertEq(p0Shares, p0, "market p0");
        assertEq(p1Shares, p1, "market p1");
        assertEq(totalDeposits, deposits, "market deposits");
    }

    // ----- Buying -----

    function test_buysAccumulatePerSide() public {
        _buy(ALICE, true, 1 ether);
        _buy(ALICE, true, 2 ether);
        _buy(ALICE, false, 1 ether);
        _buy(BOB, false, 3 ether);
        _assertMarket(3 ether, 4 ether, 7 ether);
        _assertShares(ALICE, 3 ether, 1 ether);
        _assertShares(BOB, 0, 3 ether);
    }

    /// @dev 2% per turn, over executed plus buffered turns, in singles and in 2-slot battles alike.
    function test_feeAndCutoffFollowTheEffectiveTurn() public {
        // [executed, buffered, shares minted for 100; 0 = too late]
        uint256[3][8] memory cases = [
            [uint256(0), 0, 100],
            [uint256(5), 0, 90],
            [uint256(0), 10, 80],
            [uint256(5), 5, 80],
            [uint256(15), 0, 70],
            [uint256(10), 5, 70],
            [uint256(16), 0, 0],
            [uint256(0), 16, 0]
        ];
        for (uint256 mode; mode < 2; ++mode) {
            for (uint256 i; i < cases.length; ++i) {
                bytes32 key = keccak256(abi.encode(mode, i));
                mockEngine.setStartTimestamp(key, 1);
                mockEngine.setTwoSlotMode(key, mode == 1);
                mockEngine.setTurnId(key, cases[i][0]);
                mockEngine.setNumBuffered(key, cases[i][1]);
                if (cases[i][2] == 0) {
                    vm.expectRevert(abi.encodeWithSelector(SimplePM.TooLate.selector, 16));
                }
                vm.prank(ALICE);
                pm.buyShares{value: 100}(key, true);
                (uint128 p0Balance,) = pm.sharesPerUserForBattle(key, ALICE);
                assertEq(p0Balance, cases[i][2]);
            }
        }
    }

    function test_unknownBattleTakesNoBetsOrClaims() public {
        bytes32 unknown = bytes32(uint256(999));
        vm.expectRevert(abi.encodeWithSelector(SimplePM.InvalidBattle.selector, unknown));
        pm.buyShares{value: 1 ether}(unknown, true);
        vm.expectRevert(abi.encodeWithSelector(SimplePM.GameNotOver.selector, unknown));
        pm.claimShares(unknown, _one(ALICE));
    }

    /// @dev A battle can end inside the betting window; a bet on the known winner would take the pool risk-free.
    function test_noBetsOnceEitherSideHasWon() public {
        mockEngine.setTurnId(BATTLE_KEY, 3);
        _buy(ALICE, false, 1 ether);
        address[2] memory winners = [P0, P1];
        for (uint256 i; i < 2; ++i) {
            mockEngine.setWinner(BATTLE_KEY, winners[i]);
            vm.prank(BOB);
            vm.expectRevert(abi.encodeWithSelector(SimplePM.GameOver.selector, BATTLE_KEY));
            pm.buyShares{value: 10 ether}(BATTLE_KEY, i == 0);
        }
        _assertMarket(0, 0.94 ether, 1 ether);
    }

    // ----- Claiming -----

    function test_claimRevertsUntilTheGameIsOver() public {
        _buy(ALICE, true, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(SimplePM.GameNotOver.selector, BATTLE_KEY));
        pm.claimShares(BATTLE_KEY, _one(ALICE));
    }

    /// @dev Alice backs both sides, Bob only the loser, Charlie nobody.
    function test_winningSideTakesThePool() public {
        address[2] memory winners = [P0, P1];
        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < 2; ++i) {
            bool p0Wins = i == 0;
            _buy(ALICE, p0Wins, 1 ether);
            _buy(ALICE, !p0Wins, 1 ether);
            _buy(BOB, !p0Wins, 2 ether);
            mockEngine.setWinner(BATTLE_KEY, winners[i]);
            assertEq(_claim(CHARLIE), 0, "no shares");
            assertEq(_claim(BOB), 0, "losing side");
            assertEq(_claim(ALICE), 4 ether, "whole pool");
            assertEq(_claim(ALICE), 0, "second claim");
            _assertShares(ALICE, 0, 0);
            _assertShares(BOB, 0, 0);
            assertEq(address(pm).balance, 0);
            vm.revertToState(snapshot);
        }
    }

    /// @dev An early bet mints more shares than an equal late one, so it takes more of the pool.
    function test_payoutIsProportionalToShares() public {
        _buy(ALICE, true, 1 ether);
        mockEngine.setTurnId(BATTLE_KEY, 10);
        _buy(BOB, true, 1 ether);
        mockEngine.setWinner(BATTLE_KEY, P0);
        assertEq(_claim(ALICE), uint256(2 ether) * 1 ether / 1.8 ether);
        assertEq(_claim(BOB), uint256(2 ether) * 0.8 ether / 1.8 ether);
    }

    /// @dev 7 ether over 6 ether of winning shares doesn't divide evenly.
    function test_roundingNeverOverpays() public {
        address loser = address(0x4);
        vm.deal(loser, 1 ether);
        _buy(ALICE, true, 1 ether);
        _buy(BOB, true, 2 ether);
        _buy(CHARLIE, true, 3 ether);
        _buy(loser, false, 1 ether);
        mockEngine.setWinner(BATTLE_KEY, P0);
        uint256 paid = _claim(ALICE) + _claim(BOB) + _claim(CHARLIE);
        assertLe(paid, 7 ether);
        assertGe(paid, 7 ether - 3, "at most a few wei of dust");
    }

    function test_refundsProRataWhenNobodyBackedTheWinner() public {
        address[2] memory winners = [P0, P1];
        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < 2; ++i) {
            _buy(ALICE, i == 1, 2 ether);
            _buy(BOB, i == 1, 1 ether);
            mockEngine.setWinner(BATTLE_KEY, winners[i]);
            assertEq(_claim(ALICE), 2 ether);
            assertEq(_claim(BOB), 1 ether);
            assertEq(address(pm).balance, 0);
            vm.revertToState(snapshot);
        }
    }

    // ----- Reentrancy -----

    function test_reentrantClaimIsPaidOnce() public {
        ReentrantClaimer attacker = new ReentrantClaimer(pm);
        attacker.buySharesOnBehalf{value: 1 ether}(BATTLE_KEY, true);
        _buy(BOB, true, 1 ether); // leaves something to steal
        mockEngine.setWinner(BATTLE_KEY, P0);
        attacker.setup(BATTLE_KEY, true);
        attacker.claim();
        assertEq(address(attacker).balance, 1 ether);
        assertEq(address(pm).balance, 1 ether);
    }

    /// @dev Buying back in from the receive hook is rejected, so the transfer fails and the position is restored.
    function test_reentrantBuyDuringClaimIsRejected() public {
        ReentrantBuyer attacker = new ReentrantBuyer(pm);
        attacker.buySharesOnBehalf{value: 1 ether}(BATTLE_KEY, true);
        mockEngine.setWinner(BATTLE_KEY, P0);
        attacker.setup(BATTLE_KEY, true);
        attacker.claim();
        assertEq(address(attacker).balance, 0, "no payout to a reverting receive");
        _assertShares(address(attacker), 1 ether, 0);
        assertEq(address(pm).balance, 1 ether, "pool intact");
    }

    // ----- Bulk and relayed claims -----

    function test_bulkClaimPaysEachHolderNotTheRelayer() public {
        _buy(ALICE, true, 1 ether);
        _buy(BOB, true, 1 ether);
        _buy(CHARLIE, false, 1 ether);
        mockEngine.setWinner(BATTLE_KEY, P0);
        (uint256 aliceBefore, uint256 bobBefore) = (ALICE.balance, BOB.balance);
        address relayer = address(0x99);
        vm.prank(relayer);
        pm.claimShares(BATTLE_KEY, _two(ALICE, BOB));
        assertEq(ALICE.balance - aliceBefore, 1.5 ether);
        assertEq(BOB.balance - bobBefore, 1.5 ether);
        assertEq(relayer.balance, 0);
        assertEq(address(pm).balance, 0);
    }

    function test_duplicateClaimantIsPaidOnce() public {
        _buy(ALICE, true, 1 ether);
        _buy(BOB, true, 1 ether);
        mockEngine.setWinner(BATTLE_KEY, P0);
        uint256 before = ALICE.balance;
        pm.claimShares(BATTLE_KEY, _two(ALICE, ALICE));
        assertEq(ALICE.balance - before, 1 ether);
        assertEq(address(pm).balance, 1 ether);
    }

    /// @dev A recipient that rejects ETH keeps its position for a retry and doesn't block the claimant after it.
    function test_failedTransferKeepsThePositionAndContinues() public {
        address[2] memory winners = [P0, P1];
        uint256 snapshot = vm.snapshotState();
        for (uint256 i; i < 2; ++i) {
            bool p0Wins = i == 0;
            ToggleReceiver rejecter = new ToggleReceiver(pm);
            rejecter.buy{value: 1 ether}(BATTLE_KEY, p0Wins);
            _buy(ALICE, p0Wins, 1 ether);
            mockEngine.setWinner(BATTLE_KEY, winners[i]);

            uint256 before = ALICE.balance;
            vm.recordLogs();
            pm.claimShares(BATTLE_KEY, _two(address(rejecter), ALICE));
            assertEq(vm.getRecordedLogs().length, 1, "only the paid claim is logged");
            assertEq(ALICE.balance - before, 1 ether);
            _assertShares(address(rejecter), p0Wins ? 1 ether : 0, p0Wins ? 0 : 1 ether);
            assertEq(address(pm).balance, 1 ether);

            rejecter.setAccept(true);
            assertEq(_claim(address(rejecter)), 1 ether, "retry");
            _assertShares(address(rejecter), 0, 0);
            vm.revertToState(snapshot);
        }
    }

    // ----- Events -----

    function test_eventsCarryPostTradeTotalsAndPayout() public {
        (uint256 w0, uint256 w1) = _packWords(true, 1 ether, 1 ether, 0, 1 ether);
        vm.expectEmit(true, true, false, true);
        emit sharesBought(BATTLE_KEY, ALICE, w0, w1);
        _buy(ALICE, true, 1 ether);

        mockEngine.setTurnId(BATTLE_KEY, 10);
        (w0, w1) = _packWords(false, 0.8 ether, 1 ether, 0.8 ether, 2 ether);
        vm.expectEmit(true, true, false, true);
        emit sharesBought(BATTLE_KEY, BOB, w0, w1);
        _buy(BOB, false, 1 ether);

        mockEngine.setWinner(BATTLE_KEY, P0);
        vm.expectEmit(true, true, false, true);
        emit sharesClaimed(BATTLE_KEY, ALICE, 2 ether);
        pm.claimShares(BATTLE_KEY, _one(ALICE));
    }
}
