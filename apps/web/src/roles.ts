import type { Role, RoleAssignment } from "./api";

export type View = "patients" | "break_glass" | "audit" | "access";

/**
 * 画面に出すメニューを役割から決める。
 * これは「見せ方」だけで、実際の許可・拒否はすべて DB（RLS・権限判定）が行う。
 */
export function viewsFor(roles: Role[]): View[] {
  const has = (...r: Role[]) => r.some((x) => roles.includes(x));
  const views: View[] = [];
  if (has("doctor", "nurse", "clerk")) views.push("patients");
  if (has("doctor", "nurse")) views.push("break_glass");
  if (has("auditor")) views.push("audit");
  if (has("admin", "auditor")) views.push("access");
  return views;
}

export function rolesIn(assignments: RoleAssignment[], facilityId: string): Role[] {
  return assignments.filter((a) => a.facility_id === facilityId).map((a) => a.role);
}

export function facilitiesOf(assignments: RoleAssignment[]): Array<{ id: string; name: string }> {
  const map = new Map<string, string>();
  for (const a of assignments) map.set(a.facility_id, a.facility_name);
  return [...map].map(([id, name]) => ({ id, name }));
}

export const ROLE_LABEL: Record<Role, string> = {
  doctor: "医師", nurse: "看護師", clerk: "事務", admin: "管理者", auditor: "監査担当",
};

export const VIEW_LABEL: Record<View, string> = {
  patients: "患者・記録", break_glass: "緊急時アクセス", audit: "監査", access: "権限の棚卸し",
};
