import { describe, expect, it } from "vitest";
import { findResidualIdentifiers, maskText } from "../src/ai/masking";

const ids = {
  name: "見本 一郎",
  name_kana: "ミホン イチロウ",
  address: "架空県架空市中央1-2-3",
  phone: "090-0000-1234",
  mrn: "A-0001",
  birth_date: "1948-04-05",
};

describe("maskText", () => {
  it("既知の識別子を表記ゆれ（空白・全角）を含めて伏せる", () => {
    const r = maskText("見本一郎さん（ミホン　イチロウ）は架空県架空市中央１－２－３在住。ID A-0001。", ids);
    expect(r.text).not.toMatch(/見本|一郎|ミホン|イチロウ|架空市|A-0001/);
    expect(r.counts.person_name).toBeGreaterThanOrEqual(2);
    expect(r.counts.address).toBe(1);
    expect(r.counts.patient_id).toBe(1);
  });

  it("生年月日を複数の書式で伏せる（送信文は NFKC 正規化される）", () => {
    const r = maskText("生年月日 1948年4月5日（1948/04/05）", ids);
    expect(r.text).toBe("生年月日 [生年月日]([生年月日])");
  });

  it("電話番号・メール・個人番号らしき12桁・郵便番号をパターンで伏せる", () => {
    const r = maskText("連絡先 03-1234-5678、mail: someone@example.com、番号 1234 5678 9012、〒100-0001", {});
    expect(r.text).toBe("連絡先 [電話番号]、mail: [メール]、番号 [個人番号]、[郵便番号]");
  });

  it("敬称付きの人名らしき語は伏せるが、続柄や職種は伏せない", () => {
    const r = maskText("長男さんと佐藤さんが来院。患者さんは主治医様に相談。", {});
    expect(r.text).toBe("長男さんと[氏名]が来院。患者さんは主治医様に相談。");
  });

  it("臨床的な内容（数値・日付・薬剤名）は残す", () => {
    const r = maskText("12/3 BP 132/80、HbA1c 7.2%。メトホルミン 500mg 継続。", ids);
    expect(r.text).toBe("12/3 BP 132/80、HbA1c 7.2%。メトホルミン 500mg 継続。");
    expect(r.counts).toEqual({});
  });
});

describe("findResidualIdentifiers", () => {
  it("マスク後のテキストには残存がない", () => {
    const r = maskText("見本一郎さん 090-0000-1234", ids);
    expect(findResidualIdentifiers(r.text, ids)).toEqual([]);
  });
  it("残っていれば種別を返す", () => {
    expect(findResidualIdentifiers("担当: 見本 一郎", ids)).toContain("person_name");
  });
});
