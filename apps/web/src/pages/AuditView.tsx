import { useState } from "react";
import { rpc, messageFor, type AuditEvent } from "../api";
import { useAsync } from "../components/useAsync";

interface Review {
  id: string; staff: string; patient_id: string; reason: string; started_at: string; expires_at: string;
  ended_at: string | null; events: number;
}

export function AuditView({ facilityId }: { facilityId: string }) {
  const events = useAsync(() => rpc<AuditEvent[]>("list_audit_events", { p_facility_id: facilityId, p_limit: 100 }), [facilityId]);
  const reviews = useAsync(() => rpc<Review[]>("list_break_glass_reviews", { p_facility_id: facilityId }), [facilityId]);
  const [chain, setChain] = useState<string | null>(null);
  const [message, setMessage] = useState<string | null>(null);

  async function verify() {
    try {
      const r = await rpc<{ ok: boolean; checked: number; first_bad_seq: number | null; problem: string | null }>("verify_audit_chain");
      setChain(r.ok ? `改ざんは検出されませんでした（${r.checked} 件を検証）` : `不整合を検出: 連番 ${r.first_bad_seq}（${r.problem}）`);
    } catch (e) {
      setChain(messageFor(e));
    }
  }

  async function review(id: string, result: "justified" | "unjustified") {
    const comment = result === "justified" ? "診療上の必要性を確認" : "必要性を確認できず。本人と所属長へ確認";
    try {
      await rpc("review_break_glass", { p_session_id: id, p_result: result, p_comment: comment });
      setMessage("レビュー結果を記録しました。");
      await reviews.reload();
    } catch (e) {
      setMessage(messageFor(e));
    }
  }

  return (
    <section>
      <h2>監査</h2>
      <div className="card">
        <h3>監査ログの改ざん検知</h3>
        <button onClick={verify}>ハッシュチェーンを検証</button>
        {chain && <p role="status" className="info">{chain}</p>}
      </div>
      <div className="card">
        <h3>緊急時アクセスの事後レビュー（未処理）</h3>
        {(message || reviews.error) && <p role="status" className="info">{message ?? reviews.error}</p>}
        {(reviews.data ?? []).length === 0 && <p className="muted">未処理はありません。</p>}
        {(reviews.data ?? []).map((r) => (
          <article key={r.id} className="record">
            <p><strong>{r.staff}</strong> / 開始 {new Date(r.started_at).toLocaleString("ja-JP")} / 閲覧 {r.events} 件</p>
            <p>理由: {r.reason}</p>
            <div className="actions">
              <button onClick={() => review(r.id, "justified")}>妥当</button>
              <button onClick={() => review(r.id, "unjustified")}>要確認（不適切の疑い）</button>
            </div>
          </article>
        ))}
      </div>
      <div className="card">
        <h3>アクセスログ（新しい順・100件）</h3>
        {events.error && <p role="alert" className="error">{events.error}</p>}
        <table className="small">
          <thead><tr><th>連番</th><th>日時</th><th>職員</th><th>認証</th><th>操作</th><th>経路</th><th>患者</th></tr></thead>
          <tbody>
            {(events.data ?? []).map((e) => (
              <tr key={e.seq} className={e.access_path === "break_glass" ? "highlight" : undefined}>
                <td>{e.seq}</td><td>{new Date(e.occurred_at).toLocaleString("ja-JP")}</td><td>{e.actor ?? "—"}</td>
                <td>{e.actor_aal ?? "—"}</td><td>{e.action}</td><td>{e.access_path}</td><td>{e.patient_id?.slice(0, 8) ?? ""}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}
