// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {EncoderLib} from "delegation-framework/src/libraries/EncoderLib.sol";
import {Delegation, Caveat} from "delegation-framework/src/utils/Types.sol";

import {PaymentGate} from "../../src/PaymentGate.sol";
import {F11TestBase} from "./F11TestBase.sol";

/// @notice 지출 증명 기반 충전 시나리오 — docs/design/F1_1_SpendBackedRefill.md 5절 2, 3, 11, 13번.
contract SpendBackedRefillScenarioTest is F11TestBase {
    uint256 constant WINDOWS = 48;

    /// @dev 침해 전 정상 흐름: 충전 1회 → 승인된 지출 250
    function _normalFlow(Delegation memory d_) internal {
        _redeem(keeper, d_, _refillExec());
        _spendDownTo(REFILL - 250e6);
    }

    // ---------- 2. 지출용 계정 키로 직접 빼고 충전 반복 ----------

    function test_02_StolenSpendingKeyStopsWithinBound() public {
        Delegation memory d_ = _backedLoose(0);
        _normalFlow(d_);
        uint256 snap_ = vm.snapshotState();

        bytes memory reason_ = _drainUntilBlocked(d_);

        assertEq(reason_, _ledgerError(0, 2 * REFILL, 250e6));
        assertLt(_mainOut() - _approvedSpent(), LOSS_BOUND);
        assertEq(token.balanceOf(thief), _mainOut() - _approvedSpent(), "loss = outflow not backed by spend");

        // 대조: 같은 횟수만큼 빼내는 대신 승인된 지출로 쓰면 충전이 이어진다
        vm.revertToState(snap_);
        for (uint256 i = 0; i < 5; i++) {
            _spendDownTo(0);
            _redeem(keeper, d_, _refillExec());
        }
        assertEq(_mainOut(), 6 * REFILL);
    }

    // ---------- 3. 48개 시간 창에 걸쳐 반복 + 기존 enforcer 대조군 ----------

    /// @dev 시간당 한도 PERIOD_CAP, 횟수 한도는 넉넉히. enforcer만 다른 두 위임을 같은 조건으로 만든다.
    function _hourly(bool backed_) internal view returns (Delegation memory) {
        Caveat[] memory c_ =
            _backedCaveats(_backedTerms(spending, REFILL, 0, _approvedHashes()), PERIOD_CAP, HOUR, 3_000);
        if (!backed_) c_[1] = Caveat(address(refillThreshold), _refillTerms(spending), hex"");
        return _signRefill(c_, 0);
    }

    function test_03_OutflowDoesNotGrowWithTime() public {
        Delegation memory d_ = _hourly(true);
        _normalFlow(d_);

        _drainUntilBlocked(d_);
        uint256 afterFirst_ = _mainOut();

        for (uint256 i = 1; i < WINDOWS; i++) {
            vm.warp(startDate + i * HOUR);
            assertEq(_drainUntilBlocked(d_), _ledgerError(0, 2 * REFILL, 250e6));
            assertEq(_mainOut(), afterFirst_, "no outflow in later windows");
        }
        assertLt(_mainOut() - _approvedSpent(), LOSS_BOUND);
    }

    function test_03_Control_ThresholdOnlyGrowsWithWindows() public {
        Delegation memory d_ = _hourly(false);
        _normalFlow(d_);

        for (uint256 i = 0; i < WINDOWS; i++) {
            vm.warp(startDate + i * HOUR);
            assertEq(
                _drainUntilBlocked(d_),
                abi.encodeWithSignature("Error(string)", "ERC20PeriodTransferEnforcer:transfer-amount-exceeded")
            );
            assertEq(_mainOut(), (i + 1) * PERIOD_CAP, "full period cap leaks every window");
        }
        assertGt(_mainOut() - _approvedSpent(), LOSS_BOUND);
    }

    // ---------- 11. 침해된 에이전트가 한 거래에 충전과 지출을 섞는다 ----------

    function _mixedBatch(Delegation memory refill_, Delegation memory spend_, bool[7] memory isRefill_)
        internal
        view
        returns (Delegation[] memory ds_, bytes[] memory execs_)
    {
        ds_ = new Delegation[](7);
        execs_ = new bytes[](7);
        for (uint256 i = 0; i < 7; i++) {
            ds_[i] = isRefill_[i] ? refill_ : spend_;
            execs_[i] = isRefill_[i] ? _refillExec() : _transferExec(merchant, SPEND_PER_TX);
        }
    }

    function test_11_BatchedSpendAndRefillStaysWithinCaps() public {
        Delegation memory refill_ = _hourly(true);
        Delegation memory spend_ = _spendDelegation();
        (Delegation[] memory ds_, bytes[] memory execs_) =
            _mixedBatch(refill_, spend_, [true, false, false, true, false, false, false]);

        _redeemBatch(agent, ds_, execs_);
        assertEq(_mainOut(), PERIOD_CAP);
        assertEq(token.balanceOf(merchant), 5 * SPEND_PER_TX);

        // 같은 시간 창에서는 충전이 더 열리지 않고, 지출 누계가 있으므로 막는 것은 시간당 한도다
        vm.expectRevert(bytes("ERC20PeriodTransferEnforcer:transfer-amount-exceeded"));
        _redeem(agent, refill_, _refillExec());
        assertEq(_mainOut(), PERIOD_CAP);
    }

    function test_11_BatchedSpendAndRefillStaysWithinSpendDelegation() public {
        // 지출 위임의 기간 한도를 4건으로 줄인다. 대조(위 테스트)에서 통과한 배치의 5번째 지출이 막힌다
        Caveat[] memory c_ = _spendCaveats(true);
        c_[2].terms = abi.encodePacked(address(token), 4 * SPEND_PER_TX, PERIOD, startDate);
        Delegation memory spend_ = _signSpend(spendingPk, spending, agent, c_);
        bytes32[] memory hashes_ =
            _sorted(EncoderLib._getDelegationHash(spend_), EncoderLib._getDelegationHash(_gateDelegation()));
        Delegation memory refill_ =
            _signRefill(_backedCaveats(_backedTerms(spending, REFILL, 0, hashes_), PERIOD_CAP, HOUR, 3_000), 0);

        (Delegation[] memory ds_, bytes[] memory execs_) =
            _mixedBatch(refill_, spend_, [true, false, false, true, false, false, false]);
        vm.expectRevert(bytes("ERC20PeriodTransferEnforcer:transfer-amount-exceeded"));
        _redeemBatch(agent, ds_, execs_);
        assertEq(_mainOut(), 0, "whole batch rolls back");
    }

    // ---------- 13. 지출용 계정이 결제 게이트를 직접 호출 (남는 위험) ----------

    function test_13_SpendingAccountCallsGate_FundsOnlyReachShop() public {
        Delegation memory d_ = _backedLoose(0);
        _redeem(keeper, d_, _refillExec());

        // 대조: 바인딩되지 않은 공격자 주소는 같은 위임으로 게이트를 부를 수 없다
        bytes memory ctx_ = _context(_gateDelegation());
        vm.expectRevert(abi.encodeWithSelector(PaymentGate.CallerNotBound.selector, thief, main));
        vm.prank(thief);
        payGate.payDelegated(ctx_, address(token), GATE_PER_TX, "direct");

        _payViaGate(spending, GATE_PER_TX, "direct-1");
        _payViaGate(spending, GATE_PER_TX, "direct-2");
        assertEq(token.balanceOf(shop), 2 * GATE_PER_TX, "funds reach the fixed destination");
        assertEq(token.balanceOf(thief), 0);

        // 이 지출은 승인된 지출로 적히므로 충전이 다시 열린다 — 문서에 적은 남는 위험
        _redeem(keeper, d_, _refillExec());
        assertEq(_approvedSpent(), 2 * GATE_PER_TX);
        assertEq(_mainOut(), token.balanceOf(shop) + token.balanceOf(spending), "every unit is at the shop or on hand");
        assertEq(token.balanceOf(thief), 0);
    }
}
