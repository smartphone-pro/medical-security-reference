import { z } from "zod";

/**
 * ブラウザから呼べる DB 関数の許可リストと入力スキーマ。
 * ここに無い関数（AI 連携用の内部関数など）は API サーバーからは中継しない。
 * 入力は strict（未知の項目は拒否）。最終的な権限判定は DB 側で行う。
 */
const uuid = z.uuid();
const reason = z.string().trim().min(2).max(200);

export const rpcSchemas = {
  me: z.object({}).strict(),
  list_patients: z.object({ p_facility_id: uuid }).strict(),
  get_patient: z.object({ p_patient_id: uuid }).strict(),
  register_patient: z
    .object({
      p_facility_id: uuid,
      p_mrn: z.string().regex(/^[A-Z0-9-]{4,20}$/),
      p_name: z.string().trim().min(1).max(60),
      p_name_kana: z.string().trim().max(60),
      p_birth_date: z.iso.date(),
      p_sex: z.enum(["M", "F", "O", "U"]),
      p_address: z.string().trim().max(200).optional(),
      p_phone: z.string().regex(/^[0-9+-]{0,20}$/).optional(),
    })
    .strict(),
  list_records: z.object({ p_patient_id: uuid }).strict(),
  record_history: z.object({ p_record_id: uuid }).strict(),
  create_record: z
    .object({
      p_patient_id: uuid,
      p_kind: z.enum(["progress_note", "nursing_note"]),
      p_body: z.string().min(1).max(20000),
      p_on_behalf_of: uuid.optional(),
    })
    .strict(),
  amend_record: z.object({ p_record_id: uuid, p_body: z.string().min(1).max(20000), p_reason: reason }).strict(),
  finalize_record: z.object({ p_record_id: uuid, p_confirmed_version: z.number().int().min(1) }).strict(),
  record_consent: z
    .object({
      p_patient_id: uuid,
      p_purpose: z.enum(["treatment", "external_ai_processing", "third_party_provision", "research"]),
      p_granted: z.boolean(),
      p_method: z.enum(["written", "electronic", "verbal_recorded"]),
      p_note: z.string().max(500).optional(),
    })
    .strict(),
  list_consents: z.object({ p_patient_id: uuid }).strict(),
  start_break_glass: z.object({ p_patient_id: uuid, p_reason: z.string().trim().min(20).max(500) }).strict(),
  end_break_glass: z.object({ p_session_id: uuid }).strict(),
  list_break_glass_reviews: z.object({ p_facility_id: uuid, p_only_pending: z.boolean().optional() }).strict(),
  review_break_glass: z
    .object({ p_session_id: uuid, p_result: z.enum(["justified", "unjustified"]), p_comment: z.string().trim().min(2).max(500) })
    .strict(),
  list_audit_events: z
    .object({
      p_facility_id: uuid,
      p_patient_id: uuid.optional(),
      p_limit: z.number().int().min(1).max(500).optional(),
      p_before_seq: z.number().int().min(1).optional(),
    })
    .strict(),
  verify_audit_chain: z.object({}).strict(),
  grant_role: z
    .object({
      p_staff_id: uuid,
      p_facility_id: uuid,
      p_role: z.enum(["doctor", "nurse", "clerk", "admin", "auditor"]),
      p_requested_by: uuid,
      p_valid_until: z.iso.datetime({ offset: true }).optional(),
    })
    .strict(),
  revoke_role: z.object({ p_assignment_id: uuid, p_reason: reason }).strict(),
  access_review: z.object({ p_facility_id: uuid }).strict(),
  deactivate_staff: z.object({ p_staff_id: uuid, p_reason: reason }).strict(),
} as const;

export type RpcName = keyof typeof rpcSchemas;

export function isRpcName(name: string): name is RpcName {
  return Object.hasOwn(rpcSchemas, name);
}
