// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {ExecutionLib} from "@erc7579/lib/ExecutionLib.sol";
import {CaveatEnforcer} from "delegation-framework/src/enforcers/CaveatEnforcer.sol";
import {ModeCode} from "delegation-framework/src/utils/Types.sol";
import {OwnerBindingRegistry} from "../OwnerBindingRegistry.sol";

/// @title AllowedRecipientEnforcer
/// @notice 소유자별 수신처 목록을 보관하고, 지출 위임의 직접 송금이 **소유자가 등록한 수신처**로만
///         가는지 리딤 시점에 강제한다.
///
/// @dev 목록의 열쇠는 소유자(메인 지갑) 주소다. `allowRecipient`·`removeRecipient`는 `msg.sender`의
///      목록만 바꾸므로, 지출용 계정이나 에이전트가 자기 이름으로 등록해도 검사에 쓰이지 않는다.
///      검사는 위임한 계정(지출용 계정)의 주인을 레지스트리에서 찾아 **그 주인의** 목록을 본다.
///
///      지출 위임 caveat 묶음의 맨 끝, `BoundDelegatorEnforcer` 뒤에 둔다. 그러면 도장 없는 수신처는
///      앞의 `RecipientNotVerified`로, 도장은 있지만 등록하지 않은 수신처는 이 enforcer의
///      `RecipientNotAllowed`로 막힌다. 설계: docs/design/R1_AllowedRecipient.md
contract AllowedRecipientEnforcer is CaveatEnforcer {
    using ExecutionLib for bytes;

    /// @dev IERC20.transfer.selector. 다른 enforcer와 같은 방식으로 OZ를 import하지 않고 상수로 둔다.
    bytes4 private constant TRANSFER_SELECTOR = 0xa9059cbb;

    /// @notice 소유자당 수신처 상한
    uint256 public constant MAX_RECIPIENTS = 32;

    /// @notice 소유자 → 수신처 목록
    mapping(address owner => address[]) private _recipientsOf;
    /// @notice 소유자, 수신처 → _recipientsOf 배열 인덱스+1 (0 = 없음)
    mapping(address owner => mapping(address recipient => uint256)) private _recipientIndex;

    event RecipientAllowed(address indexed owner, address indexed recipient);
    event RecipientRemoved(address indexed owner, address indexed recipient);

    // ---- BoundDelegatorEnforcer와 같은 시그니처 ----
    error InvalidTermsLength(uint256 length);
    error InvalidExecutionLength(uint256 length);
    error InvalidContract(address target, address expected);
    error InvalidMethod(bytes4 selector);
    /// @dev 위임한 계정이 레지스트리상 어떤 주인에게도 바인딩되어 있지 않다
    error DelegatorNotBound(address delegator);

    // ---- 신규 ----
    error ZeroRecipient();
    error RecipientAlreadyAllowed(address owner, address recipient);
    error TooManyRecipients(uint256 max);
    /// @dev 목록에 없는 수신처 — 송금 검사와 삭제에서 같이 쓴다
    error RecipientNotAllowed(address owner, address recipient);

    // ---------- 목록 관리 (호출자 = 소유자) ----------

    /// @notice 호출자의 목록에 수신처를 추가한다. 수신처의 도장이나 코드 유무는 확인하지 않는다.
    function allowRecipient(address recipient) external {
        if (recipient == address(0)) revert ZeroRecipient();
        if (_recipientIndex[msg.sender][recipient] != 0) revert RecipientAlreadyAllowed(msg.sender, recipient);
        if (_recipientsOf[msg.sender].length >= MAX_RECIPIENTS) revert TooManyRecipients(MAX_RECIPIENTS);

        _recipientsOf[msg.sender].push(recipient);
        _recipientIndex[msg.sender][recipient] = _recipientsOf[msg.sender].length; // index+1

        emit RecipientAllowed(msg.sender, recipient);
    }

    /// @notice 호출자의 목록에서 수신처를 삭제한다. 끝의 원소를 빈자리로 옮기고 pop한다.
    function removeRecipient(address recipient) external {
        uint256 idx_ = _recipientIndex[msg.sender][recipient]; // index+1
        if (idx_ == 0) revert RecipientNotAllowed(msg.sender, recipient);

        uint256 last_ = _recipientsOf[msg.sender].length;
        if (idx_ != last_) {
            address moved_ = _recipientsOf[msg.sender][last_ - 1];
            _recipientsOf[msg.sender][idx_ - 1] = moved_;
            _recipientIndex[msg.sender][moved_] = idx_;
        }
        _recipientsOf[msg.sender].pop();
        delete _recipientIndex[msg.sender][recipient];

        emit RecipientRemoved(msg.sender, recipient);
    }

    // ---------- Views ----------

    function isAllowed(address owner, address recipient) external view returns (bool) {
        return _recipientIndex[owner][recipient] != 0;
    }

    function recipientsOf(address owner) external view returns (address[] memory) {
        return _recipientsOf[owner];
    }

    // ---------- 리딤 검사 ----------

    /// @param _terms `abi.encode(OwnerBindingRegistry registry, address token)`
    /// @param _delegator 위임한 지출용 계정 (주인에게 바인딩)
    function beforeHook(
        bytes calldata _terms,
        bytes calldata,
        ModeCode _mode,
        bytes calldata _executionCallData,
        bytes32,
        address _delegator,
        address
    ) public view override onlySingleCallTypeMode(_mode) onlyDefaultExecutionMode(_mode) {
        _enforce(_terms, _executionCallData, _delegator);
    }

    /// @dev 실행 형태 → 위임한 계정의 주인 → 주인의 목록 순서로 확인한다.
    ///      calldata 디코딩 변수는 스코프 블록에 가둬 수명을 줄인다 (stack too deep 회피).
    function _enforce(bytes calldata _terms, bytes calldata _executionCallData, address _delegator) internal view {
        (OwnerBindingRegistry registry_, address token_) = getTermsInfo(_terms);

        address to_;
        {
            (address target_,, bytes calldata callData_) = _executionCallData.decodeSingle();

            if (callData_.length != 68) revert InvalidExecutionLength(callData_.length);
            if (bytes4(callData_[0:4]) != TRANSFER_SELECTOR) revert InvalidMethod(bytes4(callData_[0:4]));
            if (target_ != token_) revert InvalidContract(target_, token_);

            to_ = address(bytes20(callData_[16:36]));
        }

        // 주인을 찾지 못하면 막는다. delegator 자신의 목록으로 대신 보지 않는다 —
        // 그러면 지출용 계정의 키로 자기 목록을 채워 검사를 통과할 수 있다.
        address owner_ = registry_.ownerOf(_delegator);
        if (owner_ == address(0)) revert DelegatorNotBound(_delegator);

        if (_recipientIndex[owner_][to_] == 0) revert RecipientNotAllowed(owner_, to_);
    }

    function getTermsInfo(bytes calldata _terms) public pure returns (OwnerBindingRegistry registry_, address token_) {
        if (_terms.length != 64) revert InvalidTermsLength(_terms.length);
        (address registryAddr_, address tokenAddr_) = abi.decode(_terms, (address, address));
        registry_ = OwnerBindingRegistry(registryAddr_);
        token_ = tokenAddr_;
    }
}
