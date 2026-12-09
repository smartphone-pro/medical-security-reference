import { useState, type FormEvent } from "react";
import { rpc, messageFor } from "../api";
import { PatientDetail } from "./PatientsView";

/**
 * 緊急時アクセス（ブレークグラス）。他事業所の患者を、理由を記録したうえで30分間だけ読み取り専用で参照する。
 * 開始・閲覧はすべて記録され、患者の所属事業所の監査担当が事後レビューする。
 */
export function BreakGlassView() {
  const [patientId, setPatientId] = useState("");
  const [reason, setReason] = useState("");
  const [session, setSession] = useState<{ session_id: string; expires_at: string; patientId: string } | null>(null);
  const [error, setError] = useState<string | null>(null);

  async function start(e: FormEvent) {
    e.preventDefault();
    setError(null);
    try {
      const s = await rpc<{ session_id: string; expires_at: string }>("start_break_glass", { p_patient_id: patientId, p_reason: reason });
      setSession({ ...s, patientId });
    } catch (err) {
      setError(messageFor(err));
    }
  }

  async function end() {
    if (session) await rpc("end_break_glass", { p_session_id: session.session_id }).catch(() => undefined);
    setSession(null);
    setReason("");
  }

  if (session) {
    return (
      <section>
        <p className="warning" role="status">
          緊急時アクセス中（{new Date(session.expires_at).toLocaleTimeString("ja-JP")} まで）。終了したら必ず「終了」を押してください。
        </p>
        <button onClick={end}>緊急時アクセスを終了</button>
        <PatientDetail patientId={session.patientId} roles={[]} onBack={end} />
      </section>
    );
  }

  return (
    <section>
      <h2>緊急時アクセス</h2>
      <p>通常の権限では参照できない患者の情報を、救急対応などやむを得ない場合に限り参照します。</p>
      <ul className="muted small">
        <li>理由（20文字以上）の入力が必須です。開始・閲覧はすべて記録され、事後に監査担当がレビューします。</li>
        <li>有効時間は30分、読み取りのみです。外部AIへの送信はできません。24時間に3回まで。</li>
      </ul>
      <form className="card narrow" onSubmit={start}>
        <label>患者の内部ID<input value={patientId} onChange={(e) => setPatientId(e.target.value.trim())} required /></label>
        <label>理由<textarea value={reason} onChange={(e) => setReason(e.target.value)} rows={3} minLength={20} maxLength={500} required /></label>
        {error && <p role="alert" className="error">{error}</p>}
        <button type="submit">理由を記録して開始</button>
      </form>
    </section>
  );
}
