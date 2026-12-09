import { useState, type FormEvent } from "react";
import { rpc, summarizeRecord, messageFor, type Consent, type Patient, type PatientSummary, type RecordItem, type Role } from "../api";
import { useAsync } from "../components/useAsync";

const KIND_LABEL: Record<string, string> = { progress_note: "経過記録", nursing_note: "看護記録", ai_summary_draft: "AI要約（下書き）" };
const PURPOSE_LABEL: Record<string, string> = {
  treatment: "診療", external_ai_processing: "外部AIでの処理", third_party_provision: "第三者提供", research: "研究利用",
};

export function PatientsView({ facilityId, roles }: { facilityId: string; roles: Role[] }) {
  const [selected, setSelected] = useState<string | null>(null);
  const list = useAsync(() => rpc<PatientSummary[]>("list_patients", { p_facility_id: facilityId }), [facilityId]);
  if (selected) return <PatientDetail patientId={selected} roles={roles} onBack={() => setSelected(null)} />;
  return (
    <section>
      <h2>患者一覧</h2>
      {list.error && <p role="alert" className="error">{list.error}</p>}
      <table>
        <thead><tr><th>患者ID</th><th>氏名</th><th>カナ</th><th>生年月日</th><th /></tr></thead>
        <tbody>
          {(list.data ?? []).map((p) => (
            <tr key={p.id}>
              <td>{p.mrn}</td><td>{p.name}</td><td>{p.name_kana}</td><td>{p.birth_date}</td>
              <td><button onClick={() => setSelected(p.id)}>開く</button></td>
            </tr>
          ))}
        </tbody>
      </table>
    </section>
  );
}

export function PatientDetail({ patientId, roles, onBack }: { patientId: string; roles: Role[]; onBack: () => void }) {
  const patient = useAsync(() => rpc<Patient>("get_patient", { p_patient_id: patientId }), [patientId]);
  const clinical = roles.includes("doctor") || roles.includes("nurse") || patient.data?.access_path === "break_glass";
  const isBreakGlass = patient.data?.access_path === "break_glass";

  return (
    <section>
      <button className="link" onClick={onBack}>← 戻る</button>
      {patient.error && <p role="alert" className="error">{patient.error}</p>}
      {patient.data && (
        <>
          {isBreakGlass && <p className="warning" role="status">緊急時アクセスで表示しています（読み取りのみ・全操作を記録・事後レビュー対象）</p>}
          <h2>{patient.data.name}（{patient.data.mrn}）</h2>
          <dl className="grid">
            <dt>カナ</dt><dd>{patient.data.name_kana}</dd>
            <dt>生年月日</dt><dd>{patient.data.birth_date}</dd>
            <dt>住所</dt><dd>{patient.data.address ?? "—"}</dd>
            <dt>電話</dt><dd>{patient.data.phone ?? "—"}</dd>
          </dl>
          {!isBreakGlass && <Consents patientId={patientId} canEdit={roles.includes("clerk") || roles.includes("doctor")} />}
          {clinical && <Records patientId={patientId} roles={roles} readOnly={isBreakGlass} />}
          {!clinical && roles.includes("clerk") && <ProxyEntry patientId={patientId} />}
        </>
      )}
    </section>
  );
}

function Consents({ patientId, canEdit }: { patientId: string; canEdit: boolean }) {
  const consents = useAsync(() => rpc<Consent[]>("list_consents", { p_patient_id: patientId }), [patientId]);
  const [error, setError] = useState<string | null>(null);
  async function toggle(purpose: string, granted: boolean) {
    setError(null);
    try {
      await rpc("record_consent", { p_patient_id: patientId, p_purpose: purpose, p_granted: granted, p_method: "written" });
      await consents.reload();
    } catch (e) {
      setError(messageFor(e));
    }
  }
  const current = new Map((consents.data ?? []).map((c) => [c.purpose, c]));
  return (
    <div className="card">
      <h3>同意</h3>
      {(error || consents.error) && <p role="alert" className="error">{error ?? consents.error}</p>}
      <ul className="plain">
        {Object.entries(PURPOSE_LABEL).map(([purpose, label]) => {
          const c = current.get(purpose);
          return (
            <li key={purpose}>
              {label}: <strong>{c ? (c.granted ? "同意あり" : "同意なし") : "未取得"}</strong>
              {c && <span className="muted small">（{c.obtained_by}・{new Date(c.obtained_at).toLocaleString("ja-JP")}）</span>}
              {canEdit && (
                <span className="actions">
                  <button onClick={() => toggle(purpose, true)}>同意を記録</button>
                  <button onClick={() => toggle(purpose, false)}>撤回を記録</button>
                </span>
              )}
            </li>
          );
        })}
      </ul>
    </div>
  );
}

function Records({ patientId, roles, readOnly }: { patientId: string; roles: Role[]; readOnly: boolean }) {
  const records = useAsync(() => rpc<RecordItem[]>("list_records", { p_patient_id: patientId }), [patientId]);
  const [body, setBody] = useState("");
  const [message, setMessage] = useState<string | null>(null);
  const isDoctor = roles.includes("doctor");
  const kind = isDoctor ? "progress_note" : "nursing_note";

  async function act(fn: () => Promise<unknown>, ok: string) {
    setMessage(null);
    try {
      await fn();
      setMessage(ok);
      await records.reload();
    } catch (e) {
      setMessage(messageFor(e));
    }
  }

  async function create(e: FormEvent) {
    e.preventDefault();
    await act(() => rpc("create_record", { p_patient_id: patientId, p_kind: kind, p_body: body }), "記録を保存しました（未確定）。");
    setBody("");
  }

  return (
    <div className="card">
      <h3>診療記録</h3>
      {(message || records.error) && <p role="status" className="info">{message ?? records.error}</p>}
      {(records.data ?? []).map((r) => (
        <article key={r.id} className={r.status === "draft" ? "record draft" : "record"}>
          <header>
            <strong>{KIND_LABEL[r.kind] ?? r.kind}</strong>
            <span className="badge">{r.status === "final" ? "確定" : "未確定"}</span>
            {r.source === "ai" && <span className="badge ai">AI 下書き・要確認</span>}
            <span className="muted small">第{r.version}版 / 入力: {r.entered_by}{r.on_behalf_of ? `（${r.on_behalf_of} の代行）` : ""}
              {r.finalized_by ? ` / 確定: ${r.finalized_by}` : ""}</span>
          </header>
          <pre className="body">{r.body}</pre>
          {!readOnly && (
            <div className="actions">
              {r.status === "draft" && (isDoctor || (r.kind === "nursing_note" && roles.includes("nurse"))) && (
                <button onClick={() => act(() => rpc("finalize_record", { p_record_id: r.id, p_confirmed_version: r.version }),
                                            "確定しました。")}>
                  内容を確認して確定（第{r.version}版）
                </button>
              )}
              {isDoctor && r.kind === "progress_note" && (
                <button onClick={() => act(() => summarizeRecord(r.id), "AI 要約の下書きを作成しました。内容を確認してから確定してください。")}>
                  AI で要約（下書き）
                </button>
              )}
            </div>
          )}
        </article>
      ))}
      {!readOnly && (
        <form onSubmit={create}>
          <label>
            新しい{isDoctor ? "経過記録" : "看護記録"}（ダミーの内容のみ入力してください）
            <textarea value={body} onChange={(e) => setBody(e.target.value)} rows={4} maxLength={20000} required />
          </label>
          <button type="submit">保存（未確定）</button>
        </form>
      )}
    </div>
  );
}

/** 事務職による代行入力（医師を依頼者として指定。確定は医師のみ） */
function ProxyEntry({ patientId }: { patientId: string }) {
  const [body, setBody] = useState("");
  const [doctorId, setDoctorId] = useState("");
  const [message, setMessage] = useState<string | null>(null);
  async function submit(e: FormEvent) {
    e.preventDefault();
    try {
      await rpc("create_record", { p_patient_id: patientId, p_kind: "progress_note", p_body: body, p_on_behalf_of: doctorId });
      setMessage("代行入力を保存しました。依頼者の医師による確定が必要です。");
      setBody("");
    } catch (err) {
      setMessage(messageFor(err));
    }
  }
  return (
    <form className="card" onSubmit={submit}>
      <h3>代行入力（医師の依頼による）</h3>
      <p className="muted small">事務職は記録の本文を閲覧できません。入力した記録は依頼者の医師が確認・確定します。</p>
      {message && <p role="status" className="info">{message}</p>}
      <label>依頼者（医師）の職員ID<input value={doctorId} onChange={(e) => setDoctorId(e.target.value.trim())} required /></label>
      <label>本文<textarea value={body} onChange={(e) => setBody(e.target.value)} rows={3} required /></label>
      <button type="submit">保存</button>
    </form>
  );
}
