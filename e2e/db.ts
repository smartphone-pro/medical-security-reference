import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";

const config = readFileSync(resolve(import.meta.dirname, "../supabase/config.jsonc"), "utf8");
const projectId = /"project_id"\s*:\s*"([^"]+)"/.exec(config)?.[1];

/** テストの前提データ（架空の患者の内部ID）を取得するためだけに、ローカルDBへ読み取りクエリを送る */
export function sql(query: string): string {
  return execFileSync("docker", ["exec", "-i", `supabase_db_${projectId}`, "psql", "-U", "postgres", "-At", "-c", query], {
    encoding: "utf8",
  }).trim();
}
