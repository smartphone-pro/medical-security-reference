import { z } from "zod";
import { callRpc } from "../db";
import type { Config, Env } from "../env";
import type { Principal } from "../security/auth";
import { AppError } from "../security/errors";
import { findResidualIdentifiers, maskText, type KnownIdentifiers } from "../ai/masking";
import { guardOutput } from "../ai/output-guard";
import { buildPrompt, detectPromptInjection, sha256Hex } from "../ai/prompt";
import { mockProvider, vertexProvider, type AiProvider } from "../ai/providers";
import { resolveAiEndpoint, type AiEndpoint } from "../ai/region-policy";

export const summarizeRequest = z.object({ record_id: z.uuid() }).strict();

interface AiContext {
  record_id: string;
  patient_id: string;
  facility_id: string;
  body: string;
  identifiers: KnownIdentifiers;
}

export interface SummarizeDeps {
  fetchImpl?: typeof fetch;
  provider?: (endpoint: AiEndpoint) => AiProvider;
  now?: () => number;
}

/**
 * 診療記録の AI 要約（下書き作成）
 *   1. DB から本文と既知の識別子を取得（権限・同意は DB 側で判定、取得自体も監査ログに残る）
 *   2. マスキング → 残存検査 → インジェクション検査。問題があれば送信せず blocked として記録
 *   3. 国内リージョンのエンドポイントを確定し、送信前にメタデータ（ハッシュ・件数）だけを記録
 *   4. 出力を検証し、合格したものだけを「下書き」として保存（確定は医師が行う）
 */
export async function summarize(
  config: Config,
  env: Env,
  principal: Principal,
  input: z.infer<typeof summarizeRequest>,
  deps: SummarizeDeps = {},
) {
  const fetchImpl = deps.fetchImpl ?? fetch;
  const now = deps.now ?? Date.now;
  if (principal.aal !== "aal2") throw new AppError("mfa_required", "aal1");

  const endpoint = resolveAiEndpoint(config); // 国外・未許可の設定ならここで止まる
  const ctx = await callRpc<AiContext>(config, principal.token, "get_ai_context", { p_record_id: input.record_id }, fetchImpl);

  const masked = maskText(ctx.body, ctx.identifiers);
  const prompt = buildPrompt(masked.text);
  const inputHash = await sha256Hex(`${prompt.system}\n${prompt.user}`);
  const baseLog = {
    p_record_id: ctx.record_id,
    p_provider: endpoint.provider,
    p_model: endpoint.model,
    p_region: endpoint.region,
    p_input_sha256: inputHash,
    p_input_chars: prompt.user.length,
    p_masked_counts: masked.counts,
  };

  const blockReason =
    findResidualIdentifiers(masked.text, ctx.identifiers).length > 0
      ? "residual_identifier"
      : detectPromptInjection(ctx.body)
        ? "suspected_prompt_injection"
        : null;
  if (blockReason) {
    await callRpc(config, principal.token, "log_ai_request", { ...baseLog, p_status: "blocked", p_block_reason: blockReason }, fetchImpl);
    throw new AppError("ai_blocked", blockReason, blockReason);
  }

  const requestId = await callRpc<string>(config, principal.token, "log_ai_request", { ...baseLog, p_status: "sent" }, fetchImpl);
  const provider =
    deps.provider?.(endpoint) ??
    (endpoint.provider === "mock" ? mockProvider() : vertexProvider(endpoint, env.GCP_SERVICE_ACCOUNT_KEY, fetchImpl));

  const started = now();
  let raw: string;
  try {
    raw = await provider.generate(prompt);
  } catch (err) {
    await callRpc(config, principal.token, "complete_ai_request",
      { p_ai_request_id: requestId, p_status: "failed", p_latency_ms: Math.max(0, now() - started) }, fetchImpl);
    throw err instanceof AppError ? err : new AppError("ai_unavailable", "provider_error");
  }
  const latency = Math.max(0, now() - started);

  const guarded = guardOutput(raw, ctx.identifiers);
  if (!guarded.ok) {
    await callRpc(config, principal.token, "complete_ai_request",
      { p_ai_request_id: requestId, p_status: "rejected_output", p_output_chars: raw.length, p_latency_ms: latency,
        p_block_reason: guarded.reason }, fetchImpl);
    throw new AppError("ai_blocked", guarded.reason, guarded.reason);
  }

  await callRpc(config, principal.token, "complete_ai_request",
    { p_ai_request_id: requestId, p_status: "succeeded", p_output_chars: raw.length, p_latency_ms: latency }, fetchImpl);
  const draftId = await callRpc<string>(config, principal.token, "save_ai_draft",
    { p_ai_request_id: requestId, p_body: guarded.body }, fetchImpl);

  return {
    draft_record_id: draftId,
    draft: guarded.body,
    masked_counts: masked.counts,
    region: endpoint.region,
    requires_review: true,
  };
}
