// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Delegation, Caveat} from "delegation-framework/src/utils/Types.sol";

import {AllowedRecipientEnforcer} from "../../src/enforcers/AllowedRecipientEnforcer.sol";
import {F11TestBase} from "./F11TestBase.sol";

/// @notice R1 테스트 공통 셋업 — F1-1 계정 셋(메인·지출용 계정·에이전트·결제 게이트)에
///         `AllowedRecipientEnforcer`를 더한다.
///
/// @dev 지출 위임은 기존 묶음 ① 만료 ② 건당 ③ 기간 ④ 총액 ⑤ BoundDelegator 끝에
///      ⑥ AllowedRecipient를 더한 것이다. 설계: docs/design/R1_AllowedRecipient.md
///
///      수신처 네 종류 (2-2절 표):
///      - `merchant`         도장 있음 — 각 테스트가 필요할 때 등록
///      - `unverifiedFriend` 도장 없음
///      - `verifiedOutsider` 도장 있음 — 등록하지 않은 주소로 쓴다
///      - `stranger`         도장 없음
abstract contract R1TestBase is F11TestBase {
    AllowedRecipientEnforcer allowlist;

    uint256 constant SPENDING_FUNDS = 1_000e6;
    uint256 constant AMOUNT = 100e6;

    address otherOwner = makeAddr("otherOwner");
    address unverifiedFriend = makeAddr("unverifiedFriend");
    address verifiedOutsider = makeAddr("verifiedOutsider");

    function setUp() public virtual override {
        super.setUp();
        allowlist = new AllowedRecipientEnforcer();

        gate.setVerified(verifiedOutsider, true);
        gate.setVerified(otherOwner, true);

        _setSpendingBalance(SPENDING_FUNDS);
    }

    // ---------- 지출 위임 ----------

    function _allowlistTerms() internal view returns (bytes memory) {
        return abi.encode(address(registry), address(token));
    }

    function _allowlistCaveat() internal view returns (Caveat memory) {
        return Caveat({enforcer: address(allowlist), terms: _allowlistTerms(), args: hex""});
    }

    /// @dev ① 만료 ② 건당 ③ 기간 ④ 총액 ⑤ BoundDelegator ⑥ AllowedRecipient
    function _r1SpendCaveats() internal view returns (Caveat[] memory c_) {
        Caveat[] memory base_ = _spendCaveats(true);
        c_ = new Caveat[](base_.length + 1);
        for (uint256 i = 0; i < base_.length; i++) {
            c_[i] = base_[i];
        }
        c_[base_.length] = _allowlistCaveat();
    }

    /// @dev 새 caveat이 있는 지출 위임: 지출용 계정 → 에이전트
    function _r1SpendDelegation() internal view returns (Delegation memory) {
        return _signSpend(spendingPk, spending, agent, _r1SpendCaveats());
    }

    /// @dev ⑥만 단독으로 둔 위임 — 앞 caveat에 가리지 않고 이 enforcer의 검사만 볼 때
    function _onlyAllowlistCaveats(bytes memory terms_) internal view returns (Caveat[] memory c_) {
        c_ = new Caveat[](1);
        c_[0] = Caveat({enforcer: address(allowlist), terms: terms_, args: hex""});
    }

    // ---------- 목록 ----------

    function _allow(address owner_, address recipient_) internal {
        vm.prank(owner_);
        allowlist.allowRecipient(recipient_);
    }

    function _remove(address owner_, address recipient_) internal {
        vm.prank(owner_);
        allowlist.removeRecipient(recipient_);
    }

    function _notAllowed(address owner_, address recipient_) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(AllowedRecipientEnforcer.RecipientNotAllowed.selector, owner_, recipient_);
    }
}
