import { z } from "zod";

/** Worker のバインディング（wrangler.jsonc と Cloudflare ダッシュボードの設定に対応） */
export interface Env {
  ENVIRONMENT: string;
  SUPABASE_URL: string;
  SUPABASE_PUBLISHABLE_KEY: string;
  /** API サーバーであることを DB に示す鍵（AI 連携の関数で照合）。wrangler secret で設定し、リポジトリには置かない */
  WORKER_RPC_KEY: string;
  ALLOWED_ORIGINS: string;
  AI_PROVIDER: string;
  AI_REGION: string;
  AI_MODEL: string;
  GCP_PROJECT_ID?: string;
  /** Vertex AI 用サービスアカウント鍵（JSON）。wrangler secret で設定し、リポジトリには置かない */
  GCP_SERVICE_ACCOUNT_KEY?: string;
  ASSETS?: Fetcher;
  API_RATE_LIMITER?: RateLimit;
  AI_RATE_LIMITER?: RateLimit;
}

const configSchema = z.object({
  environment: z.enum(["local", "staging", "production"]),
  supabaseUrl: z.url(),
  supabasePublishableKey: z.string().min(20),
  workerRpcKey: z.string().min(32).max(200),
  allowedOrigins: z.array(z.url()).min(1),
  ai: z.object({
    provider: z.enum(["vertex", "mock"]),
    region: z.string().regex(/^[a-z0-9-]{2,40}$/),
    model: z.string().regex(/^[A-Za-z0-9._-]{2,80}$/),
    gcpProjectId: z.string().regex(/^[a-z][a-z0-9-]{4,28}[a-z0-9]$/).optional(),
  }),
});

export type Config = z.infer<typeof configSchema>;

/** 設定の検証。不正な設定では起動させない（fail closed） */
export function loadConfig(env: Env): Config {
  const config = configSchema.parse({
    environment: env.ENVIRONMENT,
    supabaseUrl: env.SUPABASE_URL,
    supabasePublishableKey: env.SUPABASE_PUBLISHABLE_KEY,
    workerRpcKey: env.WORKER_RPC_KEY,
    allowedOrigins: env.ALLOWED_ORIGINS.split(",").map((s) => s.trim()).filter(Boolean),
    ai: {
      provider: env.AI_PROVIDER,
      region: env.AI_REGION,
      model: env.AI_MODEL,
      gcpProjectId: env.GCP_PROJECT_ID || undefined,
    },
  });
  if (config.environment !== "local") {
    for (const origin of [config.supabaseUrl, ...config.allowedOrigins]) {
      if (!origin.startsWith("https://")) throw new Error(`non-https origin is not allowed outside local: ${origin}`);
    }
  }
  return config;
}
