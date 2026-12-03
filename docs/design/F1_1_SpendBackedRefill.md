# F1-1 지출 증명 기반 충전 — 설계

상태: **구현** — 브랜치 `feat/f1-1-spend-backed-refill` · 선행 설계: [`F1_Refill.md`](F1_Refill.md)

외부 보안 검토 전이다.

---

## 0. 요약

자동 충전에 조건을 하나 더 건다. **충전 누계가, 소유자가 승인한 위임으로 나간 지출 누계보다 기준 이상 앞서 있으면 충전하지 않는다.**

지출용 계정의 키가 침해되어도 메인 지갑에서 새는 돈은 시간과 무관하게 `기준 + 1회 충전량` 미만이다(조건은 3절, 예외는 4절).

## 1. F1의 한계

| 사실 | 근거 |
|---|---|
| 충전 조건은 "지출용 계정의 실제 잔액 < 기준"뿐 | `RefillThresholdEnforcer._enforce` |
| 충전은 누구나 실행할 수 있음 | 충전 위임의 수임자가 `ANY_DELEGATE` |
| 지출용 계정의 키를 가진 쪽은 잔액을 직접 빼서 조건을 스스로 만들 수 있음 | 지출용 계정은 7702 계정이라 루트 키로 일반 전송이 가능 |
| 손실을 묶는 것은 기간 한도뿐이고 기간마다 다시 열림 | `ERC20PeriodTransferEnforcer` |

결과: 지출용 계정의 키가 침해되면 손실은 `잔액 + 기간 한도 × 철회까지 걸린 기간 수`다.

---

## 2. 설계

### 2-1. 장부는 이미 체인에 있다

지출 위임과 게이트 위임에는 누적 총액 enforcer(프레임워크 원본 `ERC20TransferAmountEnforcer`)가 들어 있고, 이 컨트랙트는 위임 해시별 누적 지출을 공개 저장소에 적는다.

```solidity
mapping(address delegationManager => mapping(bytes32 delegationHash => uint256 amount)) public spentMap;
```

- 값은 `DelegationManager`가 그 위임을 실행할 때만 늘어난다. 첫 번째 키가 `msg.sender`라 다른 호출자는 다른 칸에 쓴다.
- 위임 해시는 수임자·위임자·authority·caveat·salt를 포함하고 서명은 포함하지 않는다. 지출용 계정의 키로 새 위임을 만들면 해시가 달라지므로 승인된 해시의 누계는 오르지 않는다.
- 승인된 위임은 수임자만 실행할 수 있다. 지출 위임은 에이전트, 게이트 위임은 결제 게이트다.
- 실행이 실패하면 리딤 전체가 되돌아가 누계 증가도 되돌아간다. 실패를 삼키는 try 모드는 누적 총액 enforcer가 거부한다.

따라서 새 장부 컨트랙트를 만들지 않는다. 지출·게이트 위임은 그대로 두고 충전 쪽 enforcer 하나만 추가한다.

### 2-2. `SpendBackedRefillEnforcer`

`RefillThresholdEnforcer`의 검사를 모두 유지하고 장부 조건을 더한다. 기존 컨트랙트는 고치지 않는다.

**terms** — 메인 지갑이 서명. `abi.encode`, 해시 n개일 때 `320 + 32n`바이트

| 필드 | 타입 | 뜻 |
|---|---|---|
| gate | address | 도장 확인 게이트 |
| registry | address | 주인 바인딩 레지스트리 |
| token | address | 충전 토큰 |
| spender | address | 지출용 계정 |
| threshold | uint256 | 기준 T |
| refillAmount | uint256 | 1회 충전량 R |
| spendLedger | address | `spentMap`을 가진 누적 총액 enforcer |
| initialFloat | uint256 | 발급 시점의 지출용 계정 잔액 F0 |
| spendHashes | bytes32[] | 승인한 지출·게이트 위임의 해시. 1~8개, 엄격한 오름차순(중복 방지) |

**상태**

```solidity
mapping(address delegationManager => mapping(bytes32 delegationHash => uint256 amount)) public refilledMap;
```

**검사 순서** (`beforeHook`, 상태를 쓰므로 view가 아님. `_redeemer` 미사용)

1. terms 형식 — 길이, `refillAmount != 0`, 해시 1~8개, 엄격한 오름차순
2. 실행 형태 — `token.transfer(spender, refillAmount)` 단일 호출, value 0
3. `registry.ownerOf(spender) == delegator`
4. `gate.isVerified(delegator)`
5. `token.balanceOf(spender) < T`
6. **장부 조건** — `S = Σ spentMap[msg.sender][hash_i]`, `Q = refilledMap[msg.sender][이 충전 위임의 해시]`. `F0 + Q >= S + T`이면 되돌린다
7. `refilledMap`에 `Q + R`을 적고 `Refilled` 이벤트를 낸다

5번은 "지금 돈이 모자란가", 6번은 "모자란 이유가 승인된 지출인가"를 본다. 지출용 계정의 키를 가진 쪽은 5번을 만들 수 있지만 승인된 지출 없이 6번을 만들 수 없다.

**신규 에러** — 나머지는 `RefillThresholdEnforcer`와 이름·인자가 같다.

| 에러 | 뜻 |
|---|---|
| `NoSpendDelegations()` | 해시가 0개 |
| `TooManySpendDelegations(uint256 count)` | 해시가 8개 초과 |
| `SpendHashesNotSorted()` | 오름차순이 아니거나 중복 |
| `LedgerQueryFailed(address spendLedger)` | `spentMap` 조회 실패 또는 반환 길이 부족 |
| `LedgerFloatNotBelowThreshold(uint256 initialFloat, uint256 refilled, uint256 spent, uint256 threshold)` | 충전이 승인된 지출보다 기준 이상 앞섬 |

### 2-3. 충전 위임 caveat 묶음

① `TimestampEnforcer` ② **`SpendBackedRefillEnforcer`** ③ `ERC20PeriodTransferEnforcer` ④ `LimitedCallsEnforcer`

기간 한도와 총 횟수는 F1과 같이 유지한다. ③④에서 막히면 ②가 쓴 `refilledMap`도 함께 되돌아간다.

### 2-4. 발급 규칙

- 지출 위임과 게이트 위임을 먼저 만들어 해시를 계산하고, 그 해시와 지출용 계정의 현재 잔액을 넣어 충전 위임을 만든 뒤 서명한다. 해시에 서명이 들어가지 않으므로 서명 전에 계산할 수 있다.
- **재발급할 때는 세 위임을 모두 새 salt로 만든다.** 충전 위임만 다시 서명하면 `Q`는 0에서 시작하는데 `S`에는 지난 지출이 남아, 그만큼 충전 여유가 생긴다. 이전 충전 위임은 메인 지갑이 `disableDelegation`으로 끈다.
- 철회할 때는 지출용 계정의 두 위임에 더해 메인 지갑의 충전 위임도 끈다.
- 승인하는 위임에는 같은 토큰의 누적 총액 caveat이 정확히 하나 있어야 한다. 없으면 지출이 장부에 남지 않고, 둘이면 한 번의 지출이 두 번 적힌다.
- 승인하는 위임의 수임자는 지출용 계정 자신이나 `ANY_DELEGATE`일 수 없다. 그러면 지출용 계정의 키만으로 자기 자신에게 송금해 지출 누계를 올릴 수 있다.

---

## 3. 손실 상한

기호: T 기준, R 1회 충전량, F0 발급 시 잔액, S 승인된 지출 누계, Q 충전 누계.

| 구분 | F1 | F1-1 |
|---|---|---|
| 불변식 | 없음 | 충전 직후 항상 `F0 + Q < S + T + R` |
| 메인 지갑 유출 누계 | ≤ 기간 한도 × 기간 수 | `Q < S + T + R − F0` |
| 지출용 계정 키 침해 시 손실 | 잔액 + 기간 한도 × 철회까지 걸린 기간 수 | **< T + R** (시간 무관). 아래 예외 참고 |
| 에이전트 키와 지출 위임 침해 시 손실 | 지출 위임 한도 | 지출 위임 한도 (변화 없음) |
| 지출·게이트 위임 철회 뒤 | 충전이 계속됨 | 승인된 지출이 멈추므로 충전도 T + R 안에서 멈춤 |
| 남아 있는 옛 충전 위임 | 장마다 기간 한도가 따로 열림 | 장마다 T + R 미만 |

키 침해 시 손실이 T + R 미만인 이유: 그때까지의 흐름이 정상이었다면 잔액은 `b = F0 + Q − S`다. 이후 충전은 `F0 + Q < S + T`인 동안만 통과하므로 추가 충전 합계는 b < T일 때 `R × ⌈(T − b) / R⌉`, b ≥ T일 때 0이다. 정상 흐름에서 충전이 한 번이라도 있었으면 b < T + R이므로 합계도 T + R 미만이다.

예외: T + R 이상의 잔액이 있는 계정에 발급했거나 외부에서 따로 입금된 돈이 있으면, 지출용 계정에 이미 있던 그 돈도 함께 잃는다.

---

## 4. 남는 위험

| 위험 | 내용 | 대응 |
|---|---|---|
| 게이트를 통한 소모 | 지출용 계정 자신도 주인에게 바인딩된 주소라, 그 키를 가진 쪽이 `PaymentGate.payDelegated`를 직접 호출할 수 있다. 이 지출은 승인된 지출로 적히므로 충전이 다시 열린다. 돈은 호출자가 아니라 게이트의 고정 수신처로 가고, 게이트 위임 한도와 충전 기간 한도 안에서 이어진다 | 수신처로만 간다는 것을 테스트로 고정. 게이트는 이번에 바꾸지 않는다 |
| 메인 지갑의 키 | 메인 지갑의 키가 침해되면 이 구조로는 막지 못한다 | 범위 밖 |
| 7702 지정자 교체 | 지출용 계정의 키를 가진 쪽은 계정 구현을 바꿔 실행을 하지 않고 성공한 척할 수 있다. 지출 위임은 에이전트만 실행할 수 있고 결제 게이트는 수신처 입금액을 직접 확인하므로, 이 키만으로는 승인된 누계를 공짜로 올리지 못한다. 에이전트 키까지 침해되면 지출 위임 한도만큼 누계를 올릴 수 있어 손실이 그 한도만큼 늘어난다 | 테스트하지 않음(프레임워크 범위). 수신처가 같은 게이트를 둘 이상 승인하지 않는다 — 입금 한 번이 두 번 세어질 수 있다 |
| 발급 실수 | 다른 계정의 위임 해시를 넣거나 `initialFloat`를 실제보다 작게 넣으면 여유가 커진다 | `packages/delegation`이 해시를 직접 계산하고 위임자와 누적 총액 caveat을 확인한다. `initialFloat`는 발급하는 쪽이 체인에서 읽어 넣는다 |
| 외부 입금 | 누군가 지출용 계정에 입금하고 그것이 정상 지출되면 그만큼 충전 여유가 생긴다 | 받은 만큼 채우는 것이므로 주인의 순손실은 없다 |
| 장부 의존 | `spentMap`을 읽지 못하면 충전이 멈춘다 | 멈추는 쪽으로 실패한다 |
| 가스 | 충전마다 저장소 읽기(해시 수만큼)와 쓰기 1회가 늘어난다 | `test_15_*` 로 측정 |

---

## 5. 테스트

막히는 경우는 "조건이 맞으면 통과"하는 대조 경우와 쌍으로 둔다.

| # | 경우 | 기대 |
|---|---|---|
| 1 | 실제 잔액 < T, 장부 여유 있음 | 충전 통과, `refilledMap` 증가 |
| 2 | 지출용 계정 키로 잔액을 직접 빼고 충전 반복 | `LedgerFloatNotBelowThreshold`. 메인 유출 − 승인 지출 < T + R |
| 3 | 2번을 48개 기간 창에 걸쳐 반복 | 창 수와 무관하게 같은 상한. 대조군 `RefillThresholdEnforcer`는 창 수에 비례해 늘어남 |
| 4 | 지출 위임으로 지출한 뒤 | 그만큼 충전이 다시 열림 |
| 5 | 게이트 위임으로 결제한 뒤 | 그만큼 충전이 다시 열림 |
| 6 | 지출용 계정 키로 새 위임을 만들어 전송 | 승인된 해시가 아니므로 충전 여유 없음 |
| 7 | terms: 해시 0개 / 9개 / 중복 / 내림차순 / 길이 오류 / `refillAmount` 0 | 각각 해당 에러 |
| 8 | 잔액이 있는 계정에 발급 | 공짜 여유 없음. 직접 빼면 T + R 안에서 멈춤 |
| 9 | 낯선 주소가 `beforeHook`을 직접 호출 | 진짜 매니저의 `refilledMap`은 그대로 |
| 10 | F1 충전 검사 전부를 새 enforcer로 | 같은 에러, 같은 결과 |
| 11 | 침해된 에이전트가 한 거래에 [지출, 충전, 지출, 충전…] | 지출 위임 한도와 충전 기간 한도 안 |
| 12 | 지출·게이트 위임을 끈 뒤 | 충전이 T + R 안에서 멈춤 |
| 13 | 지출용 계정이 결제 게이트를 직접 호출 | 돈이 고정 수신처로만 감 |
| 14 | 불변식: 지출·결제·직접 인출·충전·시간 이동을 무작위로 섞음 | 충전이 있었다면 항상 `F0 + Q < S + T + R` |
| 15 | 가스: 충전 1회 | 기존 enforcer와 비교 |

파일: `test/erc7710/SpendBackedRefill.t.sol`(1, 4~10, 12, 15), `SpendBackedRefillScenario.t.sol`(2, 3, 11, 13), `SpendBackedRefill.invariant.t.sol`(14)
