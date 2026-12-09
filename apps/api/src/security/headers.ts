import type { Config } from "../env";

/**
 * セキュリティヘッダ。SPA の静的配信と API の両方の応答に付与する。
 * CSP は外部スクリプト・インラインスクリプトを一切許可しない。
 */
export function securityHeaders(config: Config, kind: "html" | "api"): Record<string, string> {
  const supabase = new URL(config.supabaseUrl).origin;
  const csp = [
    "default-src 'none'",
    "script-src 'self'",
    "style-src 'self'",
    "img-src 'self' data:",
    "font-src 'self'",
    `connect-src 'self' ${supabase}`,
    "manifest-src 'self'",
    "base-uri 'none'",
    "form-action 'self'",
    "frame-ancestors 'none'",
    "object-src 'none'",
    ...(config.environment === "local" ? [] : ["upgrade-insecure-requests"]),
  ].join("; ");

  const headers: Record<string, string> = {
    "Content-Security-Policy": kind === "api" ? "default-src 'none'; frame-ancestors 'none'" : csp,
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "no-referrer",
    "Permissions-Policy": "camera=(), microphone=(), geolocation=(), payment=(), usb=(), interest-cohort=()",
    "Cross-Origin-Opener-Policy": "same-origin",
    "Cross-Origin-Resource-Policy": "same-origin",
    "Cache-Control": kind === "api" ? "no-store" : "no-cache",
  };
  if (config.environment !== "local") {
    headers["Strict-Transport-Security"] = "max-age=63072000; includeSubDomains; preload";
  }
  return headers;
}

export function withHeaders(res: Response, headers: Record<string, string>): Response {
  const out = new Response(res.body, res);
  for (const [k, v] of Object.entries(headers)) out.headers.set(k, v);
  out.headers.delete("Server");
  out.headers.delete("X-Powered-By");
  return out;
}
