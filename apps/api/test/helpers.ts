import type { Env } from "../src/env";

export const SUPABASE = "http://127.0.0.1:54321";

export function testEnv(overrides: Partial<Env> = {}): Env {
  return {
    ENVIRONMENT: "local",
    SUPABASE_URL: SUPABASE,
    SUPABASE_PUBLISHABLE_KEY: "sb_publishable_test_key_000000000000",
    WORKER_RPC_KEY: "test-worker-key-0000000000000000000000",
    ALLOWED_ORIGINS: "http://127.0.0.1:8787",
    AI_PROVIDER: "mock",
    AI_REGION: "local-mock",
    AI_MODEL: "mock-summarizer",
    ...overrides,
  };
}

/** PostgREST を模擬する fetch。呼ばれた RPC と引数を記録する */
export function fakeDb(handlers: Record<string, (args: Record<string, unknown>) => unknown | Response>) {
  const calls: Array<{ fn: string; args: Record<string, unknown>; auth: string | null; workerKey: string | null }> = [];
  const fetchImpl = (async (input: RequestInfo | URL, init?: RequestInit) => {
    const url = new URL(String(input));
    const fn = url.pathname.replace("/rest/v1/rpc/", "");
    const args = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
    const headers = new Headers(init?.headers);
    calls.push({ fn, args, auth: headers.get("Authorization"), workerKey: headers.get("X-MSR-Worker-Key") });
    const handler = handlers[fn];
    if (!handler) return new Response(JSON.stringify({ code: "PGRST202", message: "not found" }), { status: 404 });
    const out = handler(args);
    if (out instanceof Response) return out;
    return new Response(JSON.stringify(out ?? null), { status: 200, headers: { "Content-Type": "application/json" } });
  }) as typeof fetch;
  return { fetchImpl, calls };
}

export const principal = (aal: "aal1" | "aal2" = "aal2") => async () => ({
  userId: "11111111-1111-4111-8111-111111111111",
  aal,
  token: "header.payload.signature",
});
