// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {console} from "forge-std/console.sol";
import {ExecutionLib} from "@erc7579/lib/ExecutionLib.sol";
import {ModeLib} from "@erc7579/lib/ModeLib.sol";
import {IDelegationManager} from "delegation-framework/src/interfaces/IDelegationManager.sol";
import {EncoderLib} from "delegation-framework/src/libraries/EncoderLib.sol";
import {Delegation, Caveat} from "delegation-framework/src/utils/Types.sol";

import {SpendBackedRefillEnforcer} from "../../src/enforcers/SpendBackedRefillEnforcer.sol";
import {F11TestBase} from "./F11TestBase.sol";

/// @notice `SpendBackedRefillEnforcer` 단위 — docs/design/F1_1_SpendBackedRefill.md 5절 1, 4~10, 12, 15번.
///
/// @dev 막히는 케이스는 "조건이 맞으면 통과"하는 대조 케이스와 쌍으로 둔다.
contract SpendBackedRefillTest is F11TestBase {
    event Refilled(
        address indexed delegationManager,
        bytes32 indexed delegationHash,
        address indexed spender,
        uint256 refilled,
        uint256 spent
    );

    // ---------- 1. 잔액이 기준 미만이고 장부 여유가 있으면 충전된다 ----------

    function test_01_RefillRecordsLedger() public {
        Delegation memory d_ = _backedDelegation();
        assertEq(_refilled(d_), 0);

        vm.expectEmit(true, true, true, true, address(spendBacked));
        emit Refilled(address(delegationManager), EncoderLib._getDelegationHash(d_), spending, REFILL, 0);
        _redeem(keeper, d_, _refillExec());

        assertEq(_refilled(d_), REFILL);
        assertEq(token.balanceOf(spending), REFILL);
        assertEq(_mainOut(), REFILL);
    }

    // ---------- 4. 지출 위임으로 지출하면 그만큼 다시 열린다 ----------

    function test_04_SpendReopensRefill() public {
        Delegation memory d_ = _backedDelegation();
        _redeem(keeper, d_, _refillExec());

        // F0 + Q = 500, S + T = 500 → 같으면 막힌다. 실제 잔액은 직접 인출로 낮춰 잔액 조건을 지나간다
        _spendDownTo(REFILL - 200e6);
        vm.prank(spending);
        assertTrue(token.transfer(thief, 1));
        vm.expectRevert(_ledgerError(0, REFILL, 200e6));
        _redeem(keeper, d_, _refillExec());

        // 승인된 지출이 1 단위 늘면 열린다
        _redeem(agent, _spendDelegation(), _transferExec(merchant, 1));
        _redeem(keeper, d_, _refillExec());
        assertEq(_refilled(d_), 2 * REFILL);
    }

    // ---------- 5. 게이트 위임으로 결제하면 그만큼 다시 열린다 ----------

    function test_05_GatePaymentReopensRefill() public {
        Delegation memory d_ = _backedDelegation();
        _redeem(keeper, d_, _refillExec());

        _payViaGate(agent, 200e6, "order-1");
        vm.prank(spending);
        assertTrue(token.transfer(thief, 1));
        vm.expectRevert(_ledgerError(0, REFILL, 200e6));
        _redeem(keeper, d_, _refillExec());

        _payViaGate(agent, 1, "order-2");
        _redeem(keeper, d_, _refillExec());
        assertEq(token.balanceOf(shop), 200e6 + 1);
        assertEq(_refilled(d_), 2 * REFILL);
    }

    // ---------- 6. 지출용 계정 키로 새로 만든 위임은 누계에 들어가지 않는다 ----------

    function test_06_ForgedDelegationGivesNoAllowance() public {
        Delegation memory d_ = _backedDelegation();
        _redeem(keeper, d_, _refillExec());

        uint256 snap_ = vm.snapshotState();

        // 훔친 키로 누적 총액 caveat까지 넣은 새 위임을 만들어 전액을 빼낸다
        Caveat[] memory c_ = new Caveat[](1);
        c_[0] = Caveat(address(totalBudget), abi.encodePacked(address(token), SPEND_TOTAL), hex"");
        Delegation memory forged_ = _signSpend(spendingPk, spending, thief, c_);
        _redeem(thief, forged_, _transferExec(thief, REFILL));

        assertEq(
            totalBudget.spentMap(address(delegationManager), EncoderLib._getDelegationHash(forged_)),
            REFILL,
            "forged delegation has its own ledger entry"
        );
        assertEq(_approvedSpent(), 0);
        vm.expectRevert(_ledgerError(0, REFILL, 0));
        _redeem(keeper, d_, _refillExec());

        // 대조: 같은 금액이 승인된 위임으로 나갔으면 열린다
        vm.revertToState(snap_);
        _spendDownTo(0);
        _redeem(keeper, d_, _refillExec());
        assertEq(_refilled(d_), 2 * REFILL);
    }

    // ---------- 7. terms 형식 ----------

    function _hashes(uint256 n_) internal pure returns (bytes32[] memory h_) {
        h_ = new bytes32[](n_);
        for (uint256 i = 0; i < n_; i++) {
            h_[i] = bytes32(i + 1);
        }
    }

    function _expectTermsRevert(bytes memory terms_, uint256 amount_, bytes memory err_) internal {
        Delegation memory bad_ = _backedWithTerms(terms_);
        vm.expectRevert(err_);
        _redeem(keeper, bad_, _transferExec(spending, amount_));
    }

    function test_07_TermsHashCount() public {
        _expectTermsRevert(
            _backedTerms(spending, REFILL, 0, _hashes(0)),
            REFILL,
            abi.encodeWithSelector(SpendBackedRefillEnforcer.NoSpendDelegations.selector)
        );
        _expectTermsRevert(
            _backedTerms(spending, REFILL, 0, _hashes(9)),
            REFILL,
            abi.encodeWithSelector(SpendBackedRefillEnforcer.TooManySpendDelegations.selector, 9)
        );

        // 대조: 경계값 1개와 8개는 통과
        uint256 snap_ = vm.snapshotState();
        _redeem(keeper, _backedWithTerms(_backedTerms(spending, REFILL, 0, _hashes(1))), _refillExec());
        vm.revertToState(snap_);
        _redeem(keeper, _backedWithTerms(_backedTerms(spending, REFILL, 0, _hashes(8))), _refillExec());
        assertEq(token.balanceOf(spending), REFILL);
    }

    function test_07_TermsHashOrder() public {
        bytes memory err_ = abi.encodeWithSelector(SpendBackedRefillEnforcer.SpendHashesNotSorted.selector);

        bytes32[] memory duplicate_ = _hashes(3);
        duplicate_[2] = duplicate_[1];
        _expectTermsRevert(_backedTerms(spending, REFILL, 0, duplicate_), REFILL, err_);

        bytes32[] memory descending_ = _hashes(2);
        (descending_[0], descending_[1]) = (descending_[1], descending_[0]);
        _expectTermsRevert(_backedTerms(spending, REFILL, 0, descending_), REFILL, err_);

        // 대조: 오름차순이면 통과
        _redeem(keeper, _backedWithTerms(_backedTerms(spending, REFILL, 0, _hashes(3))), _refillExec());
        assertEq(token.balanceOf(spending), REFILL);
    }

    function test_07_TermsLength() public {
        bytes memory good_ = _backedTerms(spending, REFILL, 0, _hashes(2));
        assertEq(good_.length, 384);

        // 기존 enforcer의 192바이트 terms
        _expectTermsRevert(_refillTerms(spending), REFILL, _lengthError(192));
        // 뒤에 붙은 여분 (워드 단위 / 1바이트)
        _expectTermsRevert(bytes.concat(good_, bytes32(uint256(3))), REFILL, _lengthError(416));
        _expectTermsRevert(bytes.concat(good_, hex"00"), REFILL, _lengthError(385));

        // 배열 오프셋이 표준 위치가 아님
        bytes memory badOffset_ = _backedTerms(spending, REFILL, 0, _hashes(2));
        assembly {
            mstore(add(badOffset_, 288), 320)
        }
        _expectTermsRevert(badOffset_, REFILL, _lengthError(384));

        // 대조
        _redeem(keeper, _backedWithTerms(good_), _refillExec());
        assertEq(token.balanceOf(spending), REFILL);
    }

    function _lengthError(uint256 length_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(SpendBackedRefillEnforcer.InvalidTermsLength.selector, length_);
    }

    function test_07_TermsZeroRefillAmount() public {
        _expectTermsRevert(
            _backedTerms(spending, 0, 0, _approvedHashes()),
            0,
            abi.encodeWithSelector(SpendBackedRefillEnforcer.ZeroRefillAmount.selector)
        );

        _redeem(keeper, _backedDelegation(), _refillExec());
        assertEq(token.balanceOf(spending), REFILL);
    }

    /// @dev `packages/delegation`의 `spendBackedRefillTerms` 출력과 같은 바이트열을 온체인에서 디코딩한다.
    ///      같은 상수를 packages/delegation/test/f11.test.ts 가 인코더 출력과 비교한다.
    function test_07_TermsMatchPackageEncoder() public view {
        bytes memory terms_ = hex"000000000000000000000000d13ae574e53f2d14f71411383cceec9c16529fc3"
            hex"0000000000000000000000006ef7f805fbcaa49cbfc11c861e2ec051549433c7"
            hex"0000000000000000000000001e743c166faeeee5b840a471a6760535ae4076b0"
            hex"0000000000000000000000001111111111111111111111111111111111111111"
            hex"0000000000000000000000000000000000000000000000000000000001c9c380"
            hex"0000000000000000000000000000000000000000000000000000000002625a00"
            hex"0000000000000000000000004cc2931c6db25aaaa6360b802b7987f2a39ef559"
            hex"0000000000000000000000000000000000000000000000000000000000bebc20"
            hex"0000000000000000000000000000000000000000000000000000000000000120"
            hex"0000000000000000000000000000000000000000000000000000000000000002"
            hex"1111111111111111111111111111111111111111111111111111111111111111"
            hex"2222222222222222222222222222222222222222222222222222222222222222";
        SpendBackedRefillEnforcer.Terms memory t_ = spendBacked.getTermsInfo(terms_);

        assertEq(address(t_.gate), 0xD13aE574E53F2D14F71411383CcEeC9c16529fc3);
        assertEq(address(t_.registry), 0x6ef7F805fBCaA49cbfc11C861E2EC051549433C7);
        assertEq(t_.token, 0x1E743C166FaeeEe5b840A471a6760535AE4076B0);
        assertEq(t_.spender, 0x1111111111111111111111111111111111111111);
        assertEq(t_.threshold, 30e6);
        assertEq(t_.refillAmount, 40e6);
        assertEq(t_.spendLedger, 0x4cC2931c6dB25aAaA6360b802b7987f2A39eF559);
        assertEq(t_.initialFloat, 12_500_000);
        assertEq(t_.spendHashes.length, 2);
        assertEq(uint256(t_.spendHashes[0]), 0x1111111111111111111111111111111111111111111111111111111111111111);
        assertEq(uint256(t_.spendHashes[1]), 0x2222222222222222222222222222222222222222222222222222222222222222);
    }

    // ---------- 8. 잔액이 있는 계정에 발급 ----------

    function test_08_InitialFloatGivesNoFreeAllowance() public {
        uint256 float_ = 400e6; // 기준 이상
        token.mint(spending, float_);
        uint256 snap_ = vm.snapshotState();

        // 직접 빼면 잔액은 0이지만 승인된 지출이 없으므로 한 번도 충전되지 않는다
        Delegation memory d_ = _backedLoose(float_);
        _drain();
        vm.expectRevert(_ledgerError(float_, 0, 0));
        _redeem(keeper, d_, _refillExec());

        // 대조 1: 같은 금액이 승인된 지출로 나갔으면 충전된다
        vm.revertToState(snap_);
        _spendDownTo(0);
        _redeem(keeper, d_, _refillExec());
        assertEq(_mainOut(), REFILL);

        // 대조 2: 발급 시 잔액을 0으로 적었으면 직접 빼도 공짜로 한 번 충전된다 — F0가 막는 것이 이것
        vm.revertToState(snap_);
        _drain();
        _redeem(keeper, _backedLoose(0), _refillExec());
        assertEq(_mainOut(), REFILL);
    }

    function test_08_InitialFloatBelowThresholdStopsWithinBound() public {
        uint256 float_ = 250e6; // 기준 미만
        token.mint(spending, float_);
        Delegation memory d_ = _backedLoose(float_);

        bytes memory reason_ = _drainUntilBlocked(d_);

        assertEq(reason_, _ledgerError(float_, REFILL, 0));
        // 공격자가 가져간 전부(원래 있던 잔액 포함)가 T + R 미만
        assertEq(token.balanceOf(thief), float_ + REFILL);
        assertLt(token.balanceOf(thief), LOSS_BOUND);
    }

    /// @dev 지출 누계가 쌓인 위임을 그대로 두고 충전 위임만 다시 발급한 뒤, 키를 훔친 쪽이 가져가는 금액
    function _stolenAfterReissue(bool addPriorSpent_) internal returns (uint256) {
        Delegation memory old_ = _backedLoose(0);
        for (uint256 i = 0; i < 4; i++) {
            _redeem(keeper, old_, _refillExec());
            _spendDownTo(200e6);
        }
        vm.prank(main);
        delegationManager.disableDelegation(old_);

        uint256 float_ = token.balanceOf(spending) + (addPriorSpent_ ? _approvedSpent() : 0);
        bytes memory terms_ = _backedTerms(spending, REFILL, float_, _approvedHashes());
        _drainUntilBlocked(_signRefill(_backedCaveats(terms_, FUNDING, PERIOD, 3_000), 1));
        return token.balanceOf(thief);
    }

    function test_08_ReissueMustCountPriorSpend() public {
        uint256 snap_ = vm.snapshotState();
        assertLt(_stolenAfterReissue(true), LOSS_BOUND);

        // 대조: 잔액만 넣으면 지난 지출만큼 여유가 생겨 상한을 넘는다
        vm.revertToState(snap_);
        assertGt(_stolenAfterReissue(false), LOSS_BOUND);
    }

    /// @dev 승인되지 않은 지출(주인의 직접 회수 포함)이 기준만큼 쌓이면 충전이 멈추고, 재발급하면 풀린다
    function test_08_UnapprovedOutflowStopsRefillUntilReissue() public {
        Delegation memory d_ = _backedLoose(0);
        _redeem(keeper, d_, _refillExec());
        vm.prank(spending);
        assertTrue(token.transfer(main, THRESHOLD));
        _spendDownTo(0);
        vm.expectRevert(_ledgerError(0, REFILL, REFILL - THRESHOLD));
        _redeem(keeper, d_, _refillExec());

        bytes memory terms_ = _backedTerms(spending, REFILL, _approvedSpent(), _approvedHashes());
        _assertRefills(_signRefill(_backedCaveats(terms_, FUNDING, PERIOD, 3_000), 1));
    }

    // ---------- 9. 낯선 주소가 훅을 직접 호출 ----------

    function test_09_DirectHookCallDoesNotTouchManagerLedger() public {
        Delegation memory d_ = _backedDelegation();
        bytes32 hash_ = EncoderLib._getDelegationHash(d_);
        bytes32 spendHash_ = EncoderLib._getDelegationHash(_spendDelegation());

        vm.startPrank(stranger);
        // 충전 누계를 미리 올려 충전을 막으려는 시도
        spendBacked.beforeHook(
            d_.caveats[1].terms, hex"", ModeLib.encodeSimpleSingle(), _refillExec(), hash_, main, stranger
        );
        // 지출 누계를 올려 충전 여유를 만들려는 시도
        totalBudget.beforeHook(
            abi.encodePacked(address(token), SPEND_TOTAL),
            hex"",
            ModeLib.encodeSimpleSingle(),
            _transferExec(merchant, SPEND_TOTAL),
            spendHash_,
            spending,
            stranger
        );
        vm.stopPrank();

        assertEq(spendBacked.refilledMap(stranger, hash_), REFILL, "written under the caller's own key");
        assertEq(_refilled(d_), 0);
        assertEq(_approvedSpent(), 0);

        // 진짜 경로는 영향을 받지 않는다: 첫 충전은 통과, 직접 빼면 막힘
        _redeem(keeper, d_, _refillExec());
        assertEq(_refilled(d_), REFILL);
        _drain();
        vm.expectRevert(_ledgerError(0, REFILL, 0));
        _redeem(keeper, d_, _refillExec());
    }

    // ---------- 10. F1 충전 검사 전부 (Refill.t.sol 의 경우들) ----------

    function _balanceError(uint256 balance_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(SpendBackedRefillEnforcer.BalanceNotBelowThreshold.selector, balance_, THRESHOLD);
    }

    function _assertRefills(Delegation memory d_) internal {
        uint256 before_ = token.balanceOf(spending);
        _redeem(keeper, d_, _refillExec());
        assertEq(token.balanceOf(spending), before_ + REFILL);
    }

    function test_10_RefillWhenOneBelowThreshold() public {
        token.mint(spending, THRESHOLD - 1);
        _assertRefills(_backedLoose(THRESHOLD - 1));
    }

    function test_10_RevertWhen_BalanceAtOrAboveThreshold() public {
        Delegation memory d_ = _backedDelegation();
        token.mint(spending, THRESHOLD);
        vm.expectRevert(_balanceError(THRESHOLD));
        _redeem(keeper, d_, _refillExec());

        token.mint(spending, 1);
        vm.expectRevert(_balanceError(THRESHOLD + 1));
        _redeem(keeper, d_, _refillExec());

        _spendDownTo(THRESHOLD - 1);
        _assertRefills(d_);
    }

    function test_10_RevertWhen_RecipientIsNotSpender() public {
        Delegation memory d_ = _backedDelegation();
        vm.expectRevert(abi.encodeWithSelector(SpendBackedRefillEnforcer.InvalidRecipient.selector, stranger, spending));
        _redeem(keeper, d_, _transferExec(stranger, REFILL));

        _assertRefills(d_);
        assertEq(token.balanceOf(stranger), 0);
    }

    function test_10_RevertWhen_SpenderNotBound() public {
        address unbound_ = makeAddr("unbound");
        _etch7702(unbound_);
        Delegation memory d_ = _backedWithTerms(_backedTerms(unbound_, REFILL, 0, _approvedHashes()));

        vm.expectRevert(abi.encodeWithSelector(SpendBackedRefillEnforcer.SpenderNotBound.selector, unbound_, main));
        _redeem(keeper, d_, _transferExec(unbound_, REFILL));

        _bind(main, unbound_);
        _redeem(keeper, d_, _transferExec(unbound_, REFILL));
        assertEq(token.balanceOf(unbound_), REFILL);
    }

    function test_10_RevertWhen_SpenderBoundToAnotherOwner() public {
        address otherOwner_ = makeAddr("otherOwner");
        address others_ = makeAddr("othersSpending");
        gate.setVerified(otherOwner_, true);
        _bind(otherOwner_, others_);
        Delegation memory d_ = _backedWithTerms(_backedTerms(others_, REFILL, 0, _approvedHashes()));

        vm.expectRevert(abi.encodeWithSelector(SpendBackedRefillEnforcer.SpenderNotBound.selector, others_, main));
        _redeem(keeper, d_, _transferExec(others_, REFILL));

        vm.prank(otherOwner_);
        registry.revokeBinding(others_);
        _bind(main, others_);
        _redeem(keeper, d_, _transferExec(others_, REFILL));
        assertEq(token.balanceOf(others_), REFILL);
    }

    function test_10_RevertWhen_OwnerStampRevoked() public {
        Delegation memory d_ = _backedDelegation();
        gate.setVerified(main, false);
        vm.expectRevert(abi.encodeWithSelector(SpendBackedRefillEnforcer.OwnerNotVerified.selector, main));
        _redeem(keeper, d_, _refillExec());

        gate.setVerified(main, true);
        _assertRefills(d_);
    }

    function test_10_RevertWhen_DustRefill() public {
        Delegation memory d_ = _backedDelegation();
        vm.expectRevert(abi.encodeWithSelector(SpendBackedRefillEnforcer.InvalidRefillAmount.selector, 1, REFILL));
        _redeem(stranger, d_, _transferExec(spending, 1));
        vm.expectRevert(
            abi.encodeWithSelector(SpendBackedRefillEnforcer.InvalidRefillAmount.selector, REFILL - 1, REFILL)
        );
        _redeem(stranger, d_, _transferExec(spending, REFILL - 1));

        // 막힌 시도는 횟수도 충전 누계도 쓰지 않았다
        _assertRefills(d_);
        assertEq(limitedCalls.callCounts(address(delegationManager), EncoderLib._getDelegationHash(d_)), 1);
        assertEq(_refilled(d_), REFILL);
    }

    /// @dev 잘못된 실행 형태는 막히고, 같은 위임으로 정상 충전은 통과한다
    function _expectExecRevert(address target_, uint256 value_, bytes memory callData_, bytes memory err_) internal {
        Delegation memory d_ = _backedDelegation();
        vm.expectRevert(err_);
        _redeem(keeper, d_, ExecutionLib.encodeSingle(target_, value_, callData_));
        _assertRefills(d_);
    }

    function test_10_RevertWhen_OtherTokenMoved() public {
        _expectExecRevert(
            address(otherToken),
            0,
            abi.encodeWithSelector(token.transfer.selector, spending, REFILL),
            abi.encodeWithSelector(
                SpendBackedRefillEnforcer.InvalidContract.selector, address(otherToken), address(token)
            )
        );
    }

    function test_10_RevertWhen_NonZeroValue() public {
        vm.deal(main, 1 ether);
        _expectExecRevert(
            address(token),
            1,
            abi.encodeWithSelector(token.transfer.selector, spending, REFILL),
            abi.encodeWithSelector(SpendBackedRefillEnforcer.InvalidValue.selector, 1)
        );
    }

    function test_10_RevertWhen_NotTransfer() public {
        _expectExecRevert(
            address(token),
            0,
            abi.encodeWithSelector(token.approve.selector, spending, REFILL),
            abi.encodeWithSelector(SpendBackedRefillEnforcer.InvalidMethod.selector, token.approve.selector)
        );
    }

    function test_10_RevertWhen_InvalidExecutionLength() public {
        _expectExecRevert(
            address(token),
            0,
            abi.encodeWithSelector(token.transfer.selector, spending, REFILL, 0),
            abi.encodeWithSelector(SpendBackedRefillEnforcer.InvalidExecutionLength.selector, 100)
        );
    }

    /// @dev 코드 없는 주소는 빈 반환으로 "성공"한다. 0으로 읽지 않고 막는다 (토큰과 장부 모두)
    function test_10_RevertWhen_QueryFails() public {
        address noCode_ = makeAddr("noCode");
        bytes32[] memory h_ = _approvedHashes();

        Delegation memory badToken_ = _backedWithTerms(
            abi.encode(gate, registry, noCode_, spending, THRESHOLD, REFILL, totalBudget, uint256(0), h_)
        );
        bytes memory exec_ =
            ExecutionLib.encodeSingle(noCode_, 0, abi.encodeWithSelector(token.transfer.selector, spending, REFILL));
        vm.expectRevert(
            abi.encodeWithSelector(SpendBackedRefillEnforcer.BalanceQueryFailed.selector, noCode_, spending)
        );
        _redeem(keeper, badToken_, exec_);

        Delegation memory badLedger_ =
            _backedWithTerms(abi.encode(gate, registry, token, spending, THRESHOLD, REFILL, noCode_, uint256(0), h_));
        vm.expectRevert(abi.encodeWithSelector(SpendBackedRefillEnforcer.LedgerQueryFailed.selector, noCode_));
        _redeem(keeper, badLedger_, _refillExec());

        // spentMap이 없는 컨트랙트 (호출 실패)
        Delegation memory wrongLedger_ =
            _backedWithTerms(abi.encode(gate, registry, token, spending, THRESHOLD, REFILL, token, uint256(0), h_));
        vm.expectRevert(abi.encodeWithSelector(SpendBackedRefillEnforcer.LedgerQueryFailed.selector, address(token)));
        _redeem(keeper, wrongLedger_, _refillExec());

        _assertRefills(_backedDelegation());
    }

    function test_10_RevertWhen_PeriodCapReached_ReopensNextPeriod() public {
        Delegation memory d_ = _backedDelegation();
        // PERIOD_CAP = 2 × REFILL
        _redeem(keeper, d_, _refillExec());
        _spendDownTo(0);
        _redeem(keeper, d_, _refillExec());
        _spendDownTo(0);

        vm.expectRevert(bytes("ERC20PeriodTransferEnforcer:transfer-amount-exceeded"));
        _redeem(keeper, d_, _refillExec());
        assertEq(_mainOut(), PERIOD_CAP);
        assertEq(_refilled(d_), PERIOD_CAP, "blocked refill leaves no ledger entry");

        vm.warp(startDate + PERIOD);
        _assertRefills(d_);
    }

    function test_10_RevertWhen_TotalRefillsExhausted() public {
        Delegation memory d_ = _signRefill(
            _backedCaveats(_backedTerms(spending, REFILL, 0, _approvedHashes()), FUNDING, PERIOD, MAX_REFILLS), 0
        );
        for (uint256 i = 0; i < MAX_REFILLS; i++) {
            _redeem(keeper, d_, _refillExec());
            _spendDownTo(0);
        }

        vm.expectRevert(bytes("LimitedCallsEnforcer:limit-exceeded"));
        _redeem(keeper, d_, _refillExec());
        vm.warp(startDate + PERIOD);
        vm.expectRevert(bytes("LimitedCallsEnforcer:limit-exceeded"));
        _redeem(keeper, d_, _refillExec());
        assertEq(_mainOut(), REFILL * MAX_REFILLS);
    }

    function test_10_AnyExecutorSameOutcome() public {
        Delegation memory d_ = _backedDelegation();
        address[4] memory executors_ = [keeper, stranger, main, spending];

        uint256 snap_ = vm.snapshotState();
        for (uint256 i = 0; i < executors_.length; i++) {
            vm.revertToState(snap_);
            _redeem(executors_[i], d_, _refillExec());
            assertEq(token.balanceOf(spending), REFILL);

            // 막히는 결과도 실행자와 무관하다
            vm.expectRevert(_balanceError(REFILL));
            _redeem(executors_[i], d_, _refillExec());
            _drain();
            vm.expectRevert(_ledgerError(0, REFILL, 0));
            _redeem(executors_[i], d_, _refillExec());
        }
    }

    function test_10_ExecutorsShareOneBudget() public {
        Delegation memory d_ = _backedDelegation();
        _redeem(keeper, d_, _refillExec());
        _spendDownTo(0);
        _redeem(stranger, d_, _refillExec());
        _spendDownTo(0);

        vm.expectRevert(bytes("ERC20PeriodTransferEnforcer:transfer-amount-exceeded"));
        _redeem(makeAddr("thirdExecutor"), d_, _refillExec());
    }

    function test_10_RevertWhen_BindingRevoked() public {
        Delegation memory d_ = _backedDelegation();
        _assertRefills(d_);
        _spendDownTo(0);

        vm.prank(main);
        registry.revokeBinding(spending);
        vm.expectRevert(abi.encodeWithSelector(SpendBackedRefillEnforcer.SpenderNotBound.selector, spending, main));
        _redeem(keeper, d_, _refillExec());
    }

    function test_10_RevertWhen_DelegationDisabled() public {
        Delegation memory d_ = _backedDelegation();
        _assertRefills(d_);
        _spendDownTo(0);

        vm.prank(main);
        delegationManager.disableDelegation(d_);
        vm.expectRevert(IDelegationManager.CannotUseADisabledDelegation.selector);
        _redeem(keeper, d_, _refillExec());
    }

    function test_10_RevertWhen_RefillDelegationExpired() public {
        Delegation memory d_ = _backedDelegation();
        vm.warp(uint256(expiry) - 1);
        _assertRefills(d_);
        _spendDownTo(0);

        vm.warp(uint256(expiry));
        vm.expectRevert(bytes("TimestampEnforcer:expired-delegation"));
        _redeem(keeper, d_, _refillExec());
    }

    // ---------- 12. 지출·게이트 위임을 끈 뒤 ----------

    function test_12_RefillStopsAfterSpendDelegationsDisabled() public {
        Delegation memory d_ = _backedLoose(0);

        // 대조: 끄기 전에는 지출할 때마다 계속 열린다
        for (uint256 i = 0; i < 3; i++) {
            _redeem(keeper, d_, _refillExec());
            _spendDownTo(0);
        }
        uint256 spent_ = _approvedSpent();
        assertEq(spent_, 3 * REFILL);

        vm.startPrank(spending);
        delegationManager.disableDelegation(_spendDelegation());
        delegationManager.disableDelegation(_gateDelegation());
        vm.stopPrank();

        // 충전 위임은 살아 있지만 승인된 지출이 더 늘지 않는다
        assertEq(_drainUntilBlocked(d_), _ledgerError(0, 4 * REFILL, spent_));
        assertEq(_approvedSpent(), spent_);
        assertLt(_mainOut() - spent_, LOSS_BOUND);

        Delegation memory spend_ = _spendDelegation();
        vm.expectRevert(IDelegationManager.CannotUseADisabledDelegation.selector);
        _redeem(agent, spend_, _transferExec(merchant, 1));
    }

    // ---------- 15. 가스: 충전 1회 ----------

    /// @dev 두 테스트는 형태가 같고 enforcer만 다르다. 테스트 전체 가스에는 서명·해싱 비용이 섞이므로
    ///      `redeemDelegations` 호출 자체의 가스를 로그로 남긴다. 둘 다 첫 충전(새 저장소 칸)이다.
    function test_15_Gas_SpendBackedRefill() public {
        _measureRefill(_backedDelegation(), "SpendBackedRefill redeem gas");
    }

    function test_15_Gas_RefillThreshold() public {
        _measureRefill(_refillDelegation(), "RefillThreshold redeem gas");
    }

    function _measureRefill(Delegation memory d_, string memory label_) internal {
        (bool ok_,) = _tryRefill(d_);
        uint256 gas_ = vm.lastCallGas().gasTotalUsed;
        assertTrue(ok_);
        console.log(label_, gas_);
    }
}
