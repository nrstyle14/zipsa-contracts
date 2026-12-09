// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Delegation} from "delegation-framework/src/utils/Types.sol";
import {EncoderLib} from "delegation-framework/src/libraries/EncoderLib.sol";

import {OwnerBindingRegistry} from "../../src/OwnerBindingRegistry.sol";
import {BoundDelegatorEnforcer} from "../../src/enforcers/BoundDelegatorEnforcer.sol";
import {R1TestBase} from "./R1TestBase.sol";

/// @notice R1 전체 묶음 — 설계 문서 3절 14~16번.
///
/// @dev 실제 지출 위임 caveat 전부(① 만료 ② 건당 ③ 기간 ④ 총액 ⑤ BoundDelegator)에
///      ⑥ AllowedRecipient를 더한 위임으로 확인한다.
contract AllowedRecipientScenarioTest is R1TestBase {
    function setUp() public override {
        super.setUp();
        // 소유자의 목록: 도장 있는 가맹점, 도장 없는 지인
        _allow(main, merchant);
        _allow(main, unverifiedFriend);
    }

    // ---------- 14. 2-2절 표 네 줄 ----------

    /// 등록 O · 도장 O → 송금
    function test_14_Row1_RegisteredAndVerified_Sends() public {
        Delegation memory spend_ = _r1SpendDelegation();
        _redeem(agent, spend_, _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), AMOUNT);
        assertEq(token.balanceOf(spending), SPENDING_FUNDS - AMOUNT);
    }

    /// 등록 O · 도장 X → RecipientNotVerified (⑤)
    function test_14_Row2_RegisteredButUnverified_RecipientNotVerified() public {
        Delegation memory spend_ = _r1SpendDelegation();
        vm.expectRevert(abi.encodeWithSelector(BoundDelegatorEnforcer.RecipientNotVerified.selector, unverifiedFriend));
        _redeem(agent, spend_, _transferExec(unverifiedFriend, AMOUNT));

        // 대조: 주소의 주인이 도장을 받으면 같은 위임으로 송금된다
        gate.setVerified(unverifiedFriend, true);
        _redeem(agent, spend_, _transferExec(unverifiedFriend, AMOUNT));
        assertEq(token.balanceOf(unverifiedFriend), AMOUNT);
    }

    /// 등록 X · 도장 O → RecipientNotAllowed (⑥)
    function test_14_Row3_VerifiedButUnregistered_RecipientNotAllowed() public {
        Delegation memory spend_ = _r1SpendDelegation();
        vm.expectRevert(_notAllowed(main, verifiedOutsider));
        _redeem(agent, spend_, _transferExec(verifiedOutsider, AMOUNT));

        // ⑥에서 막혀도 ③④의 기간 사용량·누적 지출은 남지 않는다
        assertEq(token.balanceOf(spending), SPENDING_FUNDS);

        // 대조: 소유자가 등록하면 송금된다
        _allow(main, verifiedOutsider);
        _redeem(agent, spend_, _transferExec(verifiedOutsider, AMOUNT));
        assertEq(token.balanceOf(verifiedOutsider), AMOUNT);
    }

    /// 등록 X · 도장 X → RecipientNotVerified (⑤가 ⑥보다 먼저) — 순서의 증명
    function test_14_Row4_Neither_RecipientNotVerifiedFirst() public {
        Delegation memory spend_ = _r1SpendDelegation();
        vm.expectRevert(abi.encodeWithSelector(BoundDelegatorEnforcer.RecipientNotVerified.selector, stranger));
        _redeem(agent, spend_, _transferExec(stranger, AMOUNT));

        // 도장만 받으면 사유가 ⑥으로 바뀐다
        gate.setVerified(stranger, true);
        vm.expectRevert(_notAllowed(main, stranger));
        _redeem(agent, spend_, _transferExec(stranger, AMOUNT));

        // 대조: 등록까지 하면 송금된다
        _allow(main, stranger);
        _redeem(agent, spend_, _transferExec(stranger, AMOUNT));
        assertEq(token.balanceOf(stranger), AMOUNT);
    }

    /// ⑥에서 막힌 리딤은 누적 지출(④의 spentMap)과 기간 사용량(③)을 남기지 않는다
    function test_14_BlockedRedeemLeavesNoCounters() public {
        Delegation memory spend_ = _r1SpendDelegation();
        vm.expectRevert(_notAllowed(main, verifiedOutsider));
        _redeem(agent, spend_, _transferExec(verifiedOutsider, SPEND_PER_TX));

        bytes32 hash_ = EncoderLib._getDelegationHash(spend_);
        assertEq(totalBudget.spentMap(address(delegationManager), hash_), 0);
        (uint256 available_,,) =
            periodCap.getAvailableAmount(hash_, address(delegationManager), _r1SpendCaveats()[2].terms);
        assertEq(available_, SPEND_PERIOD_CAP);

        // 대조: 통과한 리딤은 두 카운터를 올린다
        _redeem(agent, spend_, _transferExec(merchant, SPEND_PER_TX));
        assertEq(totalBudget.spentMap(address(delegationManager), hash_), SPEND_PER_TX);
    }

    // ---------- 15. 결제 게이트는 목록과 무관하다 ----------

    function test_15_GatePaymentWithEmptyList() public {
        Delegation memory spend_ = _r1SpendDelegation();
        // 목록을 비운다
        _remove(main, merchant);
        _remove(main, unverifiedFriend);
        assertEq(allowlist.recipientsOf(main).length, 0);

        // 게이트 결제는 그대로 된다 (게이트 위임에는 ⑥이 없다)
        _payViaGate(agent, AMOUNT, keccak256("order-1"));
        assertEq(token.balanceOf(shop), AMOUNT);

        // 대조: 같은 상점 주소로의 직접 송금은 목록이 비어 있어 막힌다
        gate.setVerified(shop, true);
        vm.expectRevert(_notAllowed(main, shop));
        _redeem(agent, spend_, _transferExec(shop, AMOUNT));
    }

    // ---------- 16. 바인딩 해지 ----------

    function test_16_RevertWhen_OwnerRevokesSpendingBinding() public {
        Delegation memory spend_ = _r1SpendDelegation();
        // 대조: 해지 전에는 통과
        _redeem(agent, spend_, _transferExec(merchant, AMOUNT));

        vm.prank(main);
        registry.revokeBinding(spending);

        // ⑤가 먼저 같은 시그니처의 DelegatorNotBound로 막는다
        vm.expectRevert(abi.encodeWithSelector(BoundDelegatorEnforcer.DelegatorNotBound.selector, spending));
        _redeem(agent, spend_, _transferExec(merchant, AMOUNT));
    }

    function test_16_SpendingAccountCannotRevokeItsOwnBinding() public {
        Delegation memory spend_ = _r1SpendDelegation();
        vm.prank(spending);
        vm.expectRevert(abi.encodeWithSelector(OwnerBindingRegistry.NotOwnerOfAgent.selector, spending, spending));
        registry.revokeBinding(spending);

        // 바인딩은 그대로라 송금이 계속 된다
        assertEq(registry.ownerOf(spending), main);
        _redeem(agent, spend_, _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), AMOUNT);

        // 대조: 소유자는 해지할 수 있다
        vm.prank(main);
        registry.revokeBinding(spending);
        assertEq(registry.ownerOf(spending), address(0));
    }
}
