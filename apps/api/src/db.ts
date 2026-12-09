import type { Config } from "./env";
import { AppError, fromDbError } from "./security/errors";

/**
 * Supabase（PostgREST）の RPC を利用者本人のトークンで呼ぶ。
 * サービスロール鍵は使わない: DB 側の RLS・権限判定・監査ログが常に「本人」として働くようにするため。
 */
export async function callRpc<T>(
  config: Config,
  token: string,
  fn: string,
  args: Record<string, unknown>,
  fetchImpl: typeof fetch = fetch,
): Promise<T> {
  if (!/^[a-z_]{2,40}$/.test(fn)) throw new AppError("invalid_request", "bad_fn");
  let res: Response;
  try {
    res = await fetchImpl(`${config.supabaseUrl}/rest/v1/rpc/${fn}`, {
      method: "POST",
      headers: {
        apikey: config.supabasePublishableKey,
        Authorization: `Bearer ${token}`,
        "Content-Type": "application/json",
        "Content-Profile": "api",
        // AI 連携の関数は、この鍵を持つ API サーバーからの呼び出しだけを受け付ける（DB 側で SHA-256 を照合）
        "X-MSR-Worker-Key": config.workerRpcKey,
        Accept: "application/json",
      },
      body: JSON.stringify(args),
      // Workers の fetch は redirect: "error" を受け付けない。手動にして、転送応答は一律エラーにする
      redirect: "manual",
      signal: AbortSignal.timeout(10_000),
    });
  } catch {
    throw new AppError("internal_error", "db_unreachable");
  }
  if (res.status >= 300 && res.status < 400) throw new AppError("internal_error", "db_redirect");
  const text = await res.text();
  const body = text ? safeJson(text) : null;
  if (!res.ok) throw fromDbError(res.status, body as { code?: string; message?: string } | null);
  return body as T;
}

function safeJson(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
}
