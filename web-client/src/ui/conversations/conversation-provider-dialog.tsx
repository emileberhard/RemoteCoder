import { Check } from "lucide-react";
import { useState } from "react";
import { providerForThread } from "../../protocol/agent-provider";
import type { Address } from "../../protocol/boundary";
import { failure } from "../../workspace/load-state";
import {
  budgetReset,
  budgetUsage,
  conversationRouteOptions,
  conversationRouteSelection,
  creditsLabel,
  type RouteOption,
} from "../../workspace/router-routes";
import { Dialog } from "../design-system/dialog";
import { useWorkspace } from "../workspace-context";

export function ConversationProviderDialog({ address, close }: { address: Address; close(): void }) {
  const workspace = useWorkspace();
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string>();
  const choices = workspace.conversationProviders(address);
  const selected = choices && conversationRouteSelection(choices, address.threadId);
  const choose = async (route: string | null) => {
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
  const isGemini = providerForThread(address.threadId) === "antigravity";
  const options = choices ? conversationRouteOptions(choices, address.threadId) : [];
  const option = (title: string, route: string | null, metadata?: RouteOption) => (
    <button
      key={route ?? ""}
      type="button"
      className="provider-choice"
      aria-pressed={selected === route}
      disabled={saving}
      onClick={() => void choose(route)}
    >
      <span>
        {title}
        {metadata?.budget && (
          <small className="subtle">
            {budgetUsage(metadata.budget)} · {budgetReset(metadata.budget)}
          </small>
        )}
        {metadata?.quota?.map((window) => (
          <small key={window.id} className="subtle">
            {window.label} · {Math.round(100 - window.usedPercent)}% left
          </small>
        ))}
        {isGemini && route === "subscription" && (
          <small className="subtle">{creditsLabel(metadata?.credits)}</small>
        )}
      </span>
      {selected === route && <Check size={16} aria-hidden="true" />}
    </button>
  );
  return (
    <Dialog title="Inference Provider" close={() => !saving && close()}>
      <div className="provider-choices">
        {choices ? (
          <>
            {option(isGemini ? "Auto" : "Use Default", null)}
            {options.map((route) => option(route.name, route.id, route))}
            {selected && !options.some((route) => route.id === selected) && (
              <p className="subtle">{selected} (unavailable)</p>
            )}
            {choices.error && <p className="subtle">{choices.error}</p>}
          </>
        ) : (
          <p className="subtle">Provider choices are unavailable.</p>
        )}
        {error && <p className="subtle">{error}</p>}
      </div>
    </Dialog>
  );
}
