import { parseAbi, type Abi } from "viem";
import delegationManager from "../abi/DelegationManager.json" with { type: "json" };
import dojangCaveatEnforcer from "../abi/DojangCaveatEnforcer.json" with { type: "json" };
import dojangVerifiedGate from "../abi/DojangVerifiedGate.json" with { type: "json" };
import erc20PeriodTransferEnforcer from "../abi/ERC20PeriodTransferEnforcer.json" with { type: "json" };
import erc20TransferAmountEnforcer from "../abi/ERC20TransferAmountEnforcer.json" with { type: "json" };
import jipsaPerTxCapEnforcer from "../abi/JipsaPerTxCapEnforcer.json" with { type: "json" };
import jipsaSettlementToken from "../abi/JipsaSettlementToken.json" with { type: "json" };
import ownerBindingRegistry from "../abi/OwnerBindingRegistry.json" with { type: "json" };
import refillThresholdEnforcer from "../abi/RefillThresholdEnforcer.json" with { type: "json" };
import spendBackedRefillEnforcer from "../abi/SpendBackedRefillEnforcer.json" with { type: "json" };
import boundDelegatorEnforcer from "../abi/BoundDelegatorEnforcer.json" with { type: "json" };
import paymentGate from "../abi/PaymentGate.json" with { type: "json" };
import allowedRecipientEnforcer from "../abi/AllowedRecipientEnforcer.json" with { type: "json" };

/**
 * `forge inspect <컨트랙트> abi` 로 생성한 ABI.
 *
 * 재생성 (컨트랙트 인터페이스가 바뀌었을 때):
 *   forge inspect OwnerBindingRegistry abi --json > packages/delegation/abi/OwnerBindingRegistry.json
 */
export const ABI = {
  delegationManager: delegationManager as Abi,
  dojangCaveatEnforcer: dojangCaveatEnforcer as Abi,
  dojangVerifiedGate: dojangVerifiedGate as Abi,
  erc20PeriodTransferEnforcer: erc20PeriodTransferEnforcer as Abi,
  erc20TransferAmountEnforcer: erc20TransferAmountEnforcer as Abi,
  jipsaPerTxCapEnforcer: jipsaPerTxCapEnforcer as Abi,
  tKRW: jipsaSettlementToken as Abi,
  ownerBindingRegistry: ownerBindingRegistry as Abi,
  refillThresholdEnforcer: refillThresholdEnforcer as Abi,
  spendBackedRefillEnforcer: spendBackedRefillEnforcer as Abi,
  boundDelegatorEnforcer: boundDelegatorEnforcer as Abi,
  paymentGate: paymentGate as Abi,
  allowedRecipientEnforcer: allowedRecipientEnforcer as Abi,
} as const;

/**
 * 충전 장부 조회용 ABI — 둘 다 키가 `(DelegationManager 주소, 위임 해시)`다.
 *
 * - `refilledMap`: `SpendBackedRefillEnforcer` — 충전 위임의 충전 누계
 * - `spentMap`: `ERC20TransferAmountEnforcer` — 지출·게이트 위임의 지출 누계
 */
export const REFILL_LEDGER_ABI = parseAbi([
  "function refilledMap(address delegationManager, bytes32 delegationHash) view returns (uint256)",
  "function spentMap(address delegationManager, bytes32 delegationHash) view returns (uint256)",
]);

/**
 * 수신처 허용 목록 관리·조회 ABI — `AllowedRecipientEnforcer`.
 *
 * 등록·삭제는 **소유자(메인 지갑)가 직접** 보낸다. 목록의 열쇠가 `msg.sender`라서
 * 다른 주소가 보내면 그 주소의 목록이 바뀔 뿐 검사에는 쓰이지 않는다.
 */
export const ALLOWED_RECIPIENT_ABI = parseAbi([
  "function allowRecipient(address recipient)",
  "function removeRecipient(address recipient)",
  "function isAllowed(address owner, address recipient) view returns (bool)",
  "function recipientsOf(address owner) view returns (address[])",
  "event RecipientAllowed(address indexed owner, address indexed recipient)",
  "event RecipientRemoved(address indexed owner, address indexed recipient)",
]);
