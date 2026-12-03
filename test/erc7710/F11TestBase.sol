// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {IDelegationManager} from "delegation-framework/src/interfaces/IDelegationManager.sol";
import {AllowedTargetsEnforcer} from "delegation-framework/src/enforcers/AllowedTargetsEnforcer.sol";
import {AllowedMethodsEnforcer} from "delegation-framework/src/enforcers/AllowedMethodsEnforcer.sol";
import {EncoderLib} from "delegation-framework/src/libraries/EncoderLib.sol";
import {Delegation, Caveat, ModeCode} from "delegation-framework/src/utils/Types.sol";
import {ModeLib} from "@erc7579/lib/ModeLib.sol";

import {PaymentGate} from "../../src/PaymentGate.sol";
import {IVerifiedGate} from "../../src/interfaces/IVerifiedGate.sol";
import {SpendBackedRefillEnforcer} from "../../src/enforcers/SpendBackedRefillEnforcer.sol";
import {F1TestBase} from "./F1TestBase.sol";

/// @notice F1-1 테스트 공통 셋업 — F1 계정 셋에 결제 게이트와 `SpendBackedRefillEnforcer`를 더한다.
///
/// @dev 지출·게이트 위임의 caveat 묶음은 기존 그대로이고, 충전 위임만 새 enforcer를 쓴다.
///      설계: docs/design/F1_1_SpendBackedRefill.md
///
///      F1 테스트의 `_setSpendingBalance`는 지출용 계정 키로 직접 송금한다. 새 enforcer에서는 그것이
///      곧 공격 경로라, 정상 지출로 잔액을 낮출 때는 `_spendDownTo`(에이전트의 승인된 지출)를 쓴다.
abstract contract F11TestBase is F1TestBase {
    SpendBackedRefillEnforcer spendBacked;
    PaymentGate payGate;
    AllowedTargetsEnforcer allowedTargets;
    AllowedMethodsEnforcer allowedMethods;

    /// @dev 결제 게이트의 고정 수신처
    address shop = makeAddr("shop");
    /// @dev 지출용 계정의 키를 훔친 쪽이 돈을 빼내는 주소
    address thief = makeAddr("thief");

    uint256 constant HOUR = 1 hours;
    /// @dev 메인 유출 − 승인 지출은 항상 이 값 미만이어야 한다
    uint256 constant LOSS_BOUND = THRESHOLD + REFILL;

    uint256 constant GATE_PER_TX = 200e6;
    uint256 constant GATE_HOURLY = 2_000e6;
    uint256 constant GATE_TOTAL = 50_000e6;

    function setUp() public virtual override {
        super.setUp();
        spendBacked = new SpendBackedRefillEnforcer();
        allowedTargets = new AllowedTargetsEnforcer();
        allowedMethods = new AllowedMethodsEnforcer();
        payGate =
            new PaymentGate(IVerifiedGate(address(gate)), registry, address(delegationManager), shop, address(this));
        payGate.setTokenAllowed(address(token), true);
    }

    // ---------- 게이트 위임 (PaymentGate.t.sol 과 같은 묶음) ----------

    /// @dev ① 만료 ② 대상 토큰 ③ transfer만 ④ 건당 ⑤ 기간(1시간) ⑥ 총액
    function _gateCaveats() internal view returns (Caveat[] memory c_) {
        c_ = new Caveat[](6);
        c_[0] = Caveat(address(timestamps), abi.encodePacked(uint128(0), uint128(expiry)), hex"");
        c_[1] = Caveat(address(allowedTargets), abi.encodePacked(address(token)), hex"");
        c_[2] = Caveat(address(allowedMethods), abi.encodePacked(token.transfer.selector), hex"");
        c_[3] = Caveat(address(perTxCap), abi.encodePacked(address(token), GATE_PER_TX), hex"");
        c_[4] = Caveat(address(periodCap), abi.encodePacked(address(token), GATE_HOURLY, HOUR, startDate), hex"");
        c_[5] = Caveat(address(totalBudget), abi.encodePacked(address(token), GATE_TOTAL), hex"");
    }

    function _gateDelegation() internal view returns (Delegation memory) {
        return _signSpend(spendingPk, spending, address(payGate), _gateCaveats());
    }

    function _payViaGate(address caller_, uint256 amount_, bytes32 ref_) internal {
        bytes memory ctx_ = _context(_gateDelegation());
        vm.prank(caller_);
        payGate.payDelegated(ctx_, address(token), amount_, ref_);
    }

    // ---------- 충전 위임 ----------

    /// @dev 소유자가 승인한 위임 = 기본 지출 위임 + 기본 게이트 위임
    function _approvedHashes() internal view returns (bytes32[] memory) {
        return
            _sorted(EncoderLib._getDelegationHash(_spendDelegation()), EncoderLib._getDelegationHash(_gateDelegation()));
    }

    function _sorted(bytes32 a_, bytes32 b_) internal pure returns (bytes32[] memory hashes_) {
        hashes_ = new bytes32[](2);
        (hashes_[0], hashes_[1]) = a_ < b_ ? (a_, b_) : (b_, a_);
    }

    function _backedTerms(address spender_, uint256 refillAmount_, uint256 initialFloat_, bytes32[] memory hashes_)
        internal
        view
        returns (bytes memory)
    {
        return abi.encode(
            address(gate),
            address(registry),
            address(token),
            spender_,
            THRESHOLD,
            refillAmount_,
            address(totalBudget),
            initialFloat_,
            hashes_
        );
    }

    /// @dev ① 만료 ② SpendBackedRefill ③ 기간 한도 ④ 총 횟수
    function _backedCaveats(bytes memory terms_, uint256 periodCap_, uint256 period_, uint256 maxRefills_)
        internal
        view
        returns (Caveat[] memory c_)
    {
        c_ = _refillCaveats(spending, periodCap_, maxRefills_);
        c_[1] = Caveat(address(spendBacked), terms_, hex"");
        c_[2].terms = abi.encodePacked(address(token), periodCap_, period_, startDate);
    }

    /// @dev terms만 바꾼 충전 위임. 한도는 F1 기본값(하루 PERIOD_CAP, 총 MAX_REFILLS회)
    function _backedWithTerms(bytes memory terms_) internal view returns (Delegation memory) {
        return _signRefill(_backedCaveats(terms_, PERIOD_CAP, PERIOD, MAX_REFILLS), 0);
    }

    /// @dev 기본 충전 위임: 빈 계정(F0 = 0)에 발급, 지출·게이트 위임 승인
    function _backedDelegation() internal view returns (Delegation memory) {
        return _backedWithTerms(_backedTerms(spending, REFILL, 0, _approvedHashes()));
    }

    /// @dev 기간·횟수 한도에 먼저 닿지 않게 풀어 둔 충전 위임 — 장부 조건만 보고 싶을 때
    function _backedLoose(uint256 initialFloat_) internal view returns (Delegation memory) {
        return _signRefill(
            _backedCaveats(_backedTerms(spending, REFILL, initialFloat_, _approvedHashes()), FUNDING, PERIOD, 3_000), 0
        );
    }

    // ---------- 장부 ----------

    function _refilled(Delegation memory d_) internal view returns (uint256) {
        return spendBacked.refilledMap(address(delegationManager), EncoderLib._getDelegationHash(d_));
    }

    /// @dev 승인된 두 위임의 지출 누계 합
    function _approvedSpent() internal view returns (uint256 spent_) {
        bytes32[] memory hashes_ = _approvedHashes();
        for (uint256 i = 0; i < hashes_.length; i++) {
            spent_ += totalBudget.spentMap(address(delegationManager), hashes_[i]);
        }
    }

    function _mainOut() internal view returns (uint256) {
        return FUNDING - token.balanceOf(main);
    }

    function _ledgerError(uint256 initialFloat_, uint256 refilled_, uint256 spent_)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodeWithSelector(
            SpendBackedRefillEnforcer.LedgerFloatNotBelowThreshold.selector, initialFloat_, refilled_, spent_, THRESHOLD
        );
    }

    // ---------- 행동 ----------

    /// @dev 에이전트가 승인된 지출 위임으로 가맹점에 지출해 잔액을 `target_`까지 낮춘다
    function _spendDownTo(uint256 target_) internal {
        Delegation memory d_ = _spendDelegation();
        uint256 left_ = token.balanceOf(spending) - target_;
        while (left_ > 0) {
            uint256 amount_ = left_ > SPEND_PER_TX ? SPEND_PER_TX : left_;
            _redeem(agent, d_, _transferExec(merchant, amount_));
            left_ -= amount_;
        }
    }

    /// @dev 지출용 계정의 키를 가진 쪽이 잔액 전부를 직접 빼낸다 (위임을 거치지 않음)
    function _drain() internal {
        uint256 balance_ = token.balanceOf(spending);
        vm.prank(spending);
        assertTrue(token.transfer(thief, balance_));
    }

    /// @dev 되돌려도 테스트가 끊기지 않는 충전 시도. 실패하면 revert 데이터를 돌려준다.
    function _tryRefill(Delegation memory d_) internal returns (bool ok_, bytes memory ret_) {
        bytes[] memory contexts_ = new bytes[](1);
        contexts_[0] = _context(d_);
        ModeCode[] memory modes_ = new ModeCode[](1);
        modes_[0] = ModeLib.encodeSimpleSingle();
        bytes[] memory execs_ = new bytes[](1);
        execs_[0] = _refillExec();
        vm.prank(keeper);
        (ok_, ret_) = address(delegationManager)
            .call(abi.encodeCall(IDelegationManager.redeemDelegations, (contexts_, modes_, execs_)));
    }

    /// @dev 빼내고 충전하기를 충전이 막힐 때까지 반복한다. 마지막에 막힌 사유를 돌려준다.
    function _drainUntilBlocked(Delegation memory d_) internal returns (bytes memory reason_) {
        bool ok_ = true;
        for (uint256 i = 0; ok_; i++) {
            assertLt(i, 100, "refill never stops");
            _drain();
            (ok_, reason_) = _tryRefill(d_);
        }
    }

    function _context(Delegation memory d_) internal pure returns (bytes memory) {
        Delegation[] memory ds_ = new Delegation[](1);
        ds_[0] = d_;
        return abi.encode(ds_);
    }
}
