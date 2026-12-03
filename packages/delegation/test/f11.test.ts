import { describe, expect, it } from "vitest";
import type { Address, Hex } from "viem";
import { REFILL_LEDGER_ABI, ABI } from "../src/abis.js";
import { ADDR, DEMO, tkrw } from "../src/addresses.js";
import {
  ANY_DELEGATE,
  buildGateCaveats,
  buildSpendBackedRefillCaveats,
  buildSpendCaveats,
  initialFloatFromChain,
  limitedCallsTerms,
  periodTransferTerms,
  spendBackedRefillTerms,
  type F1EnforcerAddresses,
  type RefillPolicy,
} from "../src/caveats.js";
import { getDelegationHash, ROOT_AUTHORITY, type Caveat, type Delegation } from "../src/delegation.js";
import { decodeRevert, errorSelectors } from "../src/errors.js";

/**
 * F1-1 지출 증명 기반 충전 인코더·에러 해석.
 *
 * 기대값은 **Foundry `cast`로 뽑은 것**이다 — viem 출력을 다시 적은 스냅샷이 아니다.
 * `TERMS`와 같은 바이트열을 test/erc7710/SpendBackedRefill.t.sol 의
 * `test_07_TermsMatchPackageEncoder`가 온체인 `getTermsInfo`로 디코딩한다.
 *
 * 재생성:
 *   cast abi-encode "f(address,address,address,address,uint256,uint256,address,uint256,bytes32[])" \
 *     <dojangGate> <bindingRegistry> <tKRW> 0x1111111111111111111111111111111111111111 \
 *     30000000 40000000 <erc20TransferAmountEnforcer> 12500000 "[0x11…11,0x22…22]"
 *   cast sig "LedgerFloatNotBelowThreshold(uint256,uint256,uint256,uint256)"
 */
const TERMS =
  "0x000000000000000000000000d13ae574e53f2d14f71411383cceec9c16529fc30000000000000000000000006ef7f805fbcaa49cbfc11c861e2ec051549433c70000000000000000000000001e743c166faeeee5b840a471a6760535ae4076b000000000000000000000000011111111111111111111111111111111111111110000000000000000000000000000000000000000000000000000000001c9c3800000000000000000000000000000000000000000000000000000000002625a000000000000000000000000004cc2931c6db25aaaa6360b802b7987f2a39ef5590000000000000000000000000000000000000000000000000000000000bebc200000000000000000000000000000000000000000000000000000000000000120000000000000000000000000000000000000000000000000000000000000000211111111111111111111111111111111111111111111111111111111111111112222222222222222222222222222222222222222222222222222222222222222";

const SPENDER = "0x1111111111111111111111111111111111111111" as const satisfies Address;
const H1: Hex = `0x${"11".repeat(32)}`;
const H2: Hex = `0x${"22".repeat(32)}`;
const START_DATE = 1_790_000_000n;
const VALID_UNTIL = 1_800_000_000;

/** 인자로 넘기는 경로(다른 체인·로컬 배포)를 확인하기 위한 테스트용 주소 */
const F1: Partial<F1EnforcerAddresses> = {
  spendBackedRefillEnforcer: "0x000000000000000000000000000000000000f111",
  limitedCallsEnforcer: "0x000000000000000000000000000000000000F103",
};

const REFILL: RefillPolicy = {
  spender: SPENDER,
  threshold: tkrw(30),
  refillAmount: tkrw(40),
  periodCap: tkrw(120),
  periodDuration: 3_600n,
  maxRefills: 5n,
  validUntil: VALID_UNTIL,
};

function delegation(delegate: Address, caveats: Caveat[], delegator: Address = SPENDER): Delegation {
  return { delegate, delegator, authority: ROOT_AUTHORITY, caveats, salt: 7n, signature: "0x" };
}

const SPEND = delegation(
  DEMO.agent,
  buildSpendCaveats(
    {
      totalBudget: tkrw(50_000),
      perTxCap: tkrw(15),
      dailyCap: tkrw(200),
      validUntil: VALID_UNTIL,
      verifiedRecipientOnly: true,
      agent: DEMO.agent,
    },
    START_DATE,
  ),
);
const GATE = delegation(
  "0xF188B4261CC1AA1491a234Ebc5c7E4E9854f0d38",
  buildGateCaveats(
    { perTxCap: tkrw(15), periodCap: tkrw(200), totalBudget: tkrw(50_000), validUntil: VALID_UNTIL },
    undefined,
    START_DATE,
  ),
);

const encode = (hashes: readonly Hex[], initialFloat = tkrw(12.5)) =>
  spendBackedRefillTerms(
    ADDR.dojangGate,
    ADDR.bindingRegistry,
    ADDR.tKRW,
    SPENDER,
    tkrw(30),
    tkrw(40),
    ADDR.erc20TransferAmountEnforcer,
    initialFloat,
    hashes,
  );

describe("spendBackedRefillTerms", () => {
  it("온체인 getTermsInfo가 읽는 바이트열과 같다 (cast 기준값)", () => {
    expect(encode([H1, H2])).toBe(TERMS);
    expect((TERMS.length - 2) / 2).toBe(320 + 32 * 2);
  });

  it("해시를 오름차순으로 정렬하고 중복을 없앤다 (대소문자가 달라도 같은 해시)", () => {
    expect(encode([H2, H1, H2])).toBe(TERMS);

    const upper: Hex = `0x${"AB".repeat(32)}`;
    const lower: Hex = `0x${"ab".repeat(32)}`;
    expect(encode([upper, lower])).toBe(encode([lower]));
    // 대문자 A~F가 섞여도 숫자 순서를 지킨다 (문자 코드로는 "B" < "a")
    const a: Hex = `0x${"aa".repeat(32)}`;
    const b: Hex = `0x${"BB".repeat(32)}`;
    expect(encode([b, a])).toBe(encode([a, b.toLowerCase() as Hex]));
  });

  it("해시가 0개이거나 8개를 넘으면 거부한다", () => {
    const n = (count: number) => Array.from({ length: count }, (_, i): Hex => `0x${(i + 1).toString(16).padStart(64, "0")}`);
    expect(() => encode([])).toThrow(/1~8개/);
    expect(() => encode(n(9))).toThrow(/1~8개/);
    expect(() => encode(n(8))).not.toThrow();
  });
});

describe("buildSpendBackedRefillCaveats", () => {
  const build = (ds: readonly Delegation[]) => buildSpendBackedRefillCaveats(REFILL, ds, tkrw(12.5), START_DATE, F1);

  it("순서: Timestamp → SpendBackedRefill → Period → LimitedCalls", () => {
    const c = build([SPEND, GATE]);
    expect(c.map((x) => x.enforcer)).toEqual([
      ADDR.timestampEnforcer,
      F1.spendBackedRefillEnforcer,
      ADDR.periodTransferEnforcer,
      F1.limitedCallsEnforcer,
    ]);
    expect(c[1]!.terms).toBe(encode([getDelegationHash(SPEND), getDelegationHash(GATE)]));
    expect(c[2]!.terms).toBe(periodTransferTerms(ADDR.tKRW, tkrw(120), START_DATE, 3_600n));
    expect(c[3]!.terms).toBe(limitedCallsTerms(5n));
  });

  it("서명 전후의 위임이 같은 terms를 만든다", () => {
    expect(build([{ ...SPEND, signature: "0x1234" }])).toEqual(build([SPEND]));
  });

  it("threshold가 0이면 거부한다 (충전이 한 번도 통과할 수 없다)", () => {
    expect(() => buildSpendBackedRefillCaveats({ ...REFILL, threshold: 0n }, [SPEND], 0n, START_DATE, F1)).toThrow(
      /threshold/,
    );
  });

  it("누적 총액 caveat이 없는 위임은 거부한다", () => {
    const noLedger = {
      ...SPEND,
      caveats: SPEND.caveats.filter((c) => c.enforcer !== ADDR.erc20TransferAmountEnforcer),
    };
    expect(() => build([GATE, noLedger])).toThrow(/erc20TransferAmountEnforcer/);
  });

  it("누적 총액 caveat이 둘이거나 다른 토큰이면 거부한다 (지출이 잘못 세어진다)", () => {
    const ledger = SPEND.caveats.find((c) => c.enforcer === ADDR.erc20TransferAmountEnforcer)!;
    const twice = { ...SPEND, caveats: [...SPEND.caveats, ledger] };
    expect(() => build([twice])).toThrow(/정확히 하나/);

    const otherToken = {
      ...SPEND,
      caveats: SPEND.caveats.map((c) => (c === ledger ? { ...c, terms: `0x${"33".repeat(52)}` as Hex } : c)),
    };
    expect(() => build([otherToken])).toThrow(/충전 토큰/);
  });

  it("delegator가 policy.spender가 아니거나, 지출용 계정이 스스로 실행할 수 있는 위임은 거부한다", () => {
    expect(() => build([SPEND, delegation(DEMO.agent, SPEND.caveats, DEMO.owner)])).toThrow(/policy\.spender/);
    expect(() => build([delegation(SPENDER, SPEND.caveats)])).toThrow(/ANY_DELEGATE/);
    expect(() => build([delegation(ANY_DELEGATE, SPEND.caveats)])).toThrow(/ANY_DELEGATE/);
    expect(() => build([{ ...SPEND, authority: H1 }])).toThrow(/루트 위임/);
  });

  it("주소를 넘기지 않으면 ADDR_F1을 쓰고, 비어 있으면 만들 수 없다", () => {
    expect(buildSpendBackedRefillCaveats(REFILL, [SPEND], 0n, START_DATE)[1]!.enforcer).toBe(
      "0xF3734150AbC70A21d92f67B8d0B0dAd8f27476c6",
    );
    expect(() =>
      buildSpendBackedRefillCaveats(REFILL, [SPEND], 0n, START_DATE, { spendBackedRefillEnforcer: undefined }),
    ).toThrow(/spendBackedRefillEnforcer/);
  });
});

describe("initialFloatFromChain", () => {
  type Read = { functionName: string; args: readonly unknown[]; blockNumber: bigint };
  function mockClient(balance: bigint, spent: Record<Hex, bigint>) {
    const reads: Read[] = [];
    const client = {
      getBlockNumber: async () => 123n,
      readContract: async (r: Read) => {
        reads.push(r);
        return r.functionName === "balanceOf" ? balance : (spent[r.args[1] as Hex] ?? 0n);
      },
    } as unknown as Parameters<typeof initialFloatFromChain>[0];
    return { client, reads };
  }
  const spent = { [getDelegationHash(SPEND)]: tkrw(100), [getDelegationHash(GATE)]: tkrw(20) };

  it("잔액에 이미 쌓인 지출 누계를 더하고, 모두 같은 블록에서 읽는다", async () => {
    const { client, reads } = mockClient(tkrw(5), spent);
    expect(await initialFloatFromChain(client, SPENDER, [SPEND, GATE])).toBe(tkrw(125));
    expect(reads.map((r) => r.blockNumber)).toEqual([123n, 123n, 123n]);
  });

  it("같은 위임을 두 번 넘겨도 한 번만 더하고, 새 위임이면 잔액과 같다", async () => {
    expect(await initialFloatFromChain(mockClient(tkrw(5), spent).client, SPENDER, [SPEND, SPEND])).toBe(tkrw(105));
    expect(await initialFloatFromChain(mockClient(tkrw(5), {}).client, SPENDER, [SPEND, GATE])).toBe(tkrw(5));
  });
});

describe("에러 해석과 조회 ABI", () => {
  it("새 에러 5개의 셀렉터가 cast sig와 일치하고 설명이 있다", () => {
    const expected = {
      NoSpendDelegations: "0x150bd629",
      TooManySpendDelegations: "0xd3b79fda",
      SpendHashesNotSorted: "0x8c329e91",
      LedgerQueryFailed: "0x569c3731",
      LedgerFloatNotBelowThreshold: "0xeb0ba6d8",
    } as const;
    const sel = errorSelectors();
    for (const [name, selector] of Object.entries(expected)) {
      expect(sel[name], name).toBe(selector);
    }
    expect(decodeRevert("0x150bd629")?.label).toContain("승인된 지출 위임이 없습니다");
    expect(decodeRevert("0x8c329e91")?.label).toContain("오름차순");
    expect(decodeRevert(`0xd3b79fda${"9".padStart(64, "0")}`)?.label).toContain("너무 많습니다");
    expect(
      decodeRevert("0x569c37310000000000000000000000004cc2931c6db25aaaa6360b802b7987f2a39ef559")?.args,
    ).toEqual([ADDR.erc20TransferAmountEnforcer]);
  });

  it("LedgerFloatNotBelowThreshold(F0, 충전 누계, 지출 누계, 기준)를 해석한다", () => {
    const d = decodeRevert(
      "0xeb0ba6d800000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000004c4b40000000000000000000000000000000000000000000000000000000000017d78400000000000000000000000000000000000000000000000000000000001c9c380",
    );
    expect(d?.reason).toBe("LedgerFloatNotBelowThreshold");
    expect(d?.args).toEqual([0n, tkrw(80), tkrw(25), tkrw(30)]);
    expect(d?.label).toContain("승인된 지출");
  });

  it("조회용 ABI가 컨트랙트 ABI의 함수와 같은 모양이다", () => {
    const shape = (abi: readonly unknown[], name: string) => {
      const f = (abi as { type: string; name?: string; inputs?: { type: string }[]; outputs?: { type: string }[] }[]).find(
        (x) => x.type === "function" && x.name === name,
      );
      return [f?.inputs?.map((i) => i.type), f?.outputs?.map((o) => o.type)];
    };
    expect(shape(REFILL_LEDGER_ABI, "refilledMap")).toEqual(shape(ABI.spendBackedRefillEnforcer, "refilledMap"));
    expect(shape(REFILL_LEDGER_ABI, "spentMap")).toEqual(shape(ABI.erc20TransferAmountEnforcer, "spentMap"));
    expect(shape(REFILL_LEDGER_ABI, "refilledMap")[0]).toEqual(["address", "bytes32"]);
  });
});
