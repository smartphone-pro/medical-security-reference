/**
 * 無操作が続いたら自動でログアウトする（離席対策）。
 * Supabase の inactivity_timeout はトークン更新の間隔で判定するため、画面を開いたままでは
 * 自動更新が続いて切れない。そこで利用者の操作（キー・クリック・スクロール・タッチ）を画面側で見張る。
 * 背景タブではタイマーが間引かれるため、経過時間は時刻の差で判定する。
 */
export const IDLE_TIMEOUT_MS = 30 * 60 * 1000;
const ACTIVITY_EVENTS = ["pointerdown", "keydown", "wheel", "touchstart"] as const;

export function startIdleTimer(
  target: EventTarget,
  onIdle: () => void,
  { timeoutMs = IDLE_TIMEOUT_MS, checkEveryMs = 15_000, now = () => Date.now() } = {},
): () => void {
  let last = now();
  let fired = false;
  const touch = () => { last = now(); };
  const check = () => {
    if (!fired && now() - last >= timeoutMs) {
      fired = true;
      onIdle();
    }
  };
  for (const e of ACTIVITY_EVENTS) target.addEventListener(e, touch, { passive: true });
  target.addEventListener("visibilitychange", check);
  const timer = setInterval(check, checkEveryMs);
  return () => {
    clearInterval(timer);
    for (const e of ACTIVITY_EVENTS) target.removeEventListener(e, touch);
    target.removeEventListener("visibilitychange", check);
  };
}
