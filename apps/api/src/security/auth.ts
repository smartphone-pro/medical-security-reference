import { createRemoteJWKSet, jwtVerify, type JWTPayload } from "jose";
import type { Config } from "../env";
import { AppError } from "./errors";

export interface Principal {
  userId: string;
  aal: "aal1" | "aal2";
  token: string;
}

const jwksCache = new Map<string, ReturnType<typeof createRemoteJWKSet>>();

function jwks(config: Config) {
  const url = `${config.supabaseUrl}/auth/v1/.well-known/jwks.json`;
  let set = jwksCache.get(url);
  if (!set) {
    set = createRemoteJWKSet(new URL(url), { cooldownDuration: 30_000, cacheMaxAge: 600_000 });
    jwksCache.set(url, set);
  }
  return set;
}

/**
 * Supabase Auth が発行したアクセストークンを検証する（署名・発行者・対象・期限）。
 * DB 側でも PostgREST がトークンを再検証するため、ここは多層防御の一層目。
 */
export async function authenticate(
  req: Request,
  config: Config,
  verify: (token: string) => Promise<JWTPayload> = (token) =>
    jwtVerify(token, jwks(config), {
      issuer: `${config.supabaseUrl}/auth/v1`,
      audience: "authenticated",
      algorithms: ["ES256", "RS256"],
      clockTolerance: 5,
    }).then((r) => r.payload),
): Promise<Principal> {
  const header = req.headers.get("Authorization") ?? "";
  const match = /^Bearer ([A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$/.exec(header);
  if (!match?.[1]) throw new AppError("unauthorized", "missing_bearer");
  let payload: JWTPayload;
  try {
    payload = await verify(match[1]);
  } catch {
    throw new AppError("unauthorized", "invalid_token");
  }
  if (payload["role"] !== "authenticated" || typeof payload.sub !== "string") {
    throw new AppError("unauthorized", "invalid_claims");
  }
  const aal = payload["aal"] === "aal2" ? "aal2" : "aal1";
  return { userId: payload.sub, aal, token: match[1] };
}

/**
 * 状態を変更するリクエストの送信元確認。API は Cookie ではなく Authorization ヘッダで認証するため
 * CSRF の主な経路は塞がれているが、ブラウザ由来のリクエストは許可オリジンに限定して二重に防ぐ。
 */
export function assertAllowedOrigin(req: Request, config: Config): void {
  const origin = req.headers.get("Origin");
  const site = req.headers.get("Sec-Fetch-Site");
  if (site === "cross-site") throw new AppError("forbidden", "cross_site_request");
  if (origin && !config.allowedOrigins.includes(origin)) throw new AppError("forbidden", "origin_not_allowed");
}
