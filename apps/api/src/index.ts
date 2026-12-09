import { Hono } from "hono";
import { callRpc } from "./db";
import { loadConfig, type Config, type Env } from "./env";
import { summarize, summarizeRequest, type SummarizeDeps } from "./routes/ai";
import { isRpcName, rpcSchemas } from "./routes/rpc-schemas";
import { assertAllowedOrigin, authenticate, type Principal } from "./security/auth";
import { AppError, errorBody } from "./security/errors";
import { securityHeaders, withHeaders } from "./security/headers";
import { enforceRateLimit } from "./security/rate-limit";

type Vars = { config: Config; requestId: string };

export interface AppDeps extends SummarizeDeps {
  /** テスト用: トークン検証を差し替える */
  authenticate?: (req: Request, config: Config) => Promise<Principal>;
}

const MAX_BODY_BYTES = 64 * 1024;

/** 構造化ログ。本文・氏名・トークンなどは絶対に含めない */
function log(event: Record<string, string | number | boolean | undefined>) {
  console.log(JSON.stringify({ t: new Date().toISOString(), ...event }));
}

async function readJson(req: Request): Promise<unknown> {
  const type = req.headers.get("Content-Type") ?? "";
  if (!type.toLowerCase().startsWith("application/json")) throw new AppError("invalid_request", "content_type", "content_type");
  const declared = Number(req.headers.get("Content-Length") ?? "0");
  if (declared > MAX_BODY_BYTES) throw new AppError("invalid_request", "body_too_large", "body_too_large");
  const text = await req.text();
  if (new TextEncoder().encode(text).byteLength > MAX_BODY_BYTES) {
    throw new AppError("invalid_request", "body_too_large", "body_too_large");
  }
  try {
    return text ? JSON.parse(text) : {};
  } catch {
    throw new AppError("invalid_request", "invalid_json", "invalid_json");
  }
}

export function createApp(deps: AppDeps = {}) {
  const app = new Hono<{ Bindings: Env; Variables: Vars }>();
  const auth = deps.authenticate ?? ((req: Request, config: Config) => authenticate(req, config));

  app.use("*", async (c, next) => {
    c.set("requestId", crypto.randomUUID());
    c.set("config", loadConfig(c.env));
    await next();
  });

  app.onError((err, c) => {
    const requestId = c.get("requestId") ?? "unknown";
    const e = err instanceof AppError ? err : new AppError("internal_error", err.name);
    log({ level: e.status >= 500 ? "error" : "warn", request_id: requestId, path: new URL(c.req.url).pathname,
          code: e.code, reason: e.reason });
    const config = c.get("config");
    const res = c.json(errorBody(e, requestId), e.status as 400);
    return config ? withHeaders(res, securityHeaders(config, "api")) : res;
  });

  app.get("/api/health", (c) => withHeaders(c.json({ ok: true }), securityHeaders(c.get("config"), "api")));

  app.post("/api/rpc/:fn", async (c) => {
    const config = c.get("config");
    assertAllowedOrigin(c.req.raw, config);
    const fn = c.req.param("fn");
    if (!isRpcName(fn)) throw new AppError("not_found", "rpc_not_allowed");
    const principal = await auth(c.req.raw, config);
    await enforceRateLimit(c.env.API_RATE_LIMITER, principal.userId);

    const parsed = rpcSchemas[fn].safeParse(await readJson(c.req.raw));
    if (!parsed.success) {
      const field = parsed.error.issues[0]?.path.join(".") || "body";
      throw new AppError("invalid_request", "schema", field);
    }
    const data = await callRpc<unknown>(config, principal.token, fn, parsed.data, deps.fetchImpl);
    log({ level: "info", request_id: c.get("requestId"), path: `/api/rpc/${fn}`, status: 200 });
    return withHeaders(c.json({ data: data ?? null }), securityHeaders(config, "api"));
  });

  app.post("/api/ai/summarize", async (c) => {
    const config = c.get("config");
    assertAllowedOrigin(c.req.raw, config);
    const principal = await auth(c.req.raw, config);
    await enforceRateLimit(c.env.AI_RATE_LIMITER, principal.userId);
    const parsed = summarizeRequest.safeParse(await readJson(c.req.raw));
    if (!parsed.success) throw new AppError("invalid_request", "schema", "record_id");
    const result = await summarize(config, c.env, principal, parsed.data, deps);
    log({ level: "info", request_id: c.get("requestId"), path: "/api/ai/summarize", status: 200, region: result.region });
    return withHeaders(c.json({ data: result }), securityHeaders(config, "api"));
  });

  app.all("/api/*", () => {
    throw new AppError("not_found", "route");
  });

  // 画面（React のビルド成果物）。すべての応答にセキュリティヘッダを付ける
  app.get("*", async (c) => {
    const config = c.get("config");
    if (!c.env.ASSETS) throw new AppError("not_found", "assets_binding_missing");
    const res = await c.env.ASSETS.fetch(c.req.raw);
    return withHeaders(res, securityHeaders(config, "html"));
  });

  app.all("*", () => {
    throw new AppError("not_found", "method");
  });

  return app;
}

export default createApp();
