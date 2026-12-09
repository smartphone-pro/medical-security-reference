#!/usr/bin/env node
// ローカル専用: デモ用の職員・患者（すべて架空）を作成する。
//   - パスワードは実行のたびに乱数で生成し、.demo-credentials.local.json（Git 管理外）にだけ保存する
//   - 各職員の二要素認証（TOTP）も登録し、その秘密値も同じファイルにだけ保存する
//   - 実行前に `pnpm exec supabase db reset` で DB を初期化しておくこと
import { execFileSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { totp } from "./totp.mjs";

const root = resolve(import.meta.dirname, "../..");
const status = JSON.parse(execFileSync("pnpm", ["exec", "supabase", "status", "-o", "json"], { cwd: root, encoding: "utf8" }));
const API = status.API_URL;
if (!/^http:\/\/(127\.0\.0\.1|localhost):\d+$/.test(API)) throw new Error("ローカルの Supabase 以外には実行しない");
const SERVICE = status.SERVICE_ROLE_KEY;
const PUBLISHABLE = status.PUBLISHABLE_KEY;
const projectId = /"project_id": "([^"]+)"/.exec(readFileSync(resolve(root, "supabase/config.jsonc"), "utf8"))[1];

const password = () => `${randomBytes(18).toString("base64url")}Aa1`;

const people = [
  { key: "setup", email: "setup@demo.invalid", name: "初期設定担当（デモ）", employee: "DEMO-SETUP", profession: "it", roles: [] },
  { key: "doctor", email: "doctor@demo.invalid", name: "デモ 医師A", employee: "DEMO-D001", profession: "physician", roles: [["A", "doctor"]] },
  { key: "nurse", email: "nurse@demo.invalid", name: "デモ 看護師A", employee: "DEMO-N001", profession: "nurse", roles: [["A", "nurse"]] },
  { key: "clerk", email: "clerk@demo.invalid", name: "デモ 事務A", employee: "DEMO-C001", profession: "clerical", roles: [["A", "clerk"]] },
  { key: "admin", email: "admin@demo.invalid", name: "デモ 管理者A", employee: "DEMO-M001", profession: "it", roles: [["A", "admin"]] },
  { key: "auditor", email: "auditor@demo.invalid", name: "デモ 監査担当A", employee: "DEMO-U001", profession: "auditor", roles: [["A", "auditor"]] },
  { key: "doctor_b", email: "doctor-b@demo.invalid", name: "デモ 医師B", employee: "DEMO-D101", profession: "physician", roles: [["B", "doctor"]] },
  { key: "auditor_b", email: "auditor-b@demo.invalid", name: "デモ 監査担当B", employee: "DEMO-U101", profession: "auditor", roles: [["B", "auditor"]] },
];

async function http(path, { method = "GET", token = SERVICE, apikey = SERVICE, body } = {}) {
  const res = await fetch(`${API}${path}`, {
    method,
    headers: { apikey, Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await res.text();
  if (!res.ok) throw new Error(`${method} ${path} -> ${res.status} ${text.slice(0, 200)}`);
  return text ? JSON.parse(text) : null;
}

function psql(sql) {
  return execFileSync("docker", ["exec", "-i", `supabase_db_${projectId}`, "psql", "-U", "postgres", "-d", "postgres",
    "-v", "ON_ERROR_STOP=1", "-X", "-q", "-At"], { input: sql, encoding: "utf8" });
}
const q = (s) => `'${String(s).replace(/'/g, "''")}'`;

// 1. 認証ユーザー
const creds = {};
for (const p of people) {
  const pw = password();
  const user = await http("/auth/v1/admin/users", {
    method: "POST", body: { email: p.email, password: pw, email_confirm: true },
  });
  p.id = user.id;
  creds[p.key] = { email: p.email, password: pw, name: p.name };
}

// 2. 職員・事業所・権限・患者・同意・記録（すべて架空）
const id = (k) => q(people.find((p) => p.key === k).id);
psql(`
begin;
insert into private.facilities (code, name) values
  ('SAMPLE-A', 'サンプル診療所A（架空）'), ('SAMPLE-B', 'サンプル事業所B（架空）');
${people.map((p) => `insert into private.staff (id, employee_no, display_name, profession) values (${q(p.id)}, ${q(p.employee)}, ${q(p.name)}, ${q(p.profession)});`).join("\n")}
${people.flatMap((p) => p.roles.map(([f, role]) => `
insert into private.role_assignments (staff_id, facility_id, role, requested_by, approved_by)
select ${q(p.id)}, id, ${q(role)}, ${id("setup")}, ${id("setup")} from private.facilities where code = 'SAMPLE-${f}';`)).join("\n")}

create temp table demo_patients (mrn text, fac text, name text, kana text, birth date, sex text, address text, phone text);
insert into demo_patients values
  ('A-0001', 'A', '見本 一郎', 'ミホン イチロウ', '1948-04-05', 'M', '架空県架空市中央1-2-3', '000-0000-0001'),
  ('A-0002', 'A', '見本 花子', 'ミホン ハナコ', '1952-11-20', 'F', '架空県架空市北町4-5-6', '000-0000-0002'),
  ('A-0003', 'A', '試験 次郎', 'シケン ジロウ', '1939-07-14', 'M', '架空県仮名町7-8', '000-0000-0003'),
  ('B-0001', 'B', '仮名 三郎', 'カメイ サブロウ', '1945-02-28', 'M', '架空県例示市9-10', '000-0000-0004');
insert into private.patients (facility_id, mrn, name_enc, name_kana_enc, address_enc, phone_enc, key_version, birth_date, sex)
select f.id, d.mrn, private.encrypt_text(d.name), private.encrypt_text(d.kana), private.encrypt_text(d.address),
       private.encrypt_text(d.phone), private.active_key_version(), d.birth, d.sex
from demo_patients d join private.facilities f on f.code = 'SAMPLE-' || d.fac;

insert into private.consents (patient_id, facility_id, purpose, granted, obtained_by, method, note)
select p.id, p.facility_id, 'external_ai_processing', true, ${id("clerk")}, 'written', 'デモ用の同意記録'
from private.patients p where p.mrn = 'A-0001';

create temp table demo_records (mrn text, author text, body text);
insert into demo_records values
  ('A-0001', ${id("doctor")}, '見本一郎さん。頭痛と軽いふらつきで受診。BP 148/86、神経学的所見に明らかな異常なし。' ||
     '家族（長男さん）から連絡先 000-0000-0001 で経過確認の依頼あり。頭部MRIを予約し、降圧薬を継続。2週間後に再診。'),
  ('A-0002', ${id("doctor")}, '定期受診。めまいの訴えは改善。内服継続。次回1か月後。'),
  ('B-0001', ${id("doctor_b")}, '訪問時、転倒歴なし。服薬は概ね良好。');
with r as (
  insert into private.records (patient_id, facility_id, kind, created_by)
  select p.id, p.facility_id, 'progress_note', d.author::uuid from demo_records d join private.patients p on p.mrn = d.mrn
  returning id, patient_id
)
insert into private.record_versions (record_id, version, body_enc, key_version, entered_by)
select r.id, 1, private.encrypt_text(d.body), private.active_key_version(), d.author::uuid
from r join private.patients p on p.id = r.patient_id join demo_records d on d.mrn = p.mrn;
commit;
`);

// 3. 二要素認証（TOTP）の登録
for (const p of people) {
  const c = creds[p.key];
  const session = await http("/auth/v1/token?grant_type=password", {
    method: "POST", token: PUBLISHABLE, apikey: PUBLISHABLE, body: { email: c.email, password: c.password },
  });
  const factor = await http("/auth/v1/factors", {
    method: "POST", token: session.access_token, apikey: PUBLISHABLE, body: { factor_type: "totp", friendly_name: "demo" },
  });
  const challenge = await http(`/auth/v1/factors/${factor.id}/challenge`, {
    method: "POST", token: session.access_token, apikey: PUBLISHABLE, body: {},
  });
  await http(`/auth/v1/factors/${factor.id}/verify`, {
    method: "POST", token: session.access_token, apikey: PUBLISHABLE,
    body: { challenge_id: challenge.id, code: totp(factor.totp.secret) },
  });
  c.totp_secret = factor.totp.secret;
}

// 4. ローカル設定ファイル（すべて Git 管理外）
writeFileSync(resolve(root, ".demo-credentials.local.json"), JSON.stringify(creds, null, 2), { mode: 0o600 });
writeFileSync(resolve(root, "apps/web/.env.local"), `VITE_SUPABASE_URL=${API}\nVITE_SUPABASE_PUBLISHABLE_KEY=${PUBLISHABLE}\n`);
// API サーバー（Worker）の鍵: 乱数で作り、Worker には鍵を、DB には SHA-256 だけを渡す
const workerKey = randomBytes(32).toString("base64url");
const workerKeyHash = createHash("sha256").update(workerKey, "utf8").digest("hex");
psql(`insert into private.worker_credentials (key_sha256) values (${q(workerKeyHash)})
      on conflict (id) do update set key_sha256 = excluded.key_sha256, rotated_at = now();`);
writeFileSync(resolve(root, "apps/api/.dev.vars"),
  `SUPABASE_PUBLISHABLE_KEY=${PUBLISHABLE}\nWORKER_RPC_KEY=${workerKey}\n`, { mode: 0o600 });
console.log(`デモデータを作成しました（職員 ${people.length} 名・患者 4 名、すべて架空）。`);
console.log("ログイン情報: .demo-credentials.local.json（Git 管理外。二要素認証コードは scripts/dev/totp-code.mjs で表示）");
