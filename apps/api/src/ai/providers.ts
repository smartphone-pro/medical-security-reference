import { importPKCS8, SignJWT } from "jose";
import { z } from "zod";
import { AppError } from "../security/errors";
import { assertDomesticUrl, type AiEndpoint } from "./region-policy";

export interface AiProvider {
  generate(prompt: { system: string; user: string }): Promise<string>;
}

/** ローカル開発・テスト用の模擬プロバイダ。外部に一切送信しない */
export function mockProvider(): AiProvider {
  return {
    async generate({ user }) {
      const body = user.replace(/^<record>\n?|\n?<\/record>$/g, "");
      const sentences = body.split(/(?<=。)/).map((s) => s.trim()).filter(Boolean);
      return JSON.stringify({
        summary: `（模擬要約）${sentences.slice(0, 3).join("")}`.slice(0, 600),
        cautions: ["模擬プロバイダの出力です。実際の要約ではありません。"],
      });
    },
  };
}

const serviceAccountSchema = z.object({
  client_email: z.email(),
  private_key: z.string().includes("PRIVATE KEY"),
  token_uri: z.literal("https://oauth2.googleapis.com/token").default("https://oauth2.googleapis.com/token"),
});

/**
 * Vertex AI（Gemini）の国内リージョン・エンドポイントへ送る。
 * 認証はサービスアカウント鍵から短命のアクセストークンを取得する（鍵は Workers のシークレットに保存）。
 * ※ 本リポジトリでは実接続の検証をしていない（契約・鍵が必要）。URL 構成とリージョン検査は単体テスト済み。
 */
export function vertexProvider(
  endpoint: AiEndpoint,
  serviceAccountKeyJson: string | undefined,
  fetchImpl: typeof fetch = fetch,
): AiProvider {
  return {
    async generate({ system, user }) {
      if (!serviceAccountKeyJson) throw new AppError("ai_unavailable", "service_account_missing");
      const sa = serviceAccountSchema.parse(JSON.parse(serviceAccountKeyJson));
      const token = await fetchAccessToken(sa, fetchImpl);

      assertDomesticUrl(endpoint.url, endpoint.provider, endpoint.region);
      const res = await fetchImpl(endpoint.url, {
        method: "POST",
        headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
        body: JSON.stringify({
          systemInstruction: { parts: [{ text: system }] },
          contents: [{ role: "user", parts: [{ text: user }] }],
          generationConfig: { temperature: 0.2, maxOutputTokens: 1024, responseMimeType: "application/json" },
        }),
        redirect: "manual", // 転送には追従しない（3xx は !res.ok でエラー）
        signal: AbortSignal.timeout(25_000),
      });
      if (!res.ok) throw new AppError("ai_unavailable", `vertex_status_${res.status}`);
      const data = (await res.json()) as { candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }> };
      const text = data.candidates?.[0]?.content?.parts?.map((p) => p.text ?? "").join("") ?? "";
      if (!text) throw new AppError("ai_unavailable", "vertex_empty");
      return text;
    },
  };
}

async function fetchAccessToken(sa: z.infer<typeof serviceAccountSchema>, fetchImpl: typeof fetch): Promise<string> {
  const key = await importPKCS8(sa.private_key, "RS256");
  const now = Math.floor(Date.now() / 1000);
  const assertion = await new SignJWT({ scope: "https://www.googleapis.com/auth/cloud-platform" })
    .setProtectedHeader({ alg: "RS256", typ: "JWT" })
    .setIssuer(sa.client_email)
    .setAudience(sa.token_uri)
    .setIssuedAt(now)
    .setExpirationTime(now + 600)
    .sign(key);
  const res = await fetchImpl(sa.token_uri, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer", assertion }),
    redirect: "manual",
    signal: AbortSignal.timeout(10_000),
  });
  if (!res.ok) throw new AppError("ai_unavailable", `token_status_${res.status}`);
  const body = (await res.json()) as { access_token?: string };
  if (!body.access_token) throw new AppError("ai_unavailable", "token_missing");
  return body.access_token;
}
