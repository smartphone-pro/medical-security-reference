# Cloudflare の設定方針

画面（静的ファイル）と API（Worker）は同じ Cloudflare Worker から配信します（同一オリジン。CORS を開けない）。
ここでは、コード（`apps/api/wrangler.jsonc`）で管理している設定と、ダッシュボードで行う設定を分けて示します。

## コードで管理している設定

| 項目 | 設定 | ファイル |
|---|---|---|
| セキュリティヘッダ | CSP（`default-src 'none'`、`script-src 'self'`、`connect-src` は自分と Supabase のみ、`frame-ancestors 'none'`）、HSTS（ローカル以外）、`X-Content-Type-Options`、`Referrer-Policy: no-referrer`、`Permissions-Policy`、COOP/CORP | `apps/api/src/security/headers.ts` |
| キャッシュ | API 応答は `Cache-Control: no-store` | 同上 |
| リクエストの検査 | `Origin` の許可リスト、`Sec-Fetch-Site`、`Content-Type`、本文 64KB 上限 | `apps/api/src/security/auth.ts`、`src/index.ts` |
| 認証 | JWT を Supabase の公開鍵（JWKS）で検証、発行者・対象者を確認 | `apps/api/src/security/auth.ts` |
| レート制限 | 利用者ごとに API 120回/分、AI 10回/分（Workers Rate Limiting） | `wrangler.jsonc`（`ratelimits`） |
| API の公開範囲 | 許可リストにある DB 関数だけを、厳格な入力スキーマ（zod）付きで中継。DB 側でも権限を判定するため、これは多層防御の1つ（AI 連携の関数は Worker の鍵がなければ DB が拒否） | `apps/api/src/routes/rpc-schemas.ts` |
| 秘密情報 | `wrangler secret` で登録（API サーバーの鍵 `WORKER_RPC_KEY`、AI のサービスアカウント鍵）。`wrangler.jsonc` には置かない | — |
| 本番での http 拒否 | 本番設定で Supabase の URL が https でなければ起動しない | `apps/api/src/env.ts` |
| ログ | 構造化ログ（リクエスト ID・パス・結果コード）。本文・トークン・患者情報は出さない | `apps/api/src/index.ts` |

## ダッシュボード（または Terraform）で行う設定

### TLS

- 最小 TLS バージョン: **1.3**（システム運用編 13章 遵守事項⑥。業務端末側の対応が難しい場合のみ 1.2 を許容）
- 2省GL は、HTTPS の TLS の設定を CRYPTREC「TLS 暗号設定ガイドライン」の高セキュリティ型に準じたものにすることを挙げている（5.1.5「リスク対応策の設計」(イ)③）。1.2 を許容する場合は、暗号スイートをこれに合わせて絞る
- 「Always Use HTTPS」有効、HSTS は Worker のヘッダで付与
- オリジン（Supabase）への接続も TLS

### Cloudflare Access（Zero Trust）

業務システムはインターネットに公開せず、Access の背後に置くことを推奨します。

| 条件 | 設定例 | 目的 |
|---|---|---|
| 利用者 | 医療機関の IdP（Microsoft Entra ID 等）のグループ | 退職者・異動者を IdP 側の変更で即座に遮断 |
| 端末 | 端末証明書（mTLS）またはデバイスポスチャ（管理端末であること、OS の更新状況） | 運用 13章 遵守事項⑥の「クライアント認証、または同等以上の端末の識別・認証」への対応方針 |
| 場所 | 必要に応じて国・IP 範囲 | 想定外の場所からのアクセスを制限 |
| セッション | 8時間程度 | アプリ側のセッションとは独立に再認証 |

Access を使う場合も、アプリ側の二要素認証と RLS は外しません（多層防御）。

### WAF

- マネージドルール（Cloudflare Managed Ruleset、OWASP Core Ruleset）を有効化
- `/api/*` に対し、許可するメソッドを GET・POST に限定するカスタムルール
- 国外からのアクセスを想定しない場合は、国でのブロックまたはチャレンジ
- Bot 対策（スーパーボットファイトモード等）は業務端末への影響を確認してから有効化

### インシデント時の即時遮断

| 状況 | 操作 | 影響 |
|---|---|---|
| 特定利用者のアカウント乗っ取りの疑い | アプリで職員を無効化（`deactivate_staff`）＋ IdP でアカウント停止 | 当該利用者のみ |
| 特定 IP・地域からの攻撃 | WAF のカスタムルールでブロック | 当該送信元のみ |
| 原因不明の大量アクセス・情報漏えいの疑い | Access ポリシーを「全拒否」に変更、または Worker のルートを無効化 | 全利用者（業務停止。非常時の手順に従う） |
| AI 連携の異常 | Worker の環境変数で AI 機能を停止して再デプロイ | AI 要約のみ |

手順の全体は [incident-response.md](incident-response.md)。

## 確認事項

- Workers Rate Limiting は Cloudflare のロケーション単位で数えるため、厳密な上限ではない。総当たり対策の主役は Supabase 側のロック（15分5回）
- ログの保管: Workers のログをどこに送るか（Logpush の送り先とその保存場所）を決める。送り先も国内を前提にする
