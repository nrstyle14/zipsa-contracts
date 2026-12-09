// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {Test} from "forge-std/Test.sol";

import {AllowedRecipientEnforcer} from "../../src/enforcers/AllowedRecipientEnforcer.sol";

/// @notice R1 수신처 허용 목록 — 설계 문서 3절 13번.
///
/// @dev 임의 순서의 추가·삭제(실패하는 호출 포함)를 기준 모델(주소별 등록 여부)과 나란히 실행하고,
///      매 단계마다 바뀐 소유자의 `recipientsOf`와 `isAllowed`가 모델과 일치하는지, 끝에서 두 소유자
///      모두를 확인한다. 소유자 둘을 섞어 목록이 서로 섞이지 않는지도 본다. 주소 풀(48)을 상한(32)보다
///      크게 잡고 추가 쪽으로 치우쳐 상한 에러도 나오게 한다.
contract AllowedRecipientFuzzTest is Test {
    AllowedRecipientEnforcer allowlist;

    uint256 constant POOL = 48;
    uint256 constant OWNERS = 2;

    address[OWNERS] owners;
    /// @dev 기준 모델: 소유자 → 풀 인덱스 → 등록 여부
    mapping(uint256 => mapping(uint256 => bool)) model;
    uint256[OWNERS] counts;
    /// @dev 상한 에러가 난 횟수 — 상한 경로가 실제로 실행되는지 확인용
    uint256 capHits;

    function setUp() public {
        allowlist = new AllowedRecipientEnforcer();
        owners[0] = makeAddr("ownerA");
        owners[1] = makeAddr("ownerB");
    }

    function _pool(uint256 i_) internal pure returns (address) {
        return address(uint160(0xA11CE000 + i_));
    }

    function testFuzz_13_ListMatchesModel(uint256 seed_, uint16 steps_) public {
        steps_ = uint16(bound(steps_, 1, 300));
        uint256 max_ = allowlist.MAX_RECIPIENTS();

        for (uint256 s = 0; s < steps_; s++) {
            uint256 r_ = uint256(keccak256(abi.encode(seed_, s)));
            uint256 o_ = r_ % OWNERS;
            uint256 i_ = (r_ >> 8) % POOL;
            address owner_ = owners[o_];
            address recipient_ = _pool(i_);

            // 추가 시도 7/8, 삭제 시도 1/8 — 상한에 닿도록 추가 쪽으로 치우친다
            bool add_ = (r_ >> 16) % 8 != 0;

            vm.prank(owner_);
            if (add_ && model[o_][i_]) {
                vm.expectRevert(
                    abi.encodeWithSelector(
                        AllowedRecipientEnforcer.RecipientAlreadyAllowed.selector, owner_, recipient_
                    )
                );
                allowlist.allowRecipient(recipient_);
            } else if (add_ && counts[o_] >= max_) {
                vm.expectRevert(abi.encodeWithSelector(AllowedRecipientEnforcer.TooManyRecipients.selector, max_));
                allowlist.allowRecipient(recipient_);
                capHits++;
            } else if (add_) {
                allowlist.allowRecipient(recipient_);
                model[o_][i_] = true;
                counts[o_]++;
            } else if (model[o_][i_]) {
                allowlist.removeRecipient(recipient_);
                model[o_][i_] = false;
                counts[o_]--;
            } else {
                vm.expectRevert(
                    abi.encodeWithSelector(AllowedRecipientEnforcer.RecipientNotAllowed.selector, owner_, recipient_)
                );
                allowlist.removeRecipient(recipient_);
            }

            // 매 단계는 바뀐 소유자만, 끝에서 둘 다 — 300단계에서도 gas_limit 안에 머문다
            _assertMatches(o_);
        }
        _assertMatches(0);
        _assertMatches(1);
    }

    /// @dev 고정 시드 — 상한 경로가 실행되는 것을 보장하는 대조 경우
    function test_13_CapPathReached() public {
        testFuzz_13_ListMatchesModel(1, 300);
        assertGt(capHits, 0, "cap never reached");
    }

    function _assertMatches(uint256 o_) internal view {
        address owner_ = owners[o_];
        address[] memory list_ = allowlist.recipientsOf(owner_);
        assertEq(list_.length, counts[o_], "length");

        // 목록의 모든 원소는 모델에 있고 중복이 없다
        for (uint256 a = 0; a < list_.length; a++) {
            uint256 idx_ = uint160(list_[a]) - 0xA11CE000;
            assertLt(idx_, POOL, "unknown address in list");
            assertTrue(model[o_][idx_], "listed but not in model");
            for (uint256 b = a + 1; b < list_.length; b++) {
                assertTrue(list_[a] != list_[b], "duplicate");
            }
        }

        // 풀의 모든 주소에서 isAllowed가 모델과 같다
        for (uint256 i = 0; i < POOL; i++) {
            assertEq(allowlist.isAllowed(owner_, _pool(i)), model[o_][i], "isAllowed");
        }
    }
}
