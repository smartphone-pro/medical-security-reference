# ガイドライン要件と実装の対応表

この表は、ガイドラインの要件に対して **この参考実装でどう設計したか（設計上の対応方針）** を示すものです。
ガイドラインへの「適合」を宣言するものではありません。実際の医療機関・事業者での適合判断は、
その組織のリスク評価・運用規程・契約と合わせて行う必要があります。

## 参照した文書

| 略称 | 文書 | 版 | 入手元 |
|---|---|---|---|
| 企画 | 医療情報システムの安全管理に関するガイドライン 企画管理編 | 第7.0版（令和8年6月29日 産情発0629第1号で策定通知） | https://www.mhlw.go.jp/content/10808000/001716292.pdf |
| 運用 | 同 システム運用編 | 第7.0版（令和8年6月） | https://www.mhlw.go.jp/content/10808000/001716295.pdf |
| 保守 | 同 保守委託機関編 | 第7.0版（令和8年6月） | https://www.mhlw.go.jp/content/10808000/001716297.pdf |
| 企画QA / 運用QA | 同 Q&A（企画管理編・システム運用編の各 Q&A。番号は編ごとに振られている） | 第7.0版 | https://www.mhlw.go.jp/content/10808000/001752355.pdf |
| 2省GL | 医療情報を取り扱う情報システム・サービスの提供事業者における安全管理ガイドライン | 第2.0版（令和7年3月） | https://www.meti.go.jp/policy/mono_info_service/healthcare/teikyoujigyousyagl.html |

- 厚生労働省ガイドラインの一覧: https://www.mhlw.go.jp/stf/shingi/0000516275_00006.html
- 章・遵守事項の番号は、上記 PDF の本文を取得して確認したもの（2026年12月時点）。
- **2省GL の条項番号は原文の確認が完了していないため、本表には記載していません**（下記「確認事項」参照）。
  2省GL は事業者側の義務（リスクマネジメント、サービス仕様適合開示書、責任分界など）を扱うため、
  事業者として参画する場合の対応は [shared-responsibility.md](shared-responsibility.md) に整理しています。

表記: 「遵守事項⑤」は各章冒頭の【遵守事項】の番号。テストのファイルはすべて `supabase/tests/`・`apps/*/test/`・`e2e/` 配下。

---

## 1. 利用者の識別・認証

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| 利用者の識別・認証を行う（運用 14章 遵守事項①） | Supabase Auth のメール＋パスワード認証。新規登録は無効（`enable_signup = false`）で、職員は管理者が作成 | `supabase/config.jsonc`（auth） | `e2e/app.spec.ts`「認証」 |
| 二要素認証（運用 14章 遵守事項⑤。令和9年4月1日時点で稼働が想定されるシステムの新規導入・更改時） | TOTP を必須化。API 側は JWT の `aal` が `aal2` でなければ全機能を拒否（DB 関数 `private.is_mfa()` で判定） | `supabase/migrations/…_authz_rls.sql`（`is_mfa`）、`apps/web/src/pages/MfaPage.tsx` | `001_privileges`・`010_rbac_rls`（aal1 では拒否）、E2E の全ログイン |
| 類推されにくいパスワードの制限・ハッシュ保存・運用者が推定できないこと（運用 14章 遵守事項⑥(1)(3)(5)） | 12文字以上・英大小文字と数字を必須。ハッシュ保存は Supabase Auth（bcrypt）に委ねる。運用者がパスワードを知り得る経路を作らない（デモ用の初期値も乱数で生成し Git 管理外に保存）。使い回しの禁止（同 ⑥(2)）はシステムで検出できないため、規程と教育で扱う（[templates/](templates/)） | `supabase/config.jsonc`、`scripts/dev/seed-demo.mjs` | 設定の目視確認 |
| 一定回数の失敗で一定時間ログイン不可（運用 14章 遵守事項⑥(6)） | 15分間に5回失敗でパスワード・TOTP とも受付停止。ロック中も Auth API は通常の認証失敗と同じ応答（`invalid_credentials`）を返し、画面も理由を区別しない。試行は監査ログに記録 | `…_auth_hooks.sql`（`hook_password_verification_attempt` / `hook_mfa_verification_attempt`） | `070_auth_hooks`、E2E「ログイン失敗時は理由を区別しない」 |
| 認証方法をリスク評価に基づいて採用・規程化（企画 13章 遵守事項①②） | 方針を文書化し、規程のたたき台に反映 | [auth-policy.md](auth-policy.md)、[templates/safety-management-rules.md](templates/safety-management-rules.md) | レビュー |
| 長時間離席時の不正利用防止（運用 12章 遵守事項⑥） | 画面で操作（キー・クリック・スクロール・タッチ）が30分ないと自動ログアウト。加えてアクセストークン15分、トークン更新の間隔30分・最長12時間でセッション終了。セッションはタブを閉じると消える `sessionStorage` に保持 | `apps/web/src/idle.ts`、`supabase/config.jsonc`（sessions）、`apps/web/src/supabase.ts` | `apps/web/src/idle.test.ts`、設定の目視確認 |

## 2. アクセス権限の管理

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| 利用権限は資格・権限規程に応じて管理し、所属部署の申請と管理者の確認を経て付与（企画 13章 遵守事項④、運用 14章 遵守事項④） | 役割（医師・看護師・事務・管理者・監査担当）を事業所単位で付与。申請者（`requested_by`）と承認者（`approved_by`）を必須とし、両者が同じ人であること・自分自身への付与・職種と役割の不一致（例: 看護師に医師権限）を拒否 | `api.grant_role`（`requester_must_differ`・`self_grant_forbidden`・`qualification_mismatch`）、`private.role_assignments` | `080_access_management` |
| 管理権限や ID の安全管理（企画 13章 遵守事項⑥） | 管理者と監査担当の兼務を禁止（職務分掌）。管理者は患者情報を閲覧できない。管理権限の一覧は棚卸しレポートで出せる | `api.grant_role`（`segregation_of_duties`）、RLS | `010_rbac_rls`、`080_access_management` |
| 医療機関等への所属を前提とした管理（企画 13章 遵守事項③） | 職員の無効化で全権限を取り消し、ログインも停止（Auth 側の ban）。他の事業所でも有効な権限を持つ職員は、自事業所の管理者だけでは無効化できない | `api.deactivate_staff` | `080_access_management` |
| ID の台帳管理と定期的な棚卸し、不要 ID の削除（企画 13章 遵守事項⑦、運用 14章 遵守事項⑧） | 棚卸し画面で「期限切れ」「90日以上未使用」「無効化済み職員の残存権限」を自動で指摘。権限には有効期限を設定可能 | `api.access_review`、`apps/web/src/pages/AccessView.tsx` | `080_access_management`、E2E「監査担当」 |
| 利用者の認証及びアクセス権限等に関する規程に沿った制御（企画 13章 遵守事項①。規程に「事業所単位でのアクセス範囲」を定める前提） | 行レベルセキュリティ（RLS）で事業所単位に分離。画面ではなく DB で強制する | `…_authz_rls.sql` | `010_rbac_rls`、E2E「他事業所の患者は API を直接呼んでも取得できない」 |

役割ごとの権限は [rbac-matrix.md](rbac-matrix.md)。

## 3. 記録の真正性（確定・更新履歴・代行入力）

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| 確定時に入力者・確定者の識別情報と信頼できる時刻源の作成日時を記録（運用 14章 遵守事項⑨(1)(a)） | 版ごとに入力者・確定者・作成日時を DB 側で記録（時刻は DB サーバの `now()`。クライアントの時刻は使わない） | `private.record_versions`、`api.finalize_record` | `020_record_integrity` |
| 内容を十分に確認して確定（運用 14章 遵守事項⑨(1)(b)） | 確定 API は「確認した版番号」を必須とし、確認後に別の版が追加されていたら確定を拒否（`version_changed`） | `api.finalize_record(p_confirmed_version)` | `020_record_integrity` |
| 確定は権限を持つ利用者に限定（運用 14章 遵守事項⑨(1)(c)） | 経過記録は医師、看護記録は看護師のみ確定可。事務職は確定できない | `api.finalize_record` | `020_record_integrity` |
| 書換え・消去の防止と原状回復（運用 14章 遵守事項⑨(1)(d)、運用QA Q36） | 版は追記のみ（UPDATE・DELETE をトリガーで拒否）。訂正は新しい版として理由付きで追加し、過去の版はすべて参照可能 | `record_versions_guard`、`api.amend_record` | `020_record_integrity` |
| 更新履歴の保存と順序性（運用 14章 遵守事項⑨(3)(4)） | 版番号を連番で付与。履歴 API で全版を時系列で取得 | `api.record_history` | `020_record_integrity` |
| 代行入力の管理情報を都度記録し、確定者が内容を確認して確定（運用 14章 遵守事項⑨(5)(6)） | 事務職の代行入力は依頼者（医師）の指定を必須とし、誰の代行を誰がいつ行ったかを版に記録。確定は依頼者の医師のみ（他の医師は `requester_only` で拒否） | `api.create_record(p_on_behalf_of)`、`api.finalize_record`、`record_versions.on_behalf_of` | `020_record_integrity` |
| 記録の確定に関する規程（企画 13章 遵守事項⑧） | 規程のたたき台に確定手順・代行入力・確定者不在時の扱いを記載 | [templates/safety-management-rules.md](templates/safety-management-rules.md) | レビュー |
| 生成 AI の出力の扱い | AI の要約は「下書き」としてのみ保存でき、医師が内容を確認して確定する（出典のある要件ではなく、真正性の考え方を AI 出力に適用した設計） | `api.save_ai_draft` | `060_consent_ai`、E2E「AI要約（下書き）」 |

## 4. 証跡（アクセスログ）と改ざん防止

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| ログイン時刻・アクセス時間・操作した医療情報が特定できるアクセスログ（運用 17章 遵守事項①） | 参照（患者情報・記録の閲覧）と更新の両方を記録。誰が・いつ・どの患者の・何に・どの経路（通常／緊急時アクセス）で、を残す。ログインの成功・失敗も記録 | `private.log_event`、`private.audit_row_change`、認証フック | `030_audit_log`、`070_auth_hooks` |
| ログへのアクセス制限と不当な削除・改ざん・追加の防止（運用 17章 遵守事項②、企画 5章 遵守事項②） | 閲覧は監査担当のみ。UPDATE・DELETE・TRUNCATE をトリガーで拒否。各行に直前行のハッシュを連結したハッシュチェーン（SHA-256）を持たせ、改ざん・削除・挿入を検知 | `…_audit_log.sql`（`audit.events`、`audit.verify_chain`） | `030_audit_log`（トリガーを外して改ざんを模擬し検知できることを確認） |
| 信頼できる時刻（運用 17章 遵守事項③） | 記録時刻は DB サーバ側で付与。サーバの時刻同期はクラウド事業者の管理範囲（責任分界に記載） | `audit.events.occurred_at` | [shared-responsibility.md](shared-responsibility.md) |
| 証跡のレビュー（企画 5章 遵守事項③、運用 17章 遵守事項④） | 監査画面でハッシュチェーン検証・緊急時アクセスの事後レビュー・ログ閲覧。レビュー手順は運用文書に記載 | `apps/web/src/pages/AuditView.tsx` | E2E「緊急時アクセスと事後レビュー」 |
| アクセスログの改ざん防止（運用 17章 遵守事項②。ハッシュ・変更履歴で検知・追跡する考え方は運用QA Q31 を参考。同QAの参照先は通信の 13章⑨⑩） | DB 内の検証に加え、バックアップ時に監査ログを書き出し、DB を使わずにハッシュチェーンを検証（先頭が seq 1 であることも確認）。バックアップとは別に保管するアンカー台帳（`AUDIT_ANCHOR_LEDGER`）との照合で、DB ごとの書き換え・巻き戻しも検知 | `scripts/ops/verify-audit-export.mjs` | `backup.sh` 実行時に自動検証（台帳の別保管は運用） |

詳細は [audit-log.md](audit-log.md)。

## 5. 非常時のアクセス（緊急時アクセス）

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| 非常時のユーザアカウントや非常時用機能の手順整備（運用 11章 遵守事項①(1)） | 共有の非常用アカウントを作らず、本人のアカウントで「理由を記録して一時的に参照範囲を広げる」方式（ブレークグラス） | `api.start_break_glass` | `040_break_glass` |
| 通常時に不適切に使われないよう管理し、使用されたら検知・監査（運用 11章 遵守事項①(2)） | 理由20文字以上を必須、30分で失効、読み取りのみ、24時間に3回まで、通常権限で見られる患者には使えない。開始・閲覧はすべて記録し、患者の所属事業所の監査担当が事後レビュー | `api.start_break_glass`、`api.review_break_glass` | `040_break_glass`、E2E |
| 正常復帰後は継続使用できないように（運用 11章 遵守事項①(3)） | セッションは時間で自動失効し、延長はできない（DB の制約で上限60分） | `break_glass_sessions` の CHECK 制約 | `040_break_glass` |

## 6. 暗号化と鍵管理

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| 保存時の暗号化（出典のある遵守事項ではなく、漏えい時の影響を小さくするための多層防御。通信時の「情報そのものに対する暗号化」（運用 13章 遵守事項⑧）と同じ考え方を保存データに適用） | 氏名・住所・電話番号などの直接識別子と診療記録の本文を列単位で暗号化（AES-256、同じ平文でも毎回異なる暗号文）。データ鍵は Vault に保存し版管理 | `…_column_encryption.sql` | `050_encryption` |
| 鍵のライフサイクル管理（企画QA Q40） | 鍵の生成・ローテーション（全件再暗号化）・退避（別パスフレーズ・別保管者）・退避鍵による復号確認を手順化 | `private.rotate_data_key`、`scripts/ops/key-escrow.sh`、`scripts/ops/restore-drill.sh` | `050_encryption`、復元訓練 |
| FIPS 140-3 Level 1 相当以上の暗号モジュール（運用QA Q43） | 参考実装の pgcrypto はこの要件を満たすか未評価。本番ではクラウドの KMS（認証取得済みモジュール）によるエンベロープ暗号化を推奨（確認事項） | — | [key-management.md](key-management.md) |
| 通信の暗号化（運用 13章 遵守事項⑥：TLS1.3 以上、クライアント認証または同等の端末識別） | ブラウザ〜Cloudflare は TLS1.3 のみを推奨設定とし、端末制限は Cloudflare Access（端末証明書・デバイスポスチャ）で行う方針。Worker〜Supabase も TLS（設定で http を拒否） | `apps/api/src/env.ts`（本番で http を拒否）、[cloudflare.md](cloudflare.md) | `apps/api/test/app.test.ts` |
| 通信で改ざんされていないことの保証、中間者攻撃の防止（運用 13章 遵守事項⑨⑩） | TLS に加え HSTS、厳格な CSP、フレーム埋め込み拒否、`Origin`・`Sec-Fetch-Site` の検査、本文サイズ上限 | `apps/api/src/security/headers.ts`、`auth.ts` | `apps/api/test/app.test.ts`、E2E「セキュリティヘッダ」 |

## 7. バックアップと非常時の復旧

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| 重要ファイルの数世代バックアップを複数方式で確保し、一部はマルウェアの影響が及ばない手段で管理、復元手順を整備（運用 11章 遵守事項①(6)、18章 遵守事項①） | 暗号化した論理バックアップを世代管理（最低3世代、既定7世代）。クラウドの自動バックアップと別方式で、オフライン／書き換え不可の保管先へ複製する手順を記載 | `scripts/ops/backup.sh` | CI で毎回実行 |
| バックアップを本番から分離し、定期的に復元試験。3-2-1 ルール（運用QA Q24） | 復元訓練スクリプトで、ハッシュ照合 → 認証タグ検証 → 別 DB への復元 → 監査ログ検証 → 件数照合 → 退避鍵での復号、を自動確認し記録を残す | `scripts/ops/restore-drill.sh` | CI で毎回実行（結果をジョブの要約に出力） |
| バックアップを運用管理規程に基づき管理（運用 12章 遵守事項④） | RPO/RTO・保管場所・保管者・訓練頻度を文書化 | [backup-restore.md](backup-restore.md) | レビュー |
| 非常時の対応方針・BCP、訓練と事後検証（企画 11章 遵守事項①⑥⑨） | 初動・封じ込め・復旧・報告の手順と訓練シナリオを用意 | [incident-response.md](incident-response.md) | 机上訓練 |
| インシデント時の遮断・隔離・復元（運用 18章 遵守事項①） | Cloudflare で即時に遮断できる手順（WAF ルール・Access ポリシー）と、鍵の失効・ローテーション手順 | [incident-response.md](incident-response.md)、[cloudflare.md](cloudflare.md) | 机上訓練 |

## 8. 外部保存・委託・生成 AI

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| 保存された情報を格納する機器が国内法の適用及び執行の及ぶ範囲にある（企画 7章 遵守事項⑤） | DB・バックアップは国内リージョン（東京）で作成する方針。リージョンはプロジェクト作成時に選ぶ設定で、このリポジトリでは固定できないため、構築時に確認する | [data-residency.md](data-residency.md) | — |
| 生成 AI への入力が学習等のために保存されないことが契約等で担保されていれば、国内法の適用は必須ではない（企画QA Q18） | それでもなお、**送信先を国内リージョンに限定**（許可リスト外はアプリが送信を拒否）、送信前に識別子をマスキング、患者の同意がなければ送信しない、送信ログには本文を残さない、の多重の対策をとる | `apps/api/src/ai/`（`region-policy.ts`・`masking.ts`・`prompt.ts`・`output-guard.ts`）、`api.get_ai_context`（同意確認） | `apps/api/test/region-policy.test.ts`・`masking.test.ts`・`prompt-output.test.ts`、`060_consent_ai` |
| 委託先の選定時の確認事項（企画 7章 遵守事項⑥ a〜g） | 生成 AI 事業者も委託先と同等に評価するシートを用意 | [ai-vendor-assessment.md](ai-vendor-assessment.md)、[templates/vendor-assessment.md](templates/vendor-assessment.md) | レビュー |
| 保守作業での個人情報の扱い（運用 10章 遵守事項①③） | 本番データを開発・検証に使わない（ダミーデータのみ）。サービスロール鍵を API から使わず、運用者の直接操作は専用手順・記録を前提とする | `apps/api/src/db.ts`（利用者本人のトークンで DB を呼ぶ） | コードレビュー |

## 9. ソフトウェアの構成管理・脆弱性対策

| 要件（出典） | 設計上の対応方針 | 実装 | 検証 |
|---|---|---|---|
| システムを構成するソフトウェアを明らかにし、改訂履歴と導入作業の妥当性を検証するプロセス（運用 9章 遵守事項①②） | SBOM（CycloneDX・SPDX）を CI で生成。依存の追加・更新は PR で差分レビュー（ライセンス・脆弱性） | `.github/workflows/security.yml`（sbom・dependency-review） | CI |
| セキュリティパッチ等の適切な適用（運用 8章 遵守事項③） | 依存関係の既知脆弱性を毎週と PR ごとに検査（OSV-Scanner・pnpm audit）。更新は Dependabot（7日の待機期間付き） | `.github/workflows/security.yml`、`.github/dependabot.yml` | CI |
| サプライチェーン管理（企画 9.2） | 公開から7日未満のパッケージ版を入れない、推移的依存の外部ソース（git・URL）を禁止、CI のアクションはコミット SHA で固定 | `pnpm-workspace.yaml`、各ワークフロー | CI（`--frozen-lockfile` でポリシー検査） |
| 秘密情報の混入防止 | gitleaks で全履歴を検査。鍵・パスワードは `.gitignore` 対象のローカルファイルのみ | `.github/workflows/security.yml` | CI |

---

## 確認事項（判断を保留しているもの）

| # | 内容 | 理由・次の対応 |
|---|---|---|
| 1 | 2省GL 第2.0版の条項との対応 | 原文 PDF の自動取得ができなかったため未記載。原文を確認後、事業者側の対応（リスクマネジメント、サービス仕様適合開示書、責任分界）を条項番号付きで追記する |
| 2 | pgcrypto が FIPS 140-3 Level 1 相当以上の暗号モジュールに該当するか（運用QA Q43） | 未評価。本番では認証取得済みの KMS によるエンベロープ暗号化を推奨（[key-management.md](key-management.md)） |
| 3 | 運用 14章 遵守事項⑤のサーバ OS の二要素認証 | マネージドサービス（Supabase・Cloudflare）では OS に利用者がログインしない。管理コンソールの二要素認証で代替する方針だが、相当性の判断は医療機関側の確認が必要 |
| 4 | 運用 13章 遵守事項⑥の「クライアント証明書を利用した TLS クライアント認証、またはこれと同等以上の端末の識別・認証」 | Cloudflare Access の端末証明書・デバイスポスチャで対応する方針。採用する方式は医療機関の端末管理の実態に合わせて決める |
| 5 | 電子署名（運用 15章、企画 14章） | 本実装の対象外。法令で記名・押印が求められる文書を扱う場合は、要件を満たす電子署名サービスとの連携が別途必要 |
| 6 | Supabase の認証フック（パスワード・TOTP 試行）の提供範囲 | ローカル環境で動作を確認済み。本番の契約プランで同じフックが使えるかは要確認。使えない場合は Worker 側のレート制限と Cloudflare の WAF で代替 |
| 7 | 生成 AI 事業者の契約条件（学習への不使用・保存期間・国内処理） | 実際の事業者・契約に基づき [ai-vendor-assessment.md](ai-vendor-assessment.md) の評価シートで確認する |
| 8 | 保存期間と破棄（企画 8章、運用 7章 遵守事項⑨〜⑪） | 本実装は削除機能を持たない（追記のみ）。法定保存期間の経過後の破棄手順は、医療機関の規程に合わせて別途設計する |

## この実装が扱っていない範囲

- 物理的安全管理（運用 12章 遵守事項①〜③）・端末管理（運用 8章、7章）・無線 LAN（運用 13章 遵守事項⑬）
- 電子署名・タイムスタンプ（運用 15章）、紙媒体の電子化（運用 16章）
- 患者への情報開示の仕組み、地域連携・第三者提供の仕組み
- 組織体制（企画管理者・CSIRT の設置）、経営層の承認プロセス（経営管理編）。文書のたたき台のみ用意
