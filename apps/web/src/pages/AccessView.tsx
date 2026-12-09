import { useState } from "react";
import { rpc, messageFor, type Role } from "../api";
import { useAsync } from "../components/useAsync";
import { ROLE_LABEL } from "../roles";

interface Row {
  assignment_id: string; staff_id: string; employee_no: string; staff: string; role: Role; granted_at: string;
  valid_until: string | null; approved_by: string; last_sign_in_at: string | null; flags: string[];
}
const FLAG_LABEL: Record<string, string> = {
  staff_deactivated: "職員無効", expired: "期限切れ", unused_90_days: "90日以上未使用",
};

/** アクセス権の棚卸し（管理者: 取消可 / 監査担当: 閲覧のみ） */
export function AccessView({ facilityId, roles }: { facilityId: string; roles: Role[] }) {
  const rows = useAsync(() => rpc<Row[]>("access_review", { p_facility_id: facilityId }), [facilityId]);
  const [message, setMessage] = useState<string | null>(null);
  const canRevoke = roles.includes("admin");

  async function revoke(id: string) {
    try {
      await rpc("revoke_role", { p_assignment_id: id, p_reason: "棚卸しにより不要と判断" });
      setMessage("権限を取り消しました。");
      await rows.reload();
    } catch (e) {
      setMessage(messageFor(e));
    }
  }

  return (
    <section>
      <h2>権限の棚卸し</h2>
      <p className="muted small">有効な権限の一覧です。期限切れ・長期未使用・無効化済み職員の残存権限を確認します。</p>
      {(message || rows.error) && <p role="status" className="info">{message ?? rows.error}</p>}
      <table>
        <thead><tr><th>職員番号</th><th>氏名</th><th>役割</th><th>付与日</th><th>期限</th><th>承認者</th><th>最終ログイン</th><th>注意</th>{canRevoke && <th />}</tr></thead>
        <tbody>
          {(rows.data ?? []).map((r) => (
            <tr key={r.assignment_id}>
              <td>{r.employee_no}</td><td>{r.staff}</td><td>{ROLE_LABEL[r.role]}</td>
              <td>{new Date(r.granted_at).toLocaleDateString("ja-JP")}</td>
              <td>{r.valid_until ? new Date(r.valid_until).toLocaleDateString("ja-JP") : "—"}</td>
              <td>{r.approved_by}</td>
              <td>{r.last_sign_in_at ? new Date(r.last_sign_in_at).toLocaleString("ja-JP") : "未ログイン"}</td>
              <td>{r.flags.map((f) => FLAG_LABEL[f] ?? f).join("・")}</td>
              {canRevoke && <td><button onClick={() => revoke(r.assignment_id)}>取消</button></td>}
            </tr>
          ))}
        </tbody>
      </table>
    </section>
  );
}
