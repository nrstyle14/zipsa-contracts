// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {ExecutionLib} from "@erc7579/lib/ExecutionLib.sol";
import {CaveatEnforcer} from "delegation-framework/src/enforcers/CaveatEnforcer.sol";
import {ModeCode} from "delegation-framework/src/utils/Types.sol";
import {IVerifiedGate} from "../interfaces/IVerifiedGate.sol";
import {OwnerBindingRegistry} from "../OwnerBindingRegistry.sol";

/// @title SpendBackedRefillEnforcer
/// @notice 메인 지갑 → 지출용 계정 자동 충전을 **승인된 지출만큼만** 허용한다.
///
/// @dev `RefillThresholdEnforcer`의 조건에 장부 조건을 더한 것이다. 잔액 조건만으로는 지출용 계정의
///      키를 가진 쪽이 잔액을 직접 빼서 조건을 스스로 만들 수 있다. 통과 조건:
///
///      1. 실행이 terms 토큰의 `transfer(spender, refillAmount)` 단일 호출이고 value가 0
///      2. 수신처 지출용 계정이 레지스트리상 **이 delegator(주인)에게** 바인딩
///      3. 주인(delegator)의 도장이 유효
///      4. 지출용 계정의 terms 토큰 잔액이 기준 미만
///      5. `initialFloat + 충전 누계 < 승인된 지출 누계 + threshold`
///
///      지출 누계는 프레임워크 원본 `ERC20TransferAmountEnforcer.spentMap`에서 읽는다. 키가
///      `[DelegationManager][위임 해시]`라 주인이 승인한 해시의 값은 그 위임이 실제로 리딤될 때만
///      늘어난다. 지출용 계정의 키로 새 위임을 만들면 해시가 달라 누계에 들어가지 않는다.
///
///      충전 직후 항상 `initialFloat + 충전 누계 < 승인된 지출 누계 + threshold + refillAmount` 이다.
///
///      누구나 실행할 수 있는 위임(`ANY_DELEGATE`)에 쓰므로 `_redeemer`는 보지 않는다. 기간 한도·총
///      횟수·만료는 다른 enforcer와 조합해 건다. 설계: docs/design/F1_1_SpendBackedRefill.md
contract SpendBackedRefillEnforcer is CaveatEnforcer {
    using ExecutionLib for bytes;

    /// @dev terms를 풀어 담는 구조체. 필드가 9개라 스택 대신 메모리로 넘긴다 (stack too deep 회피)
    struct Terms {
        IVerifiedGate gate;
        OwnerBindingRegistry registry;
        address token;
        address spender;
        uint256 threshold;
        uint256 refillAmount;
        address spendLedger;
        uint256 initialFloat;
        bytes32[] spendHashes;
    }

    /// @dev IERC20.transfer.selector. OZ를 import하면 우리 OZ(^0.8.24)가
    ///      이 파일의 0.8.23 컴파일 단위로 끌려오므로 상수로 둔다.
    bytes4 private constant TRANSFER_SELECTOR = 0xa9059cbb;
    /// @dev IERC20.balanceOf.selector. 같은 이유로 상수로 둔다.
    bytes4 private constant BALANCE_OF_SELECTOR = 0x70a08231;
    /// @dev ERC20TransferAmountEnforcer.spentMap(address,bytes32) 셀렉터. 같은 이유로 상수로 둔다.
    bytes4 private constant SPENT_MAP_SELECTOR = 0x9dd5d9ab;

    /// @dev `abi.encode`의 머리 — 필드 9개 × 32바이트. 배열 오프셋 값이기도 하다.
    uint256 private constant TERMS_HEAD_LENGTH = 288;
    /// @dev 머리 + 배열 길이 워드. 해시가 n개면 전체 길이는 여기에 32n을 더한 값이다.
    uint256 private constant TERMS_MIN_LENGTH = 320;

    /// @notice 승인할 수 있는 지출 위임 수의 상한 (충전 1회의 저장소 읽기 횟수를 묶는다)
    uint256 public constant MAX_SPEND_DELEGATIONS = 8;

    /// @notice 충전 위임별 충전 누계. 첫 번째 키는 훅을 부른 `msg.sender`라 다른 호출자와 섞이지 않는다.
    mapping(address delegationManager => mapping(bytes32 delegationHash => uint256 amount)) public refilledMap;

    event Refilled(
        address indexed delegationManager,
        bytes32 indexed delegationHash,
        address indexed spender,
        uint256 refilled,
        uint256 spent
    );

    // ---- RefillThresholdEnforcer와 같은 시그니처 (셀렉터 동일 → 기존 디코더 재사용) ----
    error InvalidTermsLength(uint256 length);
    error InvalidExecutionLength(uint256 length);
    error InvalidContract(address target, address expected);
    error InvalidMethod(bytes4 selector);
    error OwnerNotVerified(address owner);
    error ZeroRefillAmount();
    error InvalidValue(uint256 value);
    error InvalidRecipient(address to, address spender);
    error InvalidRefillAmount(uint256 amount, uint256 expected);
    error SpenderNotBound(address spender, address delegator);
    error BalanceQueryFailed(address token, address spender);
    error BalanceNotBelowThreshold(uint256 balance, uint256 threshold);

    // ---- 신규 ----
    error NoSpendDelegations();
    error TooManySpendDelegations(uint256 count);
    /// @dev 엄격한 오름차순이 아님. 같은 해시가 두 번 들어가면 지출이 두 번 세어지므로 중복도 막는다.
    error SpendHashesNotSorted();
    /// @dev `spentMap` 호출이 실패했거나 반환 길이가 32바이트 미만
    error LedgerQueryFailed(address spendLedger);
    error LedgerFloatNotBelowThreshold(uint256 initialFloat, uint256 refilled, uint256 spent, uint256 threshold);

    /// @param _terms `abi.encode(address gate, address registry, address token, address spender,
    ///               uint256 threshold, uint256 refillAmount, address spendLedger, uint256 initialFloat,
    ///               bytes32[] spendHashes)`
    /// @param _delegationHash 이 caveat이 속한 충전 위임의 해시
    /// @param _delegator 충전 위임을 서명한 메인 지갑 (7702 코드 보유)
    function beforeHook(
        bytes calldata _terms,
        bytes calldata,
        ModeCode _mode,
        bytes calldata _executionCallData,
        bytes32 _delegationHash,
        address _delegator,
        address
    ) public override onlySingleCallTypeMode(_mode) onlyDefaultExecutionMode(_mode) {
        // 지역변수 없이 인자만 넘긴다 (stack too deep 회피)
        _enforce(_terms, _executionCallData, _delegationHash, _delegator);
    }

    /// @dev 판정 순서: terms → 실행 형태 → 바인딩 → 주인 도장 → 잔액 → 장부 → 기록.
    function _enforce(
        bytes calldata _terms,
        bytes calldata _executionCallData,
        bytes32 _delegationHash,
        address _delegator
    ) internal {
        Terms memory terms_ = getTermsInfo(_terms);

        _checkExecution(_executionCallData, terms_.token, terms_.spender, terms_.refillAmount);

        // 지출용 계정이 이 주인에게 귀속되어 있어야 한다 — 다른 주인의 계정으로는 충전하지 않는다
        if (terms_.registry.ownerOf(terms_.spender) != _delegator) revert SpenderNotBound(terms_.spender, _delegator);

        // 주인 도장 유효성 재확인 (KYC 무효화 시 즉시 정지)
        if (!terms_.gate.isVerified(_delegator)) revert OwnerNotVerified(_delegator);

        // 지금 돈이 모자란가
        {
            uint256 balance_ = _balanceOf(terms_.token, terms_.spender);
            if (balance_ >= terms_.threshold) revert BalanceNotBelowThreshold(balance_, terms_.threshold);
        }

        // 모자란 이유가 승인된 지출인가
        {
            uint256 spent_ = _totalSpent(terms_.spendLedger, terms_.spendHashes);
            uint256 refilled_ = refilledMap[msg.sender][_delegationHash];
            if (terms_.initialFloat + refilled_ >= spent_ + terms_.threshold) {
                revert LedgerFloatNotBelowThreshold(terms_.initialFloat, refilled_, spent_, terms_.threshold);
            }

            refilled_ += terms_.refillAmount;
            refilledMap[msg.sender][_delegationHash] = refilled_;
            emit Refilled(msg.sender, _delegationHash, terms_.spender, refilled_, spent_);
        }
    }

    /// @dev 실행이 `token.transfer(spender, refillAmount)` 단일 호출이고 value가 0인지 확인한다.
    ///      calldata 디코딩 변수는 스코프 블록에 가둬 수명을 줄인다 (stack too deep 회피).
    function _checkExecution(bytes calldata _executionCallData, address _token, address _spender, uint256 _refillAmount)
        internal
        pure
    {
        (address target_, uint256 value_, bytes calldata callData_) = _executionCallData.decodeSingle();

        if (callData_.length != 68) revert InvalidExecutionLength(callData_.length);
        if (bytes4(callData_[0:4]) != TRANSFER_SELECTOR) revert InvalidMethod(bytes4(callData_[0:4]));
        if (target_ != _token) revert InvalidContract(target_, _token);
        // 토큰이 payable이어도 메인 지갑의 네이티브 코인이 따라 나가지 않게 한다
        if (value_ != 0) revert InvalidValue(value_);

        {
            address to_ = address(bytes20(callData_[16:36]));
            if (to_ != _spender) revert InvalidRecipient(to_, _spender);
        }
        {
            uint256 amount_ = uint256(bytes32(callData_[36:68]));
            if (amount_ != _refillAmount) revert InvalidRefillAmount(amount_, _refillAmount);
        }
    }

    /// @dev `IERC20(token).balanceOf(account)`를 staticcall로 읽는다.
    ///      실패·짧은 반환은 데이터 없는 revert 대신 원인이 드러나는 에러로 바꾼다.
    function _balanceOf(address _token, address _account) internal view returns (uint256 balance_) {
        (bool ok_, bytes memory ret_) = _token.staticcall(abi.encodeWithSelector(BALANCE_OF_SELECTOR, _account));
        if (!ok_ || ret_.length < 32) revert BalanceQueryFailed(_token, _account);
        balance_ = abi.decode(ret_, (uint256));
    }

    /// @dev 승인된 위임들의 지출 누계 합. 훅을 부른 `msg.sender`(DelegationManager) 칸에서 읽는다.
    ///      읽지 못하면 0으로 치지 않고 되돌린다 — 어느 쪽이든 충전이 멈추지만 원인이 드러난다.
    function _totalSpent(address _ledger, bytes32[] memory _hashes) internal view returns (uint256 spent_) {
        for (uint256 i = 0; i < _hashes.length; ++i) {
            (bool ok_, bytes memory ret_) =
                _ledger.staticcall(abi.encodeWithSelector(SPENT_MAP_SELECTOR, msg.sender, _hashes[i]));
            if (!ok_ || ret_.length < 32) revert LedgerQueryFailed(_ledger);
            spent_ += abi.decode(ret_, (uint256));
        }
    }

    /// @notice terms를 디코딩·검증한다.
    /// @dev 형태(오프셋·배열 길이·전체 길이)를 먼저 맞춰 본다. `abi.decode`에 맡기면 잘못된 terms가
    ///      데이터 없는 revert로 끝나고, 뒤에 붙은 여분 바이트는 통과한다.
    ///      `refillAmount == 0`은 거부한다 — 0 전송이 통과하면 총 횟수만 소진된다.
    function getTermsInfo(bytes calldata _terms) public pure returns (Terms memory terms_) {
        if (_terms.length < TERMS_MIN_LENGTH || _terms.length % 32 != 0) revert InvalidTermsLength(_terms.length);

        uint256 count_ = (_terms.length - TERMS_MIN_LENGTH) / 32;
        if (uint256(bytes32(_terms[256:288])) != TERMS_HEAD_LENGTH || uint256(bytes32(_terms[288:320])) != count_) {
            revert InvalidTermsLength(_terms.length);
        }

        {
            (address gate_, address registry_, address token_, address spender_) =
                abi.decode(_terms[0:128], (address, address, address, address));
            terms_.gate = IVerifiedGate(gate_);
            terms_.registry = OwnerBindingRegistry(registry_);
            terms_.token = token_;
            terms_.spender = spender_;
        }
        (terms_.threshold, terms_.refillAmount, terms_.spendLedger, terms_.initialFloat) =
            abi.decode(_terms[128:256], (uint256, uint256, address, uint256));

        if (terms_.refillAmount == 0) revert ZeroRefillAmount();
        if (count_ == 0) revert NoSpendDelegations();
        if (count_ > MAX_SPEND_DELEGATIONS) revert TooManySpendDelegations(count_);

        terms_.spendHashes = new bytes32[](count_);
        for (uint256 i = 0; i < count_; ++i) {
            uint256 start_ = TERMS_MIN_LENGTH + i * 32;
            terms_.spendHashes[i] = bytes32(_terms[start_:start_ + 32]);
            if (i != 0 && terms_.spendHashes[i] <= terms_.spendHashes[i - 1]) revert SpendHashesNotSorted();
        }
    }
}
