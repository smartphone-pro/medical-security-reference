import { supabase } from "./supabase";

export class ApiError extends Error {
  constructor(readonly code: string, readonly detail?: string, readonly requestId?: string) {
    super(code);
  }
}

const MESSAGES: Record<string, string> = {
  unauthorized: "ログインが必要です。",
  mfa_required: "二要素認証が必要です。",
  forbidden: "この操作の権限がありません。",
  invalid_request: "入力内容を確認してください。",
  rate_limited: "操作が多すぎます。しばらく待ってから再度お試しください。",
  consent_required: "外部AI処理への同意が記録されていません。",
  ai_blocked: "個人情報の残存や不審な指示の可能性があるため、AIへの送信・保存を中止しました。",
  ai_unavailable: "AI 連携は現在利用できません。",
  conflict: "他の操作と競合しました。画面を更新してください。",
  internal_error: "エラーが発生しました。",
};

const DETAILS: Record<string, string> = {
  version_changed: "表示中の版が最新ではありません。画面を更新して内容を確認してください。",
  reason_required: "理由を入力してください。",
  reason_too_short: "理由を20文字以上で具体的に入力してください。",
  not_needed: "この患者は通常の権限で参照できます。",
  limit_exceeded: "24時間以内の緊急時アクセスの上限に達しました。",
  on_behalf_of_required: "代行入力では依頼者（医師）を指定してください。",
  self_grant_forbidden: "自分自身には権限を付与できません。",
  segregation_of_duties: "同じ事業所で管理者と監査担当は兼務できません。",
  suspected_prompt_injection: "記録に AI への指示と解釈される文言が含まれるため送信しませんでした。",
  residual_identifier: "個人情報を伏せきれなかったため送信しませんでした。",
};

export function messageFor(err: unknown): string {
  if (err instanceof ApiError) {
    const base = (err.detail && DETAILS[err.detail]) || MESSAGES[err.code] || MESSAGES.internal_error!;
    return err.requestId ? `${base}（問い合わせ番号: ${err.requestId.slice(0, 8)}）` : base;
  }
  return MESSAGES.internal_error!;
}

async function post<T>(path: string, body: unknown): Promise<T> {
  const { data } = await supabase.auth.getSession();
  const token = data.session?.access_token;
  if (!token) throw new ApiError("unauthorized");
  const res = await fetch(path, {
    method: "POST",
    headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` },
    body: JSON.stringify(body),
    credentials: "omit",
  });
  const json = (await res.json().catch(() => ({}))) as { data?: T; error?: string; detail?: string; request_id?: string };
  if (!res.ok) throw new ApiError(json.error ?? "internal_error", json.detail, json.request_id);
  return json.data as T;
}

export const rpc = <T,>(fn: string, args: Record<string, unknown> = {}) => post<T>(`/api/rpc/${fn}`, args);
export const summarizeRecord = (recordId: string) =>
  post<{ draft_record_id: string; draft: string; masked_counts: Record<string, number>; region: string }>(
    "/api/ai/summarize", { record_id: recordId });

// ---- 型 ----
export type Role = "doctor" | "nurse" | "clerk" | "admin" | "auditor";
export interface RoleAssignment { facility_id: string; facility_name: string; role: Role; valid_until: string | null }
export interface Me { staff_id: string; display_name: string; profession: string; aal: string; mfa_required: boolean; roles: RoleAssignment[] }
export interface PatientSummary { id: string; mrn: string; name: string; name_kana: string; birth_date: string; sex: string }
export interface Patient extends PatientSummary { facility_id: string; address: string | null; phone: string | null; access_path: "normal" | "break_glass" }
export interface RecordItem {
  id: string; kind: string; status: "draft" | "final"; version: number; body: string; source: "human" | "ai";
  created_by: string; created_at: string; finalized_by: string | null; finalized_at: string | null;
  entered_by: string; on_behalf_of: string | null; entered_at: string;
}
export interface Consent { purpose: string; granted: boolean; method: string; obtained_by: string; obtained_at: string }
export interface AuditEvent {
  seq: number; occurred_at: string; actor: string | null; actor_aal: string | null; action: string;
  access_path: string; patient_id: string | null; target_table: string | null; detail: Record<string, unknown>;
}
