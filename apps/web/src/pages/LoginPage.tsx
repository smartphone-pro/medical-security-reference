import { useState, type FormEvent } from "react";
import { supabase } from "../supabase";

export function LoginPage() {
  const [email, setEmail] = useState("");
  const [password, setPassword] = useState("");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent) {
    e.preventDefault();
    setBusy(true);
    setError(null);
    const { error } = await supabase.auth.signInWithPassword({ email, password });
    setBusy(false);
    // 失敗理由（存在しない利用者・パスワード違い・ロック中）を区別して表示しない（Auth API の応答も同一。auth_hooks.sql）
    if (error) setError("ログインできませんでした。入力内容を確認するか、しばらく時間をおいてお試しください。");
  }

  return (
    <main className="center">
      <form className="card narrow" onSubmit={submit} aria-label="ログイン">
        <h1>ログイン</h1>
        <p className="muted">医療情報セキュリティ参考実装（ダミーデータのみ）</p>
        <label>
          メールアドレス
          <input type="email" autoComplete="username" value={email} onChange={(e) => setEmail(e.target.value)} required />
        </label>
        <label>
          パスワード
          <input type="password" autoComplete="current-password" value={password} onChange={(e) => setPassword(e.target.value)} required />
        </label>
        {error && <p role="alert" className="error">{error}</p>}
        <button type="submit" disabled={busy}>ログイン</button>
      </form>
    </main>
  );
}
