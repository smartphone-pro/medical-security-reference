#!/usr/bin/env node
/**
 * バックアップ用の暗号化・復号（AES-256-GCM、鍵はパスフレーズから scrypt で導出）。
 *
 *   node scripts/ops/crypt.mjs encrypt <出力ファイル>   … 標準入力を暗号化してファイルへ
 *   node scripts/ops/crypt.mjs decrypt <入力ファイル>   … 復号して標準出力へ（改ざんがあれば終了コード 1）
 *   node scripts/ops/crypt.mjs verify  <入力ファイル>   … 復号できるか（認証タグが正しいか）だけを確認
 *
 * パスフレーズは環境変数 CRYPT_PASSPHRASE_FILE が指すファイルから読む（コマンドライン引数には載せない）。
 * ファイルは本人のみ読み取り可（chmod 600）であることを確認する。
 *
 * 形式: "MSRENC1\n"(8) | salt(16) | nonce(12) | 暗号文 | 認証タグ(16)。ヘッダ全体を AAD に含める。
 * 平文をディスクに書かないよう、入出力はストリームで扱う。
 * 注意: decrypt はタグ検証の前に平文を出力し始める。復元時は先に verify を通してから decrypt を使うこと。
 */
import { createCipheriv, createDecipheriv, randomBytes, scryptSync } from "node:crypto";
import { closeSync, createReadStream, createWriteStream, openSync, readFileSync, readSync, renameSync, statSync, unlinkSync } from "node:fs";
import { Transform, Writable } from "node:stream";
import { pipeline } from "node:stream/promises";

const MAGIC = Buffer.from("MSRENC1\n");
const SALT_LEN = 16;
const NONCE_LEN = 12;
const TAG_LEN = 16;
const HEADER_LEN = MAGIC.length + SALT_LEN + NONCE_LEN;
const SCRYPT = { N: 2 ** 17, r: 8, p: 1, maxmem: 256 * 1024 * 1024 };

function fail(message) {
  process.stderr.write(`crypt: ${message}\n`);
  process.exit(1);
}

function passphrase() {
  const file = process.env.CRYPT_PASSPHRASE_FILE;
  if (!file) fail("CRYPT_PASSPHRASE_FILE が未設定です");
  const st = statSync(file);
  if (process.platform !== "win32" && (st.mode & 0o077) !== 0) fail(`${file} は本人以外も読める権限です（chmod 600 にしてください）`);
  const value = readFileSync(file, "utf8").trim();
  if (value.length < 24) fail("パスフレーズが短すぎます（24文字以上。例: openssl rand -base64 32）");
  return value;
}

const deriveKey = (salt) => scryptSync(passphrase(), salt, 32, SCRYPT);

async function encrypt(outPath) {
  const salt = randomBytes(SALT_LEN);
  const nonce = randomBytes(NONCE_LEN);
  const header = Buffer.concat([MAGIC, salt, nonce]);
  const cipher = createCipheriv("aes-256-gcm", deriveKey(salt), nonce, { authTagLength: TAG_LEN });
  cipher.setAAD(header);
  const partial = `${outPath}.partial`;
  const out = createWriteStream(partial, { mode: 0o600 });
  out.write(header);
  try {
    await pipeline(process.stdin, cipher, out, { end: false });
    out.end(cipher.getAuthTag());
    await new Promise((resolve, reject) => out.on("finish", resolve).on("error", reject));
    renameSync(partial, outPath);
  } catch (e) {
    try { unlinkSync(partial); } catch { /* 片付けのみ */ }
    fail(`暗号化に失敗しました: ${e.message}`);
  }
}

function readHeader(path) {
  const fd = openSync(path, "r");
  const header = Buffer.alloc(HEADER_LEN);
  const n = readSync(fd, header, 0, HEADER_LEN, 0);
  closeSync(fd);
  if (n !== HEADER_LEN || !header.subarray(0, MAGIC.length).equals(MAGIC)) fail(`${path} は対応する形式ではありません`);
  return header;
}

/** 末尾の認証タグ分を保留しながら復号する */
function decryptStream(path) {
  const header = readHeader(path);
  const salt = header.subarray(MAGIC.length, MAGIC.length + SALT_LEN);
  const nonce = header.subarray(MAGIC.length + SALT_LEN);
  const decipher = createDecipheriv("aes-256-gcm", deriveKey(salt), nonce, { authTagLength: TAG_LEN });
  decipher.setAAD(header);
  let tail = Buffer.alloc(0);
  const transform = new Transform({
    transform(chunk, _enc, cb) {
      const buf = Buffer.concat([tail, chunk]);
      tail = buf.subarray(Math.max(0, buf.length - TAG_LEN));
      const body = buf.subarray(0, Math.max(0, buf.length - TAG_LEN));
      cb(null, body.length ? decipher.update(body) : undefined);
    },
    flush(cb) {
      if (tail.length !== TAG_LEN) return cb(new Error("ファイルが途中で切れています"));
      decipher.setAuthTag(tail);
      try {
        cb(null, decipher.final());
      } catch {
        cb(new Error("認証タグが一致しません（改ざん・破損、またはパスフレーズ違い）"));
      }
    },
  });
  return [createReadStream(path, { start: HEADER_LEN }), transform];
}

const [cmd, path] = process.argv.slice(2);
if (!path) fail("使い方: crypt.mjs <encrypt|decrypt|verify> <ファイル>");
try {
  if (cmd === "encrypt") {
    await encrypt(path);
  } else if (cmd === "decrypt") {
    await pipeline(...decryptStream(path), process.stdout);
  } else if (cmd === "verify") {
    await pipeline(...decryptStream(path), new Writable({ write(_c, _e, cb) { cb(); } }));
  } else {
    fail(`不明なコマンド: ${cmd}`);
  }
} catch (e) {
  fail(e.message);
}
