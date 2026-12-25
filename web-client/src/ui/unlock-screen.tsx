import { Code2 } from "lucide-react";
import { type ReactNode, useEffect, useLayoutEffect, useState } from "react";
import { api, sessionEnded } from "../gateway";
import { browserDiagrams } from "../platform/diagrams";
import { WorkspaceEntry } from "./selection-restore";

type Session = { authenticated: boolean; loginRequired: boolean };

export function BrowserSession({ children }: { children(canSignOut: boolean): ReactNode }) {
  const [session, setSession] = useState<Session>();
  const [error, setError] = useState("");
  const [key, setKey] = useState("");
  useLayoutEffect(() => {
    if (session?.authenticated) return;
    const capture = () => WorkspaceEntry.captureLink(window);
    capture();
    window.addEventListener("hashchange", capture);
    return () => window.removeEventListener("hashchange", capture);
  }, [session]);
  useEffect(() => {
    const lock = () => setSession({ authenticated: false, loginRequired: true });
    window.addEventListener(sessionEnded, lock);
    api<Session>("/api/session").then(setSession, (error) => setError(error.message));
    return () => {
      window.removeEventListener(sessionEnded, lock);
      browserDiagrams.dispose();
    };
  }, []);
  if (session?.authenticated) return children(session.loginRequired);
  const unlock = async () => {
    try {
      await api("/api/session", { method: "POST", body: JSON.stringify({ key }) });
      setError("");
      setSession({ authenticated: true, loginRequired: true });
    } catch (error) {
      setError(error instanceof Error ? error.message : "Unlock failed");
    }
    setKey("");
  };
  return (
    <main className="unlock">
      <div className="brand-mark">
        <Code2 size={32} />
      </div>
      <h1>RemoteCoder</h1>
      {!session && !error ? (
        <p>Connecting to your workspace…</p>
      ) : (
        <form
          onSubmit={(event) => {
            event.preventDefault();
            void unlock();
          }}
        >
          <label>
            Browser access key
            <input
              autoComplete="current-password"
              type="password"
              value={key}
              onChange={(event) => setKey(event.target.value)}
            />
          </label>
          {error && <p className="error">{error}</p>}
          <button className="primary" type="submit">
            Unlock workspace
          </button>
        </form>
      )}
    </main>
  );
}
