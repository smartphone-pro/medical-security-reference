import { createClient } from "@supabase/supabase-js";

const url = import.meta.env.VITE_SUPABASE_URL as string | undefined;
const key = import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY as string | undefined;
if (!url || !key) throw new Error("VITE_SUPABASE_URL / VITE_SUPABASE_PUBLISHABLE_KEY が未設定です");

/**
 * 認証のみに使う（ログイン・二要素認証・トークン更新）。データの読み書きは API サーバー経由。
 * セッションは sessionStorage に保存し、タブを閉じれば消えるようにする（共用端末での残存を減らす）。
 */
export const supabase = createClient(url, key, {
  auth: { storage: window.sessionStorage, persistSession: true, autoRefreshToken: true, detectSessionInUrl: false },
});
