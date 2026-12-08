# R1 수신처 허용 목록 — 설계

상태: **구현** — 브랜치 `feat/r1-allowed-recipient` · 관련 설계: [`F1_Refill.md`](F1_Refill.md), [`F1_1_SpendBackedRefill.md`](F1_1_SpendBackedRefill.md)

외부 보안 검토 전이다.

---

## 0. 요약

지출 위임에 caveat을 하나 더한다. **에이전트의 직접 송금은 소유자가 등록한 수신처로만 나간다.**

- 새 컨트랙트는 `AllowedRecipientEnforcer` 하나다. 소유자별 수신처 목록을 보관하고, 리딤 시점에 송금 대상이 그 목록 안에 있는지 확인한다.
- 목록의 열쇠는 소유자 주소다. 메인 지갑의 키로만 바꿀 수 있고, 지출용 계정이나 에이전트가 자기 이름으로 등록해도 효과가 없다.
- 등록과 삭제는 트랜잭션 한 번이고 바로 적용된다. 위임을 다시 발급하지 않는다.
- 기존 컨트랙트는 고치지 않는다. 이 caveat이 없는 기존 지출 위임은 지금처럼 동작한다.

## 1. 빈 곳

지출 위임(지출용 계정 → 에이전트)의 caveat은 순서대로 다음과 같다.

① `TimestampEnforcer` ② `JipsaPerTxCapEnforcer` ③ `ERC20PeriodTransferEnforcer` ④ `ERC20TransferAmountEnforcer` ⑤ `BoundDelegatorEnforcer`

⑤는 수신처의 도장, 지출용 계정의 바인딩, 에이전트의 바인딩, 소유자의 도장을 확인한다.

| 사실 | 근거 |
|---|---|
| 수신처 검사는 "도장이 있는가"뿐 | `BoundDelegatorEnforcer._enforce` 1번 |
| 금액 검사는 건당·기간·누적 한도뿐 | ②③④ |

결과: **도장이 있는 주소라면 어디로든 한도 안에서 나간다.** 에이전트가 속아서 소유자가 모르는, 도장 있는 주소로 보내려 해도 체인은 막지 않는다.

---

## 2. 설계

### 2-1. `AllowedRecipientEnforcer`

`src/enforcers/AllowedRecipientEnforcer.sol` 하나에 목록과 검사를 같이 둔다.

**목록 관리** — 호출자(`msg.sender`)가 곧 소유자다.

| 함수 | 동작 |
|---|---|
| `allowRecipient(address recipient)` | 호출자의 목록에 추가. 0 주소, 이미 있는 주소, 상한 초과는 되돌린다 |
| `removeRecipient(address recipient)` | 호출자의 목록에서 삭제. 없는 주소는 되돌린다 |
| `isAllowed(address owner, address recipient)` | 조회 |
| `recipientsOf(address owner)` | 목록 전체 조회. 화면은 이것을 읽으므로 서버가 주소를 보관할 필요가 없다 |

- 소유자당 상한은 `MAX_RECIPIENTS = 32`개다.
- 배열과 인덱스(index+1)는 `OwnerBindingRegistry`의 `_agentsOf`·`_agentIndex`와 같은 방식이다. 삭제는 끝의 원소를 빈자리로 옮기고 `pop`한다.
- 이벤트: `RecipientAllowed(owner, recipient)`, `RecipientRemoved(owner, recipient)`.
- 등록할 때 수신처의 도장이나 코드 유무는 확인하지 않는다. 도장이 없는 주소도 등록은 되고, 송금은 기존 도장 검사에서 막힌다.

| 에러 | 뜻 |
|---|---|
| `ZeroRecipient()` | 0 주소 등록 |
| `RecipientAlreadyAllowed(address owner, address recipient)` | 이미 등록됨 |
| `TooManyRecipients(uint256 max)` | 목록이 가득 참 |
| `RecipientNotAllowed(address owner, address recipient)` | 목록에 없는 주소를 삭제하거나 그 주소로 송금 |

**리딤 검사** (`beforeHook`, `view`, 단일 호출·기본 실행 모드만)

terms: `abi.encode(address registry, address token)`, 64바이트.

1. terms 길이가 64가 아니면 `InvalidTermsLength(length)`
2. 실행이 `token.transfer(to, amount)` 한 건인지 — calldata 길이 68(`InvalidExecutionLength`), 셀렉터(`InvalidMethod`), 대상 컨트랙트(`InvalidContract`). 에러 이름과 인자는 `BoundDelegatorEnforcer`와 같다
3. `owner = registry.ownerOf(delegator)`. 0이면 `DelegatorNotBound(delegator)`
4. `to`가 `owner`의 목록에 없으면 `RecipientNotAllowed(owner, to)`

주인을 찾지 못했을 때 위임한 계정 자신의 목록으로 대신 보는 경로는 두지 않는다. 그 경로가 있으면 지출용 계정의 키로 자기 목록을 채워 검사를 통과할 수 있다.

### 2-2. caveat 순서와 차단 사유

새 caveat은 지출 위임의 맨 끝, `BoundDelegatorEnforcer` 뒤에 둔다.

① Timestamp ② JipsaPerTxCap ③ ERC20PeriodTransfer ④ ERC20TransferAmount ⑤ BoundDelegator ⑥ **AllowedRecipient**

caveat은 배열 순서대로 실행되므로 차단 사유가 이렇게 갈린다.

| 수신처 | 등록 | 도장 | 결과 |
|---|---|---|---|
| 등록했고 도장 있음 | O | O | 송금 |
| 등록했지만 도장 없음 | O | X | `RecipientNotVerified` (⑤) |
| 도장은 있지만 등록 안 함 | X | O | `RecipientNotAllowed` (⑥) |
| 둘 다 없음 | X | X | `RecipientNotVerified` (⑤가 먼저) |

⑥에서 막히면 리딤 전체가 되돌아가므로 ③④가 쓴 기간 사용량과 누적 지출도 남지 않는다.

결제 게이트로 나가는 결제는 별도의 게이트 위임을 쓰므로 이 목록과 무관하다. 게이트의 받는 주소는 생성자에서 고정되어 있다.

### 2-3. 지켜 주는 것과 아닌 것

| 상황 | 결과 |
|---|---|
| 에이전트가 속아서 등록하지 않은 주소로 보내려 함 | 체인이 차단 |
| 에이전트 키나 지출 위임이 유출돼 다른 곳으로 보내려 함 | 체인이 차단 (등록된 주소로만 나감) |
| 지출용 계정이나 에이전트가 자기 이름으로 수신처를 등록 | 효과 없음. 목록은 소유자 주소 기준 |
| 지출용 계정이 스스로 바인딩을 풀어 검사를 피하려 함 | 불가. 바인딩 해지는 소유자만 할 수 있고, 풀리면 `DelegatorNotBound`로 막힘 |
| **지출용 계정의 키가 침해됨** | **막지 못함.** 그 키로는 위임을 거치지 않고 직접 보낼 수 있다. 손실은 지출용 계정 잔액과 지출 증명 기반 충전(F1-1)의 여유까지 |
| **메인 지갑의 키가 침해됨** | **막지 못함.** 목록을 바꿀 수 있다 |
| 소유자가 속아서 나쁜 주소를 직접 등록 | 막지 못함. 등록은 바로 적용된다. 대기 시간과 알림은 이후 과제 |
| 결제 게이트로 나가는 결제 | 이 목록과 무관. 게이트의 받는 주소가 고정이고, 게이트마다 따로 위임에 서명한다 |

수신처 목록은 체인에 공개된다. 공개가 문제가 되는 환경에서는 목록의 요약값만 올리는 설계를 따로 검토해야 한다.

### 2-4. 발급 규칙

- 지출 위임을 만들 때 `buildSpendCaveats`의 `allowlistedRecipientsOnly`를 켜면 ⑥이 맨 끝에 붙는다. 끄면(기본) 결과가 이전과 완전히 같다.
- caveat이 하나 늘면 위임 해시가 달라진다. 지출 증명 기반 충전 위임은 지출 위임의 해시를 담으므로, 지출 위임을 새로 발급하면 충전 위임도 새 해시로 다시 발급한다.
- 목록이 비어 있으면 ⑥이 있는 지출 위임의 직접 송금은 전부 막힌다. 결제 게이트 결제는 그대로 된다.

---

## 3. 테스트

막히는 경우는 "조건이 맞으면 통과"하는 대조 경우와 쌍으로 둔다.

**검사** — `test/erc7710/AllowedRecipient.t.sol`

| # | 경우 | 기대 |
|---|---|---|
| 1 | 등록한 수신처 / 등록하지 않은 수신처 | 통과 / `RecipientNotAllowed(owner, to)` |
| 2 | 지출용 계정이 자기 이름으로 등록한 주소 | 막힘 |
| 3 | 에이전트가 자기 이름으로 등록한 주소 | 막힘 |
| 4 | 다른 소유자의 목록에 있는 주소 | 막힘 |
| 5 | 삭제 뒤 리딤 / 다시 등록 뒤 리딤 | 막힘 / 통과 |
| 6 | 위임한 계정이 바인딩되어 있지 않음 | `DelegatorNotBound` |
| 7 | `transfer`가 아닌 호출, 다른 토큰, 길이가 다른 calldata | 각각 `InvalidMethod`, `InvalidContract`, `InvalidExecutionLength` |
| 8 | terms 길이가 64가 아님 | `InvalidTermsLength` |
| 9 | 배치 실행 모드, 기본이 아닌 실행 모드 | 막힘 |

**목록 관리** — `test/erc7710/AllowedRecipient.t.sol`, `test/erc7710/AllowedRecipient.fuzz.t.sol`

| # | 경우 | 기대 |
|---|---|---|
| 10 | 추가, 삭제, `recipientsOf`, `isAllowed` | 서로 일치. 가운데 것을 지워도 나머지 유지 |
| 11 | 0 주소, 중복 추가, 없는 주소 삭제, 상한(32) 초과 | 각각의 에러로 되돌림 |
| 12 | 이벤트 | 소유자와 수신처를 담아 나옴 |
| 13 | 임의 순서의 추가·삭제 (fuzz) | `recipientsOf`와 `isAllowed`가 항상 일치 |

**전체 묶음** — 실제 지출 위임의 caveat 전부 + ⑥. `test/erc7710/AllowedRecipientScenario.t.sol`, 17번은 `AllowedRecipient.t.sol`

| # | 경우 | 기대 |
|---|---|---|
| 14 | 2-2절 표의 네 줄 | 표와 같은 결과. 넷째 줄이 `RecipientNotVerified`인 것이 순서의 증명 |
| 15 | 목록이 빈 상태의 결제 게이트 결제 | 통과 |
| 16 | 소유자가 지출용 계정의 바인딩을 해지 / 지출용 계정이 스스로 해지 시도 | 리딤이 막힘 / `NotOwnerOfAgent` |
| 17 | ⑥이 없는 기존 지출 위임 | 등록하지 않은 도장 있는 주소로도 지금처럼 송금 |
