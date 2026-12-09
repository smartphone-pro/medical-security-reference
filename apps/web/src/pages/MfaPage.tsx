import { useEffect, useState, type FormEvent } from "react";
import { supabase } from "../supabase";

interface Enrollment { factorId: string; qr: string; secret: string }

/** 二要素認証（TOTP）。未登録なら登録、登録済みなら確認コードの入力 */
export function MfaPage({ onVerified }: { onVerified: () => void }) {
  const [factorId, setFactorId] = useState<string | null>(null);
  const [enrollment, setEnrollment] = useState<Enrollment | null>(null);
  const [code, setCode] = useState("");
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    (async () => {
      const { data } = await supabase.auth.mfa.listFactors();
      const verified = data?.totp.find((f) => f.status === "verified");
      if (verified) return setFactorId(verified.id);
      const { data: enrolled, error } = await supabase.auth.mfa.enroll({ factorType: "totp", friendlyName: `totp-${Date.now()}` });
      if (error || !enrolled) return setError("二要素認証の登録を開始できませんでした。");
      setFactorId(enrolled.id);
      setEnrollment({ factorId: enrolled.id, qr: enrolled.totp.qr_code, secret: enrolled.totp.secret });
    })();
  }, []);

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (!factorId) return;
    setError(null);
    const { error } = await supabase.auth.mfa.challengeAndVerify({ factorId, code });
    if (error) return setError("確認コードが正しくないか、期限切れです。");
    onVerified();
  }

  return (
    <main className="center">
      <form className="card narrow" onSubmit={submit} aria-label="二要素認証">
        <h1>二要素認証</h1>
        {enrollment ? (
          <>
            <p>認証アプリで QR コードを読み取り、表示された6桁のコードを入力してください。</p>
            <img src={enrollment.qr} alt="認証アプリ登録用 QR コード" width={180} height={180} />
            <p className="muted small">手入力用キー: <code>{enrollment.secret}</code></p>
          </>
        ) : (
          <p>認証アプリに表示されている6桁のコードを入力してください。</p>
        )}
        <label>
          確認コード
          <input inputMode="numeric" autoComplete="one-time-code" pattern="[0-9]{6}" maxLength={6}
                 value={code} onChange={(e) => setCode(e.target.value.replace(/\D/g, ""))} required />
        </label>
        {error && <p role="alert" className="error">{error}</p>}
        <button type="submit" disabled={!factorId || code.length !== 6}>確認</button>
        <button type="button" className="link" onClick={() => supabase.auth.signOut()}>ログアウト</button>
      </form>
    </main>
  );
}
