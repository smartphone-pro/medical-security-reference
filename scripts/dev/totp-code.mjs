#!/usr/bin/env node
// デモ用: 指定した職員の現在の確認コードを表示する（例: node scripts/dev/totp-code.mjs doctor）
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { totp } from "./totp.mjs";

const key = process.argv[2] ?? "doctor";
const creds = JSON.parse(readFileSync(resolve(import.meta.dirname, "../../.demo-credentials.local.json"), "utf8"));
if (!creds[key]) throw new Error(`unknown user: ${key} (${Object.keys(creds).join(", ")})`);
console.log(totp(creds[key].totp_secret));
