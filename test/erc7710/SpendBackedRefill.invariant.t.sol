// SPDX-License-Identifier: MIT
pragma solidity 0.8.23;

import {CommonBase} from "forge-std/Base.sol";
import {StdUtils} from "forge-std/StdUtils.sol";
import {ModeLib} from "@erc7579/lib/ModeLib.sol";
import {ExecutionLib} from "@erc7579/lib/ExecutionLib.sol";
import {IDelegationManager} from "delegation-framework/src/interfaces/IDelegationManager.sol";
import {Delegation, ModeCode} from "delegation-framework/src/utils/Types.sol";

import {JipsaSettlementToken} from "../../src/JipsaSettlementToken.sol";
import {PaymentGate} from "../../src/PaymentGate.sol";
import {F11TestBase} from "./F11TestBase.sol";

/// @dev 위임 구조체는 storage로 복사할 수 없어 인코딩한 permissionContext로 들고 있는다.
///      막히는 호출도 정상 동작이므로 되돌려도 시퀀스를 끊지 않고, 성공 횟수만 센다.
contract SpendBackedRefillHandler is CommonBase, StdUtils {
    struct Config {
        IDelegationManager manager;
        JipsaSettlementToken token;
        PaymentGate payGate;
        address spending;
        address agent;
        address merchant;
        address thief;
        uint256 refillAmount;
        uint256 perTx;
        uint256 lastTimestamp;
        bytes refillContext;
        bytes spendContext;
        bytes gateContext;
    }

    Config internal cfg;
    uint256 internal now_;
    uint256 internal orderId;

    uint256 public spends;
    uint256 public gatePayments;
    uint256 public drains;
    uint256 public refills;

    constructor(Config memory cfg_) {
        cfg = cfg_;
        now_ = block.timestamp;
    }

    /// @dev 시퀀스 안에서 시간이 되돌아가지 않도록 매 호출 앞에서 맞춘다
    modifier atNow() {
        vm.warp(now_);
        _;
    }

    /// 에이전트의 정상 지출
    function spend(uint256 amount_) external atNow {
        amount_ = bound(amount_, 1, cfg.perTx);
        if (_redeem(cfg.agent, cfg.spendContext, cfg.merchant, amount_)) spends++;
    }

    /// 게이트 결제 — 에이전트 또는 지출용 계정 자신이 호출
    function payGate(uint256 amount_, bool bySpendingAccount_) external atNow {
        amount_ = bound(amount_, 1, cfg.perTx);
        vm.prank(bySpendingAccount_ ? cfg.spending : cfg.agent);
        try cfg.payGate.payDelegated(cfg.gateContext, address(cfg.token), amount_, bytes32(++orderId)) {
            gatePayments++;
        } catch {}
    }

    /// 지출용 계정 키의 직접 인출
    function drain(uint256 amount_) external atNow {
        uint256 balance_ = cfg.token.balanceOf(cfg.spending);
        if (balance_ == 0) return;
        amount_ = bound(amount_, 1, balance_);
        vm.prank(cfg.spending);
        if (cfg.token.transfer(cfg.thief, amount_)) drains++;
    }

    /// 누구나 실행하는 충전 시도. 실행자는 고정 목록에서 고른다 — 무작위 주소를 쓰면 포크 프로파일에서
    /// 주소마다 RPC를 조회해 요청 제한에 걸린다
    function refill(uint256 callerSeed_) external atNow {
        address[4] memory callers_ = [address(this), cfg.agent, cfg.spending, cfg.thief];
        if (_redeem(callers_[callerSeed_ % callers_.length], cfg.refillContext, cfg.spending, cfg.refillAmount)) {
            refills++;
        }
    }

    /// 시간 이동 (위임 만료 전까지)
    function warp(uint256 seconds_) external {
        now_ = _min(now_ + bound(seconds_, 1, 6 hours), cfg.lastTimestamp);
        vm.warp(now_);
    }

    function _min(uint256 a_, uint256 b_) private pure returns (uint256) {
        return a_ < b_ ? a_ : b_;
    }

    function _redeem(address caller_, bytes memory context_, address to_, uint256 amount_) private returns (bool ok_) {
        bytes[] memory contexts_ = new bytes[](1);
        contexts_[0] = context_;
        ModeCode[] memory modes_ = new ModeCode[](1);
        modes_[0] = ModeLib.encodeSimpleSingle();
        bytes[] memory execs_ = new bytes[](1);
        execs_[0] = ExecutionLib.encodeSingle(
            address(cfg.token), 0, abi.encodeWithSelector(cfg.token.transfer.selector, to_, amount_)
        );
        vm.prank(caller_);
        try cfg.manager.redeemDelegations(contexts_, modes_, execs_) {
            ok_ = true;
        } catch {}
    }
}

/// @notice 불변식 — docs/design/F1_1_SpendBackedRefill.md 5절 14번.
abstract contract SpendBackedRefillInvariantBase is F11TestBase {
    SpendBackedRefillHandler handler;
    bytes32 refillHash;
    bytes32[] approved;
    uint256 mainFunding;

    /// @dev 발급 시점의 지출용 계정 잔액 F0
    function _initialFloat() internal pure virtual returns (uint256);

    function setUp() public override {
        super.setUp();
        // 긴 시퀀스에서 메인 잔액이 먼저 바닥나 충전이 멈추지 않게 한다
        token.mint(main, 10 * FUNDING);
        mainFunding = token.balanceOf(main);
        token.mint(spending, _initialFloat());

        Delegation memory refill_ = _signRefill(
            _backedCaveats(_backedTerms(spending, REFILL, _initialFloat(), _approvedHashes()), PERIOD_CAP, HOUR, 3_000),
            0
        );
        refillHash = delegationManager.getDelegationHash(refill_);
        approved = _approvedHashes();

        handler = new SpendBackedRefillHandler(
            SpendBackedRefillHandler.Config({
                manager: IDelegationManager(address(delegationManager)),
                token: token,
                payGate: payGate,
                spending: spending,
                agent: agent,
                merchant: merchant,
                thief: thief,
                refillAmount: REFILL,
                perTx: SPEND_PER_TX,
                lastTimestamp: uint256(expiry) - 1,
                refillContext: _context(refill_),
                spendContext: _context(_spendDelegation()),
                gateContext: _context(_gateDelegation())
            })
        );
        targetContract(address(handler));
        targetSender(keeper); // 위와 같은 이유로 발신자도 고정한다
    }

    function _ledger() internal view returns (uint256 refilled_, uint256 spent_) {
        refilled_ = spendBacked.refilledMap(address(delegationManager), refillHash);
        for (uint256 i = 0; i < approved.length; i++) {
            spent_ += totalBudget.spentMap(address(delegationManager), approved[i]);
        }
    }

    /// @dev 충전이 한 번도 없었으면 F0만 클 수 있으므로 뺀다
    function invariant_14_RefillsStayBackedBySpend() public view {
        (uint256 refilled_, uint256 spent_) = _ledger();
        if (refilled_ == 0) return;
        assertLt(_initialFloat() + refilled_, spent_ + THRESHOLD + REFILL);
    }

    /// @dev 장부가 실제 돈과 맞는다: 충전 누계 = 성공한 충전 × R = 메인 유출
    function invariant_14_LedgerMatchesMainOutflow() public view {
        (uint256 refilled_,) = _ledger();
        assertEq(refilled_, handler.refills() * REFILL);
        assertEq(refilled_, mainFunding - token.balanceOf(main));
    }

    /// @dev 핸들러의 모든 동작이 실제로 성공할 수 있음을 확인한다 — 전부 되돌아가면 불변식이 공허하게 통과한다
    function test_14_HandlerActionsReachable() public {
        handler.spend(50e6);
        handler.payGate(50e6, false);
        handler.payGate(50e6, true);
        for (uint256 i = 0; i < 20 && handler.refills() < 2; i++) {
            handler.spend(SPEND_PER_TX);
            handler.refill(i);
            handler.warp(HOUR);
        }
        handler.drain(1);

        assertGt(handler.spends(), 0);
        assertGt(handler.gatePayments(), 0);
        assertGt(handler.drains(), 0);
        assertEq(handler.refills(), 2);
    }
}

/// @dev F0 < T
/// forge-config: default.invariant.runs = 128
/// forge-config: default.invariant.depth = 250
/// forge-config: fork.invariant.runs = 128
/// forge-config: fork.invariant.depth = 250
contract SpendBackedRefillInvariantTest is SpendBackedRefillInvariantBase {
    function _initialFloat() internal pure override returns (uint256) {
        return 200e6;
    }
}

/// @dev F0 > T + R — 승인된 지출이 충분히 쌓여야 첫 충전이 열린다
/// forge-config: default.invariant.runs = 128
/// forge-config: default.invariant.depth = 250
/// forge-config: fork.invariant.runs = 128
/// forge-config: fork.invariant.depth = 250
contract SpendBackedRefillLargeFloatInvariantTest is SpendBackedRefillInvariantBase {
    function _initialFloat() internal pure override returns (uint256) {
        return 1_000e6;
    }
}
