#!/usr/bin/env node
/**
 * 書き出した監査ログ（audit-events.jsonl.enc）のハッシュチェーンを、DB を使わずに検証する。
 *
 *   CRYPT_PASSPHRASE_FILE=~/.msr/backup.pass node scripts/ops/verify-audit-export.mjs backups/<世代> \
 *     [--anchor <seq>:<row_hash>] [--ledger <アンカー台帳ファイル>]
 *
 * 確認すること:
 *   1. 先頭が seq 1 で、連番に欠番がない（古い行の削除も検出する）
 *   2. 各行の prev_hash が直前の行の row_hash と一致する（seq 1 の prev_hash は 0 埋め）
 *   3. row_hash = SHA-256(prev_hash || canonical の UTF-8) が成り立つ
 *   4. canonical の中の seq が行の seq と一致する
 *   5. manifest.json のチェックポイント（seq と row_hash）が書き出し内容と一致する
 *   6. --anchor / --ledger を指定した場合、DB の外に控えたアンカーとも一致する。
 *      台帳にあるのに書き出しに含まれない seq があれば、末尾の切り捨て（巻き戻し）として不一致にする
 * manifest のチェックポイントは同じ DB から同時に取るため、それだけでは DB ごとの書き換えを検出できない。
 * DB ごとの書き換えは、バックアップとは別の場所に保管した台帳（--ledger）との照合で検出する。
 */
import { createHash } from "node:crypto";
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";

const args = process.argv.slice(2);
const dir = args.find((a) => !a.startsWith("--"));
const anchorArg = args.includes("--anchor") ? args[args.indexOf("--anchor") + 1] : null;
const ledgerArg = args.includes("--ledger") ? args[args.indexOf("--ledger") + 1] : null;
if (!dir) {
  console.error("使い方: verify-audit-export.mjs <バックアップの世代ディレクトリ> [--anchor <seq>:<row_hash>]");
  process.exit(2);
}

const manifest = JSON.parse(readFileSync(join(dir, "manifest.json"), "utf8"));
const anchors = [{ label: "manifest のチェックポイント", seq: manifest.audit_checkpoint.seq, hash: manifest.audit_checkpoint.row_hash }];
if (anchorArg) {
  const [seq, hash] = anchorArg.split(":");
  anchors.push({ label: "指定したアンカー", seq: Number(seq), hash: hash.toLowerCase() });
}
if (ledgerArg) {
  // 台帳の1行: <UTC時刻> <seq>:<row_hash> <manifest の SHA-256>
  let text = "";
  try { text = readFileSync(ledgerArg, "utf8"); } catch { /* 初回は台帳がまだない */ }
  for (const [i, line] of text.split("\n").entries()) {
    if (!line.trim()) continue;
    const m = /^\S+ (\d+):([0-9a-f]{64})(?: \S+)?$/.exec(line.trim());
    if (!m) { console.error(`台帳 ${i + 1} 行目の形式が正しくありません`); process.exit(1); }
    anchors.push({ label: `台帳 ${i + 1} 行目のアンカー`, seq: Number(m[1]), hash: m[2] });
  }
}

const cryptPath = resolve(import.meta.dirname, "crypt.mjs");
const file = join(dir, "audit-events.jsonl.enc");

// 1回目: 認証タグの検証だけ行い、改ざんされた暗号文を解釈しない
await new Promise((ok, ng) => {
  const p = spawn(process.execPath, [cryptPath, "verify", file], { stdio: ["ignore", "ignore", "inherit"] });
  p.on("exit", (code) => (code === 0 ? ok() : ng(new Error("暗号ファイルの検証に失敗しました"))));
});

const child = spawn(process.execPath, [cryptPath, "decrypt", file], { stdio: ["ignore", "pipe", "inherit"] });
const lines = createInterface({ input: child.stdout, crlfDelay: Infinity });

const problems = [];
let prev = null;
let prevSeq = null;
let checked = 0;
const seen = new Map(); // アンカー確認用: seq -> row_hash

for await (const line of lines) {
  if (!line) continue;
  const row = JSON.parse(line);
  if (prevSeq === null && row.seq !== 1) problems.push(`先頭が seq 1 ではありません（seq ${row.seq} から始まる）`);
  const expectedPrev = prev ?? "0".repeat(64);
  if (prevSeq !== null && row.seq !== prevSeq + 1) problems.push(`連番の欠落: ${prevSeq} の次が ${row.seq}`);
  if (row.prev_hash !== expectedPrev) problems.push(`seq ${row.seq}: prev_hash が直前の行と一致しません`);
  const hash = createHash("sha256")
    .update(Buffer.from(row.prev_hash, "hex"))
    .update(Buffer.from(row.canonical, "utf8"))
    .digest("hex");
  if (hash !== row.row_hash) problems.push(`seq ${row.seq}: row_hash が内容と一致しません`);
  if (JSON.parse(row.canonical).seq !== row.seq) problems.push(`seq ${row.seq}: canonical 内の seq が一致しません`);
  if (anchors.some((a) => a.seq === row.seq)) seen.set(row.seq, row.row_hash);
  prev = row.row_hash;
  prevSeq = row.seq;
  checked++;
  if (problems.length > 20) break;
}
const exitCode = await new Promise((r) => child.on("exit", r));
if (exitCode !== 0) problems.push("復号に失敗しました");
if (checked === 0) problems.push("監査ログが空です");

for (const a of anchors) {
  if (!seen.has(a.seq)) problems.push(`${a.label}（seq ${a.seq}）が書き出しに含まれていません`);
  else if (seen.get(a.seq) !== a.hash) problems.push(`${a.label}（seq ${a.seq}）のハッシュが一致しません`);
}

if (problems.length) {
  console.error(`監査ログの検証: 不整合あり（${checked} 件を確認）`);
  for (const p of problems) console.error(`  - ${p}`);
  process.exit(1);
}
console.error(`監査ログの検証: 問題なし（${checked} 件、末尾 seq ${prevSeq}、アンカー ${anchors.length} 件一致）`);
