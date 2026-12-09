import { useCallback, useEffect, useState } from "react";
import type { Session } from "@supabase/supabase-js";
import { supabase } from "./supabase";
import { LoginPage } from "./pages/LoginPage";
import { MfaPage } from "./pages/MfaPage";
import { Shell } from "./pages/Shell";

type Stage = "loading" | "signed_out" | "mfa" | "ready";

export function App() {
  const [stage, setStage] = useState<Stage>("loading");
  const [session, setSession] = useState<Session | null>(null);

  const evaluate = useCallback(async (s: Session | null) => {
    setSession(s);
    if (!s) return setStage("signed_out");
    const { data } = await supabase.auth.mfa.getAuthenticatorAssuranceLevel();
    setStage(data?.currentLevel === "aal2" ? "ready" : "mfa");
  }, []);

  useEffect(() => {
    supabase.auth.getSession().then(({ data }) => evaluate(data.session));
    const { data: sub } = supabase.auth.onAuthStateChange((_event, s) => {
      // コールバック内で auth API を待たない（supabase-js の推奨）
      setTimeout(() => void evaluate(s), 0);
    });
    return () => sub.subscription.unsubscribe();
  }, [evaluate]);

  if (stage === "loading") return <main className="center">読み込み中…</main>;
  if (stage === "signed_out") return <LoginPage />;
  if (stage === "mfa") return <MfaPage onVerified={() => supabase.auth.getSession().then(({ data }) => evaluate(data.session))} />;
  return <Shell key={session?.user.id} />;
}
