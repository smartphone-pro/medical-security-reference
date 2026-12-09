import { useEffect, useMemo, useState } from "react";
import { rpc, messageFor, type Me } from "../api";
import { supabase } from "../supabase";
import { startIdleTimer } from "../idle";
import { facilitiesOf, rolesIn, viewsFor, ROLE_LABEL, VIEW_LABEL, type View } from "../roles";
import { PatientsView } from "./PatientsView";
import { BreakGlassView } from "./BreakGlassView";
import { AuditView } from "./AuditView";
import { AccessView } from "./AccessView";

export function Shell() {
  const [me, setMe] = useState<Me | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [facilityId, setFacilityId] = useState<string>("");
  const [view, setView] = useState<View | null>(null);

  // 無操作30分で自動ログアウト（離席対策）
  useEffect(() => startIdleTimer(window, () => { void supabase.auth.signOut(); }), []);

  useEffect(() => {
    rpc<Me>("me").then((m) => {
      setMe(m);
      setFacilityId(facilitiesOf(m.roles)[0]?.id ?? "");
    }).catch((e) => setError(messageFor(e)));
  }, []);

  const roles = useMemo(() => (me ? rolesIn(me.roles, facilityId) : []), [me, facilityId]);
  const views = viewsFor(roles);
  useEffect(() => {
    if (!view || !views.includes(view)) setView(views[0] ?? null);
  }, [views.join(","), view]); // eslint-disable-line react-hooks/exhaustive-deps

  if (error) return <main className="center"><p role="alert" className="error">{error}</p></main>;
  if (!me) return <main className="center">読み込み中…</main>;
  const facilities = facilitiesOf(me.roles);

  return (
    <div className="shell">
      <header className="topbar">
        <strong>医療情報セキュリティ参考実装</strong>
        <span className="badge">ダミーデータ</span>
        <span className="spacer" />
        <label className="inline">
          事業所
          <select value={facilityId} onChange={(e) => setFacilityId(e.target.value)} aria-label="事業所">
            {facilities.map((f) => <option key={f.id} value={f.id}>{f.name}</option>)}
          </select>
        </label>
        <span>{me.display_name}（{roles.map((r) => ROLE_LABEL[r]).join("・") || "権限なし"}）</span>
        <button className="link" onClick={() => supabase.auth.signOut()}>ログアウト</button>
      </header>
      <nav className="tabs" aria-label="メニュー">
        {views.map((v) => (
          <button key={v} className={v === view ? "tab active" : "tab"} aria-current={v === view ? "page" : undefined}
                  onClick={() => setView(v)}>{VIEW_LABEL[v]}</button>
        ))}
      </nav>
      <main className="content">
        {!view && <p>この事業所で利用できる機能がありません。</p>}
        {view === "patients" && <PatientsView facilityId={facilityId} roles={roles} />}
        {view === "break_glass" && <BreakGlassView />}
        {view === "audit" && <AuditView facilityId={facilityId} />}
        {view === "access" && <AccessView facilityId={facilityId} roles={roles} />}
      </main>
      <footer className="footer muted small">
        閲覧・更新はすべて監査ログに記録されます。画面の表示制御は補助であり、許可・拒否はデータベースで判定しています。
      </footer>
    </div>
  );
}
