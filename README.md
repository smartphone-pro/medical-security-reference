# medical-security-reference

医療情報の安全管理ガイドライン（いわゆる3省2ガイドライン）の要件に沿って設計した、Web システムのセキュリティ **参考実装** です。

> **ご注意**
> - これは参考実装であり、実務での導入実績や、ガイドラインへの適合を示すものではありません。
> - ガイドラインの解釈は「設計上の対応方針」として示しています。判断を保留している点は [確認事項](docs/mapping.md#確認事項判断を保留しているもの) に列挙しています。
> - データはすべて架空です（患者・職員・事業所の名称を含む）。鍵・パスワードはリポジトリに含みません。

---

## 5分でわかる概要

**何を示すか**: 医療・介護の情報を扱う Web システムで、ガイドラインの要件を「画面の作り」ではなく **DB・API・運用手順で強制し、テストで確かめる** 設計。

### 見どころ（3点）

1. **権限を DB で強制し、テストで確かめる（RLS / RBAC）**
   事業所単位の分離、職種に応じた権限、二要素認証済みでなければ全拒否、管理者と監査担当の兼務禁止、権限付与の申請者と承認者の分離。
   判定は PostgreSQL の行レベルセキュリティと API 関数で行い、画面を迂回して API を直接呼んでも越えられないことを E2E で確認しています。
   → [役割と権限](docs/rbac-matrix.md)

2. **改ざんを検知できる監査ログ**
   誰が・いつ・どの患者の・何を見た／書いたかを記録。各行が直前の行のハッシュを含む **ハッシュチェーン** で、書換え・削除・挿入を検知します。
   バックアップ時には DB を使わない独立した検証も行います。バックアップとは別の場所に保管するアンカー台帳と照合すれば、DB ごとの書き換えや巻き戻しも検知できます（台帳の別保管は運用で行います）。
   → [監査ログ](docs/audit-log.md)

3. **生成 AI 連携のガードと、ガイドライン対応表**
   患者の同意の確認 → 識別子のマスキング（表記ゆれ対応）→ 残存チェック → **国内リージョン以外への送信をコードで拒否** → 出力の検証 → 下書きとしてのみ保存（医師が確認して確定）。送信記録に本文は残しません。
   AI 連携の DB 関数は API サーバーだけが持つ鍵がなければ動かないため、ブラウザから DB を直接呼んでもこの手順を迂回できません。
   各要件が「どの章・遵守事項に対応し、どのファイルで実装し、どのテストで確かめたか」を一覧にしています。
   → [ガイドライン要件と実装の対応表](docs/mapping.md)

### 構成

```
ブラウザ（React）
  │  TLS
Cloudflare（Access・WAF・レート制限） ─ Worker（apps/api）
  │   セキュリティヘッダ / JWT 検証 / RPC 許可リスト / AI ガード（AI 連携の DB 関数は Worker の鍵が必須）
  │  利用者本人のトークンで呼ぶ（サービスロール鍵は使わない）
Supabase
  ├ Auth（TOTP 必須・15分5回でロック）
  └ PostgreSQL
      ├ api      … 公開するのは関数だけ
      ├ private  … 業務データ（RLS・列暗号化・記録の版管理）
      └ audit    … 監査ログ（追記のみ・ハッシュチェーン）
生成 AI（東京・大阪リージョンのみ。マスキング済みの本文だけ）
```

### テスト

| 種類 | 件数 | 内容 |
|---|---|---|
| DB（pgTAP） | 137 | 権限・RLS、記録の真正性（確定・版・代行入力）、監査ログ（改ざんの模擬と検知）、緊急時アクセス（回数制限を含む）、列暗号化と鍵ローテーション、同意と AI（API サーバー以外からの呼び出し拒否）、認証フック（ロック）、権限管理 |
| API（Vitest） | 44 | セキュリティヘッダ、認証、許可リスト、入力検証、マスキング、国内リージョン固定、プロンプトインジェクション、出力検証 |
| 画面（Vitest） | 9 | 役割に応じたメニュー、無操作30分の自動ログアウト |
| E2E（Playwright） | 8 | ログイン（TOTP）→ 役割別の操作、他事業所への API 直接呼び出しの拒否、緊急時アクセスと事後レビュー |
| 復元訓練 | 9 項目 | 暗号化バックアップ → 別 DB に復元 → 監査ログ検証（DB 内・DB 外）→ 件数照合 → 退避鍵だけで復号 |

CI では加えて gitleaks（全履歴）・Semgrep・OSV-Scanner・pnpm audit・CodeQL・SBOM 生成を実行し、アクションはコミット SHA で固定しています。

---

## 主な設計

| 要件の例（第7.0版） | 設計上の対応方針 |
|---|---|
| 二要素認証（システム運用編 14章 遵守事項⑤） | TOTP 必須。JWT が `aal2` でなければ DB 側で全拒否 |
| 一定回数の失敗でロック（同 ⑥(6)） | 認証フックで15分5回。ロック中も通常の認証失敗と同じ応答（アカウントの有無を推測させない） |
| 記録の確定・更新履歴・代行入力（同 ⑨） | 版は追記のみ。確定は確認した版番号を必須に。代行入力は依頼者と入力者を両方記録 |
| アクセスログと改ざん防止（同 17章 ①②） | 参照も記録。ハッシュチェーン、更新・削除の拒否 |
| 非常時のアカウント・機能（同 11章 ①(1)〜(3)） | 共有アカウントを作らず、本人による理由付き・30分・読み取りのみの緊急時アクセスと事後レビュー |
| 数世代・複数方式のバックアップと復元手順（同 11章 ①(6)、Q&A Q24） | 暗号化した論理バックアップの世代管理と、自動の復元訓練 |
| 保存場所（企画管理編 7章 遵守事項⑤）と生成 AI（企画管理編 Q&A Q18） | DB は国内リージョン。AI は契約に加えて送信先を国内リージョンにコードで固定 |

全体は [docs/mapping.md](docs/mapping.md) を参照してください。

## 文書

| 文書 | 内容 |
|---|---|
| [mapping.md](docs/mapping.md) | ガイドライン要件 → 設計上の対応方針 → 実装 → 検証。提供事業者向けの2省GL（第2.0版）との対応、確認事項 |
| [besshi2-checklist.md](docs/besshi2-checklist.md) | 2省GL 別紙2 の対策項目（大項目44）との対応。未対応・代替の項目と理由 |
| [threat-model.md](docs/threat-model.md) | 脅威モデル（STRIDE）と残るリスク |
| [shared-responsibility.md](docs/shared-responsibility.md) | 医療機関・開発事業者・クラウド事業者の責任分界 |
| [rbac-matrix.md](docs/rbac-matrix.md) | 役割と権限 |
| [audit-log.md](docs/audit-log.md) | 監査ログとハッシュチェーン、その限界 |
| [auth-policy.md](docs/auth-policy.md) | 認証方針（パスワード・二要素認証・セッション） |
| [key-management.md](docs/key-management.md) | 鍵の種類とライフサイクル、退避 |
| [cloudflare.md](docs/cloudflare.md) | Cloudflare の設定方針（TLS・Access・WAF・遮断手順） |
| [data-residency.md](docs/data-residency.md) | データの保存場所と、AI 送信先の国内固定 |
| [ai-vendor-assessment.md](docs/ai-vendor-assessment.md) | 生成 AI 事業者の評価項目と利用条件 |
| [backup-restore.md](docs/backup-restore.md) | バックアップ・復元訓練・RPO/RTO |
| [incident-response.md](docs/incident-response.md) | インシデント対応手順と訓練シナリオ |
| [review-checklist.md](docs/review-checklist.md) | 既存システムの簡易セキュリティレビュー手順 |
| [onboarding-30days.md](docs/onboarding-30days.md) | 参画後30日の進め方 |
| [templates/](docs/templates/) | 安全管理規程のたたき台、アクセス権管理台帳、棚卸し手順、教育訓練計画、委託先評価シート |

## 動かし方（ローカル）

必要なもの: Node.js 22 以上、pnpm、Docker

```bash
pnpm install
pnpm exec supabase start          # ローカルの Supabase（マイグレーションを適用）
pnpm seed:demo                    # 架空の職員8名・患者4名を作成（パスワード・TOTP の秘密値・API サーバーの鍵は Git 管理外のファイルへ）
pnpm --filter @msr/web build
cd apps/api && pnpm exec wrangler dev   # http://127.0.0.1:8787
```

ログイン情報は `.demo-credentials.local.json`（Git 管理外）にあります。確認コードは次で表示できます。

```bash
node scripts/dev/totp-code.mjs doctor   # doctor / nurse / clerk / admin / auditor / doctor_b / auditor_b
```

### テストの実行

```bash
pnpm test:db                                  # pgTAP（ローカル Supabase が起動していること）
pnpm -r run test                              # API・画面の単体テスト
pnpm test:e2e                                 # DB 再作成 → 架空データ → ビルド → Worker 起動 → Playwright
```

### バックアップと復元訓練

[docs/backup-restore.md](docs/backup-restore.md) を参照してください（`pnpm ops:backup` / `ops:key-escrow` / `ops:restore-drill`）。

## ディレクトリ

```
supabase/migrations   スキーマ・権限・RLS・監査ログ・暗号化・API 関数・認証フック
supabase/tests        pgTAP
apps/api              Cloudflare Worker（Hono）
apps/web              React（最小のデモ画面）
e2e                   Playwright
scripts/dev           架空データ投入・TOTP・E2E 実行
scripts/ops           バックアップ・鍵の退避・復元訓練・監査ログの DB 外検証
docs                  設計文書・運用文書・様式
```

## この実装が扱っていない範囲

- 物理的安全管理、端末管理（MDM）、院内ネットワーク・無線 LAN
- 電子署名・タイムスタンプ、紙媒体の電子化
- 患者向けの情報開示、地域連携・第三者提供
- 組織体制の構築や経営層の承認プロセスそのもの（文書のたたき台のみ）
- 本番環境へのデプロイ（Cloudflare・Supabase の本番設定は文書で方針を示すのみ。生成 AI は本番の接続を未検証で、ローカルでは模擬プロバイダを使用）
- 法定保存期間経過後の破棄の仕組み（本実装は追記のみで削除機能を持たない）
- 監査ログのアンカー台帳を別の場所に保管する仕組み（スクリプトは台帳ファイルへの追記と照合まで。保管先は運用で決める）

## ライセンス

[MIT](LICENSE)
