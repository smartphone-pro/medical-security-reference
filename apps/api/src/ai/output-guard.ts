import { z } from "zod";
import { findResidualIdentifiers, type KnownIdentifiers } from "./masking";

/**
 * AI 出力の検証。条件を満たさない出力は保存しない。
 * 保存できるのは「下書き」だけで、確定には医師の確認操作が必須（DB 側で強制）。
 */
const outputSchema = z
  .object({
    summary: z.string().trim().min(1).max(1500),
    cautions: z.array(z.string().trim().min(1).max(200)).max(5).default([]),
  })
  .strict();

export type GuardResult = { ok: true; body: string } | { ok: false; reason: string };

export function guardOutput(raw: string, ids: KnownIdentifiers): GuardResult {
  const jsonText = raw.trim().replace(/^```(?:json)?\s*/i, "").replace(/\s*```$/, "");
  let parsed: unknown;
  try {
    parsed = JSON.parse(jsonText);
  } catch {
    return { ok: false, reason: "output_not_json" };
  }
  const result = outputSchema.safeParse(parsed);
  if (!result.success) return { ok: false, reason: "output_schema_mismatch" };

  const all = [result.data.summary, ...result.data.cautions].join("\n");
  if (/https?:\/\/|www\./i.test(all)) return { ok: false, reason: "output_contains_url" };
  if (/<\s*\/?\s*[a-z][^>]*>/i.test(all)) return { ok: false, reason: "output_contains_markup" };
  // 伏せた情報を AI が補完・推測して出力していないか
  if (findResidualIdentifiers(all, ids).length > 0) return { ok: false, reason: "output_contains_identifier" };

  const body = [
    result.data.summary,
    ...(result.data.cautions.length ? ["", "【確認が必要な点】", ...result.data.cautions.map((c) => `・${c}`)] : []),
    "",
    "※ AI が作成した下書きです。医師が原文と照合してから確定してください。",
  ].join("\n");
  return { ok: true, body };
}
