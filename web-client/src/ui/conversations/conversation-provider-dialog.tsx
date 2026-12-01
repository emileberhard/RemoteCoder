import { Check } from "lucide-react";
import { useState } from "react";
import type { Address } from "../../protocol/boundary";
import { failure } from "../../workspace/load-state";
import { conversationRouteOptions, type RouterRoute, routeTitle } from "../../workspace/router-routes";
import { Dialog } from "../design-system/dialog";
import { useWorkspace } from "../workspace-context";

export function ConversationProviderDialog({ address, close }: { address: Address; close(): void }) {
  const workspace = useWorkspace();
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string>();
  const choices = workspace.conversationProviders(address);
  const selected = choices?.routes[address.threadId] ?? null;
  const choose = async (route: RouterRoute | null) => {
    if (route === selected) return close();
    setSaving(true);
    setError(undefined);
    try {
      await workspace.setConversationProvider(address, route);
      close();
    } catch (reason) {
      setError(failure(reason));
      setSaving(false);
    }
  };
  const option = (title: string, route: RouterRoute | null) => (
    <button
      key={route ?? ""}
      type="button"
      className="provider-choice"
      aria-pressed={selected === route}
      disabled={saving}
      onClick={() => void choose(route)}
    >
      <span>{title}</span>
      {selected === route && <Check size={16} aria-hidden="true" />}
    </button>
  );
  return (
    <Dialog title="Inference Provider" close={() => !saving && close()}>
      <div className="provider-choices">
        {choices ? (
          <>
            {option("Use Default", null)}
            {conversationRouteOptions(choices, address.threadId).map((route) =>
              option(routeTitle(route), route),
            )}
          </>
        ) : (
          <p className="subtle">Provider choices are unavailable.</p>
        )}
        {error && <p className="subtle">{error}</p>}
      </div>
    </Dialog>
  );
}
