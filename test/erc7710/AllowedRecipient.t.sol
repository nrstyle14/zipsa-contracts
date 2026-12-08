// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {ModeLib, CALLTYPE_SINGLE, EXECTYPE_TRY, MODE_DEFAULT, ModePayload} from "@erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "@erc7579/lib/ExecutionLib.sol";
import {Delegation} from "delegation-framework/src/utils/Types.sol";

import {AllowedRecipientEnforcer} from "../../src/enforcers/AllowedRecipientEnforcer.sol";
import {BoundDelegatorEnforcer} from "../../src/enforcers/BoundDelegatorEnforcer.sol";
import {R1TestBase} from "./R1TestBase.sol";

/// @notice R1 수신처 허용 목록 — 설계 문서 3절 1~12, 17번.
///
/// @dev 막히는 경우는 "조건이 맞으면 통과"하는 대조 경우와 쌍으로 둔다.
///      1~5번은 실제 지출 위임 묶음(①~⑥)으로, 6~9번은 앞 caveat에 가리지 않도록 ⑥ 단독 위임이나
///      enforcer 직접 호출로 확인한다.
contract AllowedRecipientTest is R1TestBase {
    // ---------- 1. 등록한 수신처만 통과한다 ----------

    function test_01_RegisteredRecipientPasses_UnregisteredReverts() public {
        Delegation memory d_ = _r1SpendDelegation();

        vm.expectRevert(_notAllowed(main, merchant));
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));

        // 대조: 소유자가 등록하면 같은 위임으로 통과
        _allow(main, merchant);
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), AMOUNT);
    }

    // ---------- 2. 지출용 계정이 자기 이름으로 등록해도 효과가 없다 ----------

    function test_02_RevertWhen_RegisteredBySpendingAccount() public {
        Delegation memory d_ = _r1SpendDelegation();
        _allow(spending, verifiedOutsider);
        assertTrue(allowlist.isAllowed(spending, verifiedOutsider));

        vm.expectRevert(_notAllowed(main, verifiedOutsider));
        _redeem(agent, d_, _transferExec(verifiedOutsider, AMOUNT));

        // 대조: 소유자가 등록하면 통과
        _allow(main, verifiedOutsider);
        _redeem(agent, d_, _transferExec(verifiedOutsider, AMOUNT));
        assertEq(token.balanceOf(verifiedOutsider), AMOUNT);
    }

    // ---------- 3. 에이전트가 자기 이름으로 등록해도 효과가 없다 ----------

    function test_03_RevertWhen_RegisteredByAgent() public {
        Delegation memory d_ = _r1SpendDelegation();
        _allow(agent, verifiedOutsider);
        assertTrue(allowlist.isAllowed(agent, verifiedOutsider));

        vm.expectRevert(_notAllowed(main, verifiedOutsider));
        _redeem(agent, d_, _transferExec(verifiedOutsider, AMOUNT));

        // 대조: 소유자가 등록하면 통과
        _allow(main, verifiedOutsider);
        _redeem(agent, d_, _transferExec(verifiedOutsider, AMOUNT));
        assertEq(token.balanceOf(verifiedOutsider), AMOUNT);
    }

    // ---------- 4. 다른 소유자의 목록은 쓰이지 않는다 ----------

    function test_04_RevertWhen_RegisteredByAnotherOwner() public {
        Delegation memory d_ = _r1SpendDelegation();
        _allow(otherOwner, verifiedOutsider);

        vm.expectRevert(_notAllowed(main, verifiedOutsider));
        _redeem(agent, d_, _transferExec(verifiedOutsider, AMOUNT));

        // 대조: 이 지출용 계정의 소유자가 등록하면 통과
        _allow(main, verifiedOutsider);
        _redeem(agent, d_, _transferExec(verifiedOutsider, AMOUNT));
        assertEq(token.balanceOf(verifiedOutsider), AMOUNT);
    }

    // ---------- 5. 삭제는 다음 리딤부터 적용된다 ----------

    function test_05_RemoveBlocksNextRedeem_ReAddPasses() public {
        Delegation memory d_ = _r1SpendDelegation();
        _allow(main, merchant);
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));

        _remove(main, merchant);
        vm.expectRevert(_notAllowed(main, merchant));
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));

        // 대조: 다시 등록하면 같은 위임으로 통과
        _allow(main, merchant);
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), 2 * AMOUNT);
    }

    // ---------- 6. 위임한 계정에 주인이 없으면 막힌다 ----------

    /// @dev ⑥ 단독 위임. 묶음 전체로는 ⑤가 같은 시그니처의 에러를 먼저 내므로 이 enforcer를 따로 본다.
    ///      주인을 못 찾았을 때 delegator 자신의 목록으로 대신 보지 않는다는 것도 함께 확인한다.
    function test_06_RevertWhen_DelegatorNotBound() public {
        (address loose_, uint256 loosePk_) = makeAddrAndKey("looseSpending");
        _etch7702(loose_);
        token.mint(loose_, SPENDING_FUNDS);
        Delegation memory d_ = _signSpend(loosePk_, loose_, agent, _onlyAllowlistCaveats(_allowlistTerms()));

        _allow(main, merchant);
        _allow(loose_, merchant); // delegator 자신의 목록 — 쓰이지 않아야 한다

        vm.expectRevert(abi.encodeWithSelector(AllowedRecipientEnforcer.DelegatorNotBound.selector, loose_));
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));

        // 대조: 주인에게 바인딩되면 그 주인의 목록으로 통과
        _bind(main, loose_);
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), AMOUNT);
    }

    // ---------- 7. 실행 형태 ----------

    function _onlyAllowlistDelegation() internal view returns (Delegation memory) {
        return _signSpend(spendingPk, spending, agent, _onlyAllowlistCaveats(_allowlistTerms()));
    }

    function test_07_RevertWhen_NotTransfer() public {
        _allow(main, merchant);
        Delegation memory d_ = _onlyAllowlistDelegation();
        bytes4 approve_ = token.approve.selector;
        bytes memory exec_ =
            ExecutionLib.encodeSingle(address(token), 0, abi.encodeWithSelector(approve_, merchant, AMOUNT));

        vm.expectRevert(abi.encodeWithSelector(AllowedRecipientEnforcer.InvalidMethod.selector, approve_));
        _redeem(agent, d_, exec_);

        // 대조: 같은 수신처·금액의 transfer는 통과
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), AMOUNT);
    }

    function test_07_RevertWhen_OtherToken() public {
        _allow(main, merchant);
        Delegation memory d_ = _onlyAllowlistDelegation();
        bytes memory exec_ = ExecutionLib.encodeSingle(
            address(otherToken), 0, abi.encodeWithSelector(otherToken.transfer.selector, merchant, AMOUNT)
        );

        vm.expectRevert(
            abi.encodeWithSelector(
                AllowedRecipientEnforcer.InvalidContract.selector, address(otherToken), address(token)
            )
        );
        _redeem(agent, d_, exec_);

        // 대조: terms의 토큰으로는 통과
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), AMOUNT);
    }

    function test_07_RevertWhen_CalldataLengthDiffers() public {
        _allow(main, merchant);
        Delegation memory d_ = _onlyAllowlistDelegation();
        bytes memory callData_ =
            abi.encodePacked(abi.encodeWithSelector(token.transfer.selector, merchant, AMOUNT), uint256(0));
        bytes memory exec_ = ExecutionLib.encodeSingle(address(token), 0, callData_);

        vm.expectRevert(abi.encodeWithSelector(AllowedRecipientEnforcer.InvalidExecutionLength.selector, 100));
        _redeem(agent, d_, exec_);

        // 대조: 길이 68이면 통과
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), AMOUNT);
    }

    // ---------- 8. terms 길이 ----------

    function test_08_RevertWhen_InvalidTermsLength() public {
        _allow(main, merchant);
        Delegation memory d_ =
            _signSpend(spendingPk, spending, agent, _onlyAllowlistCaveats(abi.encodePacked(address(registry))));

        vm.expectRevert(abi.encodeWithSelector(AllowedRecipientEnforcer.InvalidTermsLength.selector, 20));
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));

        // 대조: 64바이트 terms로는 통과
        _redeem(agent, _onlyAllowlistDelegation(), _transferExec(merchant, AMOUNT));
        assertEq(token.balanceOf(merchant), AMOUNT);
    }

    function test_08_GetTermsInfoDecodes() public view {
        (address registry_, address token_) = _decodeTerms(_allowlistTerms());
        assertEq(registry_, address(registry));
        assertEq(token_, address(token));
    }

    /// @dev packages/delegation/test/r1.test.ts 의 `TERMS` — `allowedRecipientTerms(bindingRegistry, tKRW)`
    function test_08_TermsMatchPackageEncoder() public view {
        bytes memory terms_ =
            hex"0000000000000000000000006ef7f805fbcaa49cbfc11c861e2ec051549433c70000000000000000000000001e743c166faeeee5b840a471a6760535ae4076b0";
        (address registry_, address token_) = _decodeTerms(terms_);
        assertEq(registry_, 0x6ef7F805fBCaA49cbfc11C861E2EC051549433C7);
        assertEq(token_, 0x1E743C166FaeeEe5b840A471a6760535AE4076B0);
    }

    function _decodeTerms(bytes memory terms_) internal view returns (address, address) {
        (bool ok_, bytes memory ret_) =
            address(allowlist).staticcall(abi.encodeCall(AllowedRecipientEnforcer.getTermsInfo, (terms_)));
        assertTrue(ok_);
        return abi.decode(ret_, (address, address));
    }

    // ---------- 9. 실행 모드 ----------

    /// @dev 모드 검사는 프레임워크의 modifier다. 앞 caveat에 가리지 않도록 enforcer를 직접 부른다.
    function test_09_RevertWhen_BatchOrNonDefaultMode() public {
        _allow(main, merchant);
        bytes memory terms_ = _allowlistTerms();
        bytes memory exec_ = _transferExec(merchant, AMOUNT);

        vm.expectRevert(bytes("CaveatEnforcer:invalid-call-type"));
        allowlist.beforeHook(terms_, hex"", ModeLib.encodeSimpleBatch(), exec_, bytes32(0), spending, agent);

        vm.expectRevert(bytes("CaveatEnforcer:invalid-execution-type"));
        allowlist.beforeHook(
            terms_,
            hex"",
            ModeLib.encode(CALLTYPE_SINGLE, EXECTYPE_TRY, MODE_DEFAULT, ModePayload.wrap(0x00)),
            exec_,
            bytes32(0),
            spending,
            agent
        );

        // 대조: 단일 호출·기본 실행 모드는 통과
        allowlist.beforeHook(terms_, hex"", ModeLib.encodeSimpleSingle(), exec_, bytes32(0), spending, agent);
    }

    // ---------- 10. 목록 조회가 서로 맞는다 ----------

    function test_10_ListAndLookupAgree() public {
        address a_ = makeAddr("a");
        address b_ = makeAddr("b");
        address c_ = makeAddr("c");
        _allow(main, a_);
        _allow(main, b_);
        _allow(main, c_);

        address[] memory list_ = allowlist.recipientsOf(main);
        assertEq(list_.length, 3);
        assertEq(list_[0], a_);
        assertEq(list_[1], b_);
        assertEq(list_[2], c_);

        // 가운데를 지우면 끝의 것이 그 자리로 온다
        _remove(main, b_);
        list_ = allowlist.recipientsOf(main);
        assertEq(list_.length, 2);
        assertEq(list_[0], a_);
        assertEq(list_[1], c_);
        assertTrue(allowlist.isAllowed(main, a_));
        assertFalse(allowlist.isAllowed(main, b_));
        assertTrue(allowlist.isAllowed(main, c_));

        // 옮겨진 원소(c)도 인덱스가 맞아 지울 수 있다
        _remove(main, c_);
        list_ = allowlist.recipientsOf(main);
        assertEq(list_.length, 1);
        assertEq(list_[0], a_);
        assertFalse(allowlist.isAllowed(main, c_));

        // 다른 소유자의 목록은 비어 있다
        assertEq(allowlist.recipientsOf(otherOwner).length, 0);
        assertFalse(allowlist.isAllowed(otherOwner, a_));
    }

    // ---------- 11. 목록 관리의 에러 ----------

    function test_11_RevertWhen_ZeroRecipient() public {
        vm.prank(main);
        vm.expectRevert(AllowedRecipientEnforcer.ZeroRecipient.selector);
        allowlist.allowRecipient(address(0));

        // 대조: 0이 아닌 주소는 등록된다
        _allow(main, merchant);
        assertTrue(allowlist.isAllowed(main, merchant));
    }

    function test_11_RevertWhen_AlreadyAllowed() public {
        _allow(main, merchant);

        vm.prank(main);
        vm.expectRevert(
            abi.encodeWithSelector(AllowedRecipientEnforcer.RecipientAlreadyAllowed.selector, main, merchant)
        );
        allowlist.allowRecipient(merchant);

        // 대조: 다른 소유자는 같은 주소를 등록할 수 있다
        _allow(otherOwner, merchant);
        assertTrue(allowlist.isAllowed(otherOwner, merchant));
    }

    function test_11_RevertWhen_RemoveUnknown() public {
        vm.prank(main);
        vm.expectRevert(_notAllowed(main, merchant));
        allowlist.removeRecipient(merchant);

        // 대조: 다른 소유자의 목록에만 있어도 내 목록에서는 지울 수 없다
        _allow(otherOwner, merchant);
        vm.prank(main);
        vm.expectRevert(_notAllowed(main, merchant));
        allowlist.removeRecipient(merchant);

        // 대조: 등록한 주소는 지워진다
        _allow(main, merchant);
        _remove(main, merchant);
        assertFalse(allowlist.isAllowed(main, merchant));
    }

    function test_11_RevertWhen_TooManyRecipients() public {
        uint256 max_ = allowlist.MAX_RECIPIENTS();
        assertEq(max_, 32);
        for (uint256 i = 1; i <= max_; i++) {
            _allow(main, address(uint160(0x1000 + i)));
        }
        assertEq(allowlist.recipientsOf(main).length, max_);

        address extra_ = makeAddr("extra");
        vm.prank(main);
        vm.expectRevert(abi.encodeWithSelector(AllowedRecipientEnforcer.TooManyRecipients.selector, max_));
        allowlist.allowRecipient(extra_);

        // 대조: 하나를 지우면 다시 등록할 수 있다
        _remove(main, address(uint160(0x1001)));
        _allow(main, extra_);
        assertTrue(allowlist.isAllowed(main, extra_));
        assertEq(allowlist.recipientsOf(main).length, max_);
    }

    // ---------- 12. 이벤트 ----------

    function test_12_Events() public {
        vm.expectEmit(true, true, false, false, address(allowlist));
        emit AllowedRecipientEnforcer.RecipientAllowed(main, merchant);
        _allow(main, merchant);

        vm.expectEmit(true, true, false, false, address(allowlist));
        emit AllowedRecipientEnforcer.RecipientRemoved(main, merchant);
        _remove(main, merchant);
    }

    // ---------- 17. 새 caveat이 없는 기존 지출 위임 ----------

    function test_17_LegacySpendDelegationUnchanged() public {
        Delegation memory legacy_ = _spendDelegation();
        Delegation memory r1_ = _r1SpendDelegation();

        // 목록이 비어 있어도, 등록하지 않은 도장 있는 주소로 지금처럼 송금된다
        _redeem(agent, legacy_, _transferExec(verifiedOutsider, AMOUNT));
        assertEq(token.balanceOf(verifiedOutsider), AMOUNT);

        // 기존 도장 검사도 그대로다
        vm.expectRevert(abi.encodeWithSelector(BoundDelegatorEnforcer.RecipientNotVerified.selector, stranger));
        _redeem(agent, legacy_, _transferExec(stranger, AMOUNT));

        // 대조: 같은 수신처라도 ⑥이 있는 위임은 막힌다
        vm.expectRevert(_notAllowed(main, verifiedOutsider));
        _redeem(agent, r1_, _transferExec(verifiedOutsider, AMOUNT));
    }

    // ---------- 가스 측정용 ----------

    /// @dev forge snapshot 값에는 테스트 측 비용이 섞인다. 호출 자체는 --gas-report 의 해당 행.
    function test_Gas_SpendWithAllowlist() public {
        _allow(main, merchant);
        Delegation memory d_ = _r1SpendDelegation();
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));
    }

    function test_Gas_SpendWithoutAllowlist() public {
        Delegation memory d_ = _spendDelegation();
        _redeem(agent, d_, _transferExec(merchant, AMOUNT));
    }

    function test_Gas_AllowRecipient() public {
        _allow(main, merchant);
    }
}
