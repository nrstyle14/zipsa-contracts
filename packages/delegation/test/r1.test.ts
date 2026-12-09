import { describe, expect, it } from "vitest";
import { decodeEventLog, encodeEventTopics, encodeFunctionData, type Address, type Hex } from "viem";
import { ABI, ALLOWED_RECIPIENT_ABI } from "../src/abis.js";
import { ADDR, ADDR_F1, ADDR_R1, tkrw } from "../src/addresses.js";
import { allowedRecipientTerms, buildSpendCaveats } from "../src/caveats.js";
import { getDelegationHash, ROOT_AUTHORITY, type Caveat, type JipsaPolicy } from "../src/delegation.js";
import { decodeRevert, errorSelectors } from "../src/errors.js";

/**
 * R1 수신처 허용 목록 인코더·에러 해석.
 *
 * 기대값은 **Foundry `cast`로 뽑은 것**이다 — viem 출력을 다시 적은 스냅샷이 아니다.
 * `TERMS`와 같은 바이트열을 test/erc7710/AllowedRecipient.t.sol 의
 * `test_08_TermsMatchPackageEncoder`가 온체인 `getTermsInfo`로 디코딩한다.
 *
 * 재생성:
 *   cast abi-encode "f(address,address)" <bindingRegistry> <tKRW>
 *   cast sig "RecipientNotAllowed(address,address)"
 */
const TERMS =
  "0x0000000000000000000000006ef7f805fbcaa49cbfc11c861e2ec051549433c70000000000000000000000001e743c166faeeee5b840a471a6760535ae4076b0";

const SELECTORS = {
  RecipientNotAllowed: "0x28c539e8",
  RecipientAlreadyAllowed: "0x81103c8f",
  TooManyRecipients: "0x75d5334e",
  ZeroRecipient: "0xd27b4443",
  DelegatorNotBound: "0x0eab6995",
} as const satisfies Record<string, Hex>;

/**
 * 이 옵션을 추가하기 전(main `b13640e`)의 `buildSpendCaveats`로 만든 위임 해시.
 * 아래 `POLICY`·`START_DATE`·`delegator`·`salt`로 그 시점 소스를 실행해 얻었다.
 * 옵션이 꺼진 결과가 이 값과 다르면 기존 패스의 해시가 바뀐 것이다.
 */
const LEGACY_HASH = "0x2e7e710bd96b4533c207ecbc44738f6974fe78a598c27cb59b678dbac1dc0ea6";

const DELEGATOR = "0x1111111111111111111111111111111111111111" as const satisfies Address;
const START_DATE = 1_790_000_000n;
const POLICY: JipsaPolicy = {
  agent: "0x2222222222222222222222222222222222222222",
  perTxCap: tkrw(15),
  dailyCap: tkrw(60),
  totalBudget: tkrw(1_000),
  validUntil: 1_800_000_000,
  verifiedRecipientOnly: true,
  periodDuration: 3_600n,
};

/** 인자로 넘기는 경로(다른 체인·로컬 배포)를 확인하기 위한 테스트용 주소 */
const R1_ENFORCER = "0x000000000000000000000000000000000000a11c" as const satisfies Address;

function hashOf(caveats: Caveat[]): Hex {
  return getDelegationHash({
    delegate: POLICY.agent,
    delegator: DELEGATOR,
    authority: ROOT_AUTHORITY,
    caveats,
    salt: 7n,
    signature: "0x",
  });
}

describe("allowedRecipientTerms", () => {
  it("Solidity getTermsInfo 형식과 같다 (abi.encode(registry, token), 64바이트)", () => {
    const terms = allowedRecipientTerms(ADDR.bindingRegistry, ADDR.tKRW);
    expect(terms).toBe(TERMS);
    expect((terms.length - 2) / 2).toBe(64);
  });
});

describe("buildSpendCaveats — allowlistedRecipientsOnly", () => {
  it("꺼져 있으면 옵션 추가 전과 결과·해시가 같다", () => {
    const none = buildSpendCaveats(POLICY, START_DATE);
    const off = buildSpendCaveats(POLICY, START_DATE, undefined, { allowlistedRecipientsOnly: false });
    const offWithAddr = buildSpendCaveats(POLICY, START_DATE, undefined, {
      allowlistedRecipientsOnly: false,
      allowedRecipientEnforcer: R1_ENFORCER,
    });

    expect(none).toHaveLength(5);
    expect(off).toEqual(none);
    expect(offWithAddr).toEqual(none);
    expect(hashOf(none)).toBe(LEGACY_HASH);
    expect(hashOf(off)).toBe(LEGACY_HASH);
  });

  it("켜면 새 caveat이 BoundDelegator 뒤, 맨 끝에 붙는다", () => {
    const base = buildSpendCaveats(POLICY, START_DATE);
    const on = buildSpendCaveats(POLICY, START_DATE, undefined, {
      allowlistedRecipientsOnly: true,
      allowedRecipientEnforcer: R1_ENFORCER,
    });

    expect(on).toHaveLength(6);
    expect(on.slice(0, 5)).toEqual(base);
    expect(on[4]!.enforcer).toBe(ADDR_F1.boundDelegatorEnforcer);
    expect(on[5]).toEqual({ enforcer: R1_ENFORCER, terms: TERMS, args: "0x" });
    // caveat이 늘었으므로 위임 해시가 달라진다 (충전 위임도 다시 발급해야 하는 이유)
    expect(hashOf(on)).not.toBe(LEGACY_HASH);
  });

  it("주소가 없는데 켜면 예외를 던진다", () => {
    // ADDR_R1 값과 무관하게 — 배포 뒤 주소를 채워도 이 테스트는 그대로 돈다
    expect(() =>
      buildSpendCaveats(POLICY, START_DATE, undefined, {
        allowlistedRecipientsOnly: true,
        allowedRecipientEnforcer: undefined,
      }),
    ).toThrow(/allowedRecipientEnforcer/);
  });

  it("주소를 넘기지 않으면 ADDR_R1 값을 쓴다", () => {
    const build = () => buildSpendCaveats(POLICY, START_DATE, undefined, { allowlistedRecipientsOnly: true });
    if (ADDR_R1.allowedRecipientEnforcer) {
      expect(build()[5]!.enforcer).toBe(ADDR_R1.allowedRecipientEnforcer);
    } else {
      expect(build).toThrow(/allowedRecipientEnforcer/);
    }
  });
});

describe("ABI", () => {
  it("관리·조회 함수와 이벤트가 컨트랙트 ABI와 같다", () => {
    const owner = "0x3333333333333333333333333333333333333333" as const;
    const recipient = "0x4444444444444444444444444444444444444444" as const;
    for (const functionName of ["allowRecipient", "removeRecipient"] as const) {
      expect(encodeFunctionData({ abi: ALLOWED_RECIPIENT_ABI, functionName, args: [recipient] })).toBe(
        encodeFunctionData({ abi: ABI.allowedRecipientEnforcer, functionName, args: [recipient] }),
      );
    }
    expect(encodeFunctionData({ abi: ALLOWED_RECIPIENT_ABI, functionName: "isAllowed", args: [owner, recipient] })).toBe(
      encodeFunctionData({ abi: ABI.allowedRecipientEnforcer, functionName: "isAllowed", args: [owner, recipient] }),
    );
    expect(encodeFunctionData({ abi: ALLOWED_RECIPIENT_ABI, functionName: "recipientsOf", args: [owner] })).toBe(
      encodeFunctionData({ abi: ABI.allowedRecipientEnforcer, functionName: "recipientsOf", args: [owner] }),
    );

    for (const eventName of ["RecipientAllowed", "RecipientRemoved"] as const) {
      const topics = encodeEventTopics({ abi: ALLOWED_RECIPIENT_ABI, eventName, args: { owner, recipient } });
      expect(topics).toEqual(
        encodeEventTopics({ abi: ABI.allowedRecipientEnforcer, eventName, args: { owner, recipient } }),
      );
      const decoded = decodeEventLog({ abi: ALLOWED_RECIPIENT_ABI, topics: topics as [Hex, ...Hex[]], data: "0x" });
      expect(decoded.eventName).toBe(eventName);
      expect(decoded.args).toEqual({ owner: owner, recipient: recipient });
    }
  });
});

describe("에러 해석", () => {
  it("셀렉터가 cast sig 값과 같다", () => {
    const sel = errorSelectors();
    for (const [name, selector] of Object.entries(SELECTORS)) {
      expect(sel[name], name).toBe(selector);
    }
  });

  it("RecipientNotAllowed를 사람이 읽는 사유로 바꾼다", () => {
    const owner = "0x3333333333333333333333333333333333333333";
    const to = "0x4444444444444444444444444444444444444444";
    const data = `${SELECTORS.RecipientNotAllowed}${owner.slice(2).padStart(64, "0")}${to.slice(2).padStart(64, "0")}` as Hex;
    const decoded = decodeRevert(data);
    expect(decoded?.reason).toBe("RecipientNotAllowed");
    expect(decoded?.label).toBe("소유자가 등록하지 않은 수신처입니다");
    expect(decoded?.args?.map((a) => String(a).toLowerCase())).toEqual([owner, to]);
  });

  it("나머지 신규 에러에 문구가 있다", () => {
    expect(decodeRevert(`${SELECTORS.ZeroRecipient}` as Hex)?.label).toBe("0 주소는 수신처로 등록할 수 없습니다");
    expect(decodeRevert(`${SELECTORS.TooManyRecipients}${"20".padStart(64, "0")}` as Hex)?.label).toBe(
      "수신처 목록이 가득 찼습니다 (최대 32개)",
    );
    expect(
      decodeRevert(`${SELECTORS.RecipientAlreadyAllowed}${"33".repeat(20).padStart(64, "0")}${"44".repeat(20).padStart(64, "0")}` as Hex)?.reason,
    ).toBe("RecipientAlreadyAllowed");
    expect(decodeRevert(`${SELECTORS.DelegatorNotBound}${"11".repeat(20).padStart(64, "0")}` as Hex)?.reason).toBe("DelegatorNotBound");
  });
});
