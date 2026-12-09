/**
 * 外部AIへ送る前の個人情報マスキング。
 *
 * 2段構え:
 *   1. 既知の識別子: DB にある当該患者の氏名・カナ・住所・電話・患者ID・生年月日を、表記ゆれも含めて置換
 *   2. パターン: 電話番号・メール・個人番号らしき12桁・郵便番号・敬称付きの人名らしき語
 * 置換後に残存チェックを行い、残っていれば送信しない（呼び出し側で blocked にする）。
 *
 * 限界: 家族の氏名などを敬称なしで書いた場合は検出できないことがある。そのため
 *       「送信前の最小化（本文だけを送り、属性は送らない）」「同意」「国内リージョン」「人の確認」を併用する。
 */
export interface KnownIdentifiers {
  name?: string | null;
  name_kana?: string | null;
  address?: string | null;
  phone?: string | null;
  mrn?: string | null;
  birth_date?: string | null;
}

export type MaskLabel = "person_name" | "address" | "phone" | "patient_id" | "birth_date" | "email" | "individual_number" | "postal_code";

const PLACEHOLDER: Record<MaskLabel, string> = {
  person_name: "[氏名]",
  address: "[住所]",
  phone: "[電話番号]",
  patient_id: "[患者ID]",
  birth_date: "[生年月日]",
  email: "[メール]",
  individual_number: "[個人番号]",
  postal_code: "[郵便番号]",
};

export interface MaskResult {
  text: string;
  counts: Partial<Record<MaskLabel, number>>;
}

/** 呼び方・家族関係など、敬称が付いても人名ではない語 */
const NOT_A_NAME = new Set([
  "患者", "本人", "家族", "ご家族", "奥", "奥様", "息子", "娘", "夫", "妻", "母", "父", "兄", "姉", "弟", "妹",
  "長男", "長女", "次男", "次女", "祖母", "祖父", "孫", "主治医", "担当", "看護師", "医師", "利用者", "皆", "皆様",
  "お客", "相手", "先方", "当院", "他院", "施設", "介護者", "主介護者", "ケアマネ", "ヘルパー", "隣人", "友人",
]);

const PATTERNS: Array<{ label: MaskLabel; re: RegExp; keep?: (match: string, group1: string | undefined) => boolean }> = [
  { label: "email", re: /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/g },
  { label: "postal_code", re: /〒?\s?(?<!\d)\d{3}-\d{4}(?!\d)/g },
  { label: "individual_number", re: /(?<!\d)\d{4}[ -]?\d{4}[ -]?\d{4}(?!\d)/g },
  { label: "phone", re: /(?<![\d-])(?:0\d{1,4}-\d{1,4}-\d{3,4}|0\d{9,10}|\+81[ -]?\d{1,4}[ -]?\d{1,4}[ -]?\d{3,4})(?![\d-])/g },
  {
    label: "person_name",
    re: /([\p{Script=Han}\p{Script=Katakana}ー]{1,6})(さん|様|さま|氏|君|くん|ちゃん)/gu,
    keep: (_match, group1) => !NOT_A_NAME.has(group1 ?? ""),
  },
];

function normalize(s: string): string {
  return s.normalize("NFKC");
}

function digitsOnly(s: string): string {
  return s.replace(/\D/g, "");
}

function escapeRe(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

/** 既知の識別子から、置換すべき文字列（表記ゆれを含む）を作る */
export function literalVariants(ids: KnownIdentifiers): Array<{ label: MaskLabel; value: string }> {
  const out: Array<{ label: MaskLabel; value: string }> = [];
  const add = (label: MaskLabel, value: string | null | undefined, minLen = 2) => {
    if (!value) return;
    const v = normalize(value).trim();
    if (v.length >= minLen) out.push({ label, value: v });
  };
  for (const key of ["name", "name_kana"] as const) {
    const v = ids[key];
    if (!v) continue;
    add("person_name", v);
    add("person_name", v.replace(/[\s　]+/g, ""));
    for (const part of normalize(v).split(/[\s　]+/)) add("person_name", part, 2);
  }
  if (ids.address) {
    add("address", ids.address);
    add("address", ids.address.replace(/[\s　]+/g, ""));
  }
  if (ids.phone) {
    const d = digitsOnly(normalize(ids.phone));
    add("phone", ids.phone);
    add("phone", d, 6);
  }
  add("patient_id", ids.mrn, 3);
  if (ids.birth_date) {
    const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(ids.birth_date);
    if (m) {
      const [, y, mo, d] = m as unknown as [string, string, string, string];
      const mi = String(Number(mo)), di = String(Number(d));
      for (const v of [`${y}-${mo}-${d}`, `${y}/${mo}/${d}`, `${y}/${mi}/${di}`, `${y}年${mi}月${di}日`, `${y}年${mo}月${d}日`, `${y}.${mo}.${d}`]) {
        add("birth_date", v);
      }
    }
  }
  // 長いものから置換する（部分一致で短いものが先に置換されて長いものが残るのを防ぐ）
  return out.sort((a, b) => b.value.length - a.value.length);
}

export function maskText(input: string, ids: KnownIdentifiers): MaskResult {
  let text = normalize(input);
  const counts: Partial<Record<MaskLabel, number>> = {};
  const bump = (label: MaskLabel, n: number) => {
    if (n > 0) counts[label] = (counts[label] ?? 0) + n;
  };

  for (const { label, value } of literalVariants(ids)) {
    const re = new RegExp(escapeRe(value), "g");
    const n = text.match(re)?.length ?? 0;
    if (n) {
      text = text.replace(re, PLACEHOLDER[label]);
      bump(label, n);
    }
  }
  for (const { label, re, keep } of PATTERNS) {
    text = text.replace(re, (match: string, ...rest: unknown[]) => {
      const group1 = typeof rest[0] === "string" ? rest[0] : undefined;
      if (keep && !keep(match, group1)) return match;
      bump(label, 1);
      return PLACEHOLDER[label];
    });
  }
  return { text, counts };
}

/** 文字列に既知の識別子や個人情報パターンが残っていないか（送信前・AI出力の検査に使う） */
export function findResidualIdentifiers(text: string, ids: KnownIdentifiers): MaskLabel[] {
  const t = normalize(text);
  const found = new Set<MaskLabel>();
  for (const { label, value } of literalVariants(ids)) {
    if (t.includes(value)) found.add(label);
  }
  for (const { label, re, keep } of PATTERNS) {
    const r = new RegExp(re.source, re.flags);
    let m: RegExpExecArray | null;
    while ((m = r.exec(t)) !== null) {
      if (!keep || keep(m[0], m[1])) {
        found.add(label);
        break;
      }
    }
  }
  return [...found];
}
