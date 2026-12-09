/**
 * エラー情報の最小化: 利用者には定型コードと相関IDだけを返し、詳細はサーバーログにのみ残す。
 * サーバーログにも本文や識別子は書かない。
 */
export type PublicErrorCode =
  | "unauthorized"
  | "mfa_required"
  | "forbidden"
  | "invalid_request"
  | "not_found"
  | "conflict"
  | "rate_limited"
  | "consent_required"
  | "ai_blocked"
  | "ai_unavailable"
  | "internal_error";

const STATUS: Record<PublicErrorCode, number> = {
  unauthorized: 401,
  mfa_required: 403,
  forbidden: 403,
  invalid_request: 400,
  not_found: 404,
  conflict: 409,
  rate_limited: 429,
  consent_required: 403,
  ai_blocked: 422,
  ai_unavailable: 503,
  internal_error: 500,
};

export class AppError extends Error {
  constructor(
    readonly code: PublicErrorCode,
    /** 内部用の理由（ログ用。利用者には返さない） */
    readonly reason?: string,
    /** 利用者に返してよい補足コード（例: 入力検証の項目名） */
    readonly detail?: string,
  ) {
    super(code);
  }
  get status(): number {
    return STATUS[this.code];
  }
}

export function errorBody(err: AppError, requestId: string) {
  return { error: err.code, ...(err.detail ? { detail: err.detail } : {}), request_id: requestId };
}

/** DB（PostgREST）のエラーを公開コードに変換する。DB のメッセージ本文はそのまま返さない */
export function fromDbError(status: number, body: { code?: string; message?: string } | null): AppError {
  const code = body?.code ?? "";
  const message = body?.message ?? "";
  if (status === 401 || code === "PGRST301" || code === "PGRST302") return new AppError("unauthorized", code);
  if (code === "22023" && message === "mfa_required") return new AppError("mfa_required", code);
  if (code === "22023" && message === "consent_required") return new AppError("consent_required", code);
  if (code === "42501") return new AppError("forbidden", code);
  if (code === "22023" && /^[a-z_]{2,40}$/.test(message)) return new AppError("invalid_request", code, message);
  if (code === "23505") return new AppError("conflict", code);
  if (code.startsWith("22") || code.startsWith("23")) return new AppError("invalid_request", code);
  if (code === "PGRST202") return new AppError("not_found", code);
  return new AppError("internal_error", `db:${status}:${code}`);
}
