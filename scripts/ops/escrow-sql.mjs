#!/usr/bin/env node
/**
 * 復元訓練用: 標準入力の退避鍵（key-escrow を復号した JSON Lines）から、
 * 「退避鍵だけで暗号化列を復号できるか」を数える SQL を組み立てて標準出力に出す。
 * 鍵はパイプで psql に渡すだけで、ファイルやコマンドライン引数には残さない。
 */
import { readFileSync } from "node:fs";

const keys = readFileSync(0, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
for (const k of keys) {
  if (!Number.isInteger(k.version) || !/^[0-9a-f]{64}$/.test(k.key)) {
    console.error("退避鍵の形式が想定と異なります");
    process.exit(1);
  }
}
const values = keys.map((k) => `(${k.version}, '${k.key}')`).join(", ");
process.stdout.write(`
create temp table escrow (version int primary key, key text not null);
insert into escrow values ${values};
select count(*) filter (where extensions.pgp_sym_decrypt(p.name_enc, e.key) is not null)::text
       || '/' || count(*)::text
from private.patients p left join escrow e on e.version = p.key_version;
`);
