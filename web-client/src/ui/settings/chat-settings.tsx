import { Check } from "lucide-react";
import {
  canonicalModelID,
  clampedEffort,
  type PreferenceValues,
  reasoningEffort,
  reasoningLevels,
} from "../../preferences";
import { ProviderMark } from "../design-system/provider-mark";
import { effortLabel } from "../formatting";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";
import { themes } from "./themes";

export function ChatSettings() {
  const workspace = useWorkspace();
  const run = useRun();
  const { hosts, selectedHostId } = useSnapshot();
  const preferences = hosts.find((state) => state.host.id === selectedHostId)?.preferences;
  const theme = workspace.selectedThemeID;
  const models = workspace.modelVisibilityChoices();
  const visibleModels = models.filter((choice) => choice.visible);
  const modelPreference = workspace.preference("codex.newChatModel") ?? "last-selected";
  const reasoningPreference = workspace.preference("codex.newChatReasoning") ?? "last-selected";
  const fixedModel = modelPreference === "last-selected" ? undefined : canonicalModelID(modelPreference);
  const unavailableFixed =
    fixedModel !== undefined && !visibleModels.some((choice) => choice.id === fixedModel)
      ? (models.find((choice) => choice.id === fixedModel)?.name ?? fixedModel)
      : undefined;
  const defaultModel = workspace.newChatDefaultModel();
  const fixedEffort = reasoningEffort(reasoningPreference);
  const reasoningValue =
    fixedEffort === undefined
      ? reasoningPreference
      : clampedEffort(fixedEffort, defaultModel.efforts)
        ? `effort-${clampedEffort(fixedEffort, defaultModel.efforts)}`
        : "automatic";
  return (
    <>
      {preferences?.status === "failed" && (
        <p className="error sync-error">Settings sync failed: {preferences.error ?? "unknown error"}</p>
      )}
      <section className="settings-section">
        <h3>Appearance</h3>
        <div className="theme-grid">
          {themes.map((option) => (
            <button
              type="button"
              key={option.id}
              className={theme === option.id ? "selected" : ""}
              onClick={() =>
                run(async () => workspace.setPreference("appearance.selectedThemeID", option.id))
              }
            >
              <span style={{ backgroundColor: option.color }} />
              {option.name}
              {theme === option.id && <Check size={14} />}
            </button>
          ))}
        </div>
      </section>
      <section className="settings-section">
        <h3>Chat</h3>
        <label className="account-route">
          <span>New Chat Model</span>
          <select
            className="settings-select"
            value={modelPreference}
            onChange={(event) => workspace.setPreference("codex.newChatModel", event.target.value)}
          >
            <option value="last-selected">Last Selected</option>
            {visibleModels.map((choice) => (
              <option key={`${choice.provider}:${choice.id}`} value={choice.id}>
                {choice.modelProvider ? `${choice.name} · ${choice.modelProvider}` : choice.name}
              </option>
            ))}
            {unavailableFixed && <option value={modelPreference}>{unavailableFixed}</option>}
          </select>
        </label>
        <label className="account-route">
          <span>New Chat Reasoning</span>
          <select
            className="settings-select"
            value={reasoningValue}
            onChange={(event) =>
              workspace.setPreference(
                "codex.newChatReasoning",
                event.target.value as PreferenceValues["codex.newChatReasoning"],
              )
            }
          >
            <option value="last-selected">Last Selected</option>
            <option value="automatic">Automatic</option>
            {defaultModel.efforts.map((effort) => (
              <option key={effort} value={`effort-${effort}`}>
                {effortLabel(effort)}
              </option>
            ))}
          </select>
        </label>
        {unavailableFixed && (
          <small className="subtle">
            {defaultModel.choice
              ? `${unavailableFixed} is hidden or unavailable, so new chats use ${defaultModel.choice.name}.`
              : `${unavailableFixed} is hidden or unavailable, and no other model is available yet.`}
          </small>
        )}
      </section>
      {(["codex", "claude"] as const).map((provider) => {
        const choices = models.filter((choice) => choice.provider === provider);
        if (!choices.length) return null;
        const supported = reasoningLevels.filter((level) =>
          choices.some((choice) => choice.efforts.includes(level)),
        );
        const visibleLevels = workspace.visibleReasoningLevels(provider);
        return (
          <section className="settings-section" key={provider}>
            <h3>{provider === "claude" ? "Claude models" : "Codex models"}</h3>
            <div className="model-toggles">
              {choices.map((choice) => (
                <label key={choice.id}>
                  <ProviderMark provider={provider} />
                  <span>{choice.name}</span>
                  <input
                    type="checkbox"
                    role="switch"
                    className="switch"
                    checked={choice.visible}
                    aria-checked={choice.visible}
                    onChange={(event) =>
                      run(async () => workspace.setModelVisible(provider, choice.id, event.target.checked))
                    }
                  />
                </label>
              ))}
            </div>
            {supported.length > 0 && (
              <>
                <h4>Reasoning Levels</h4>
                <div className="model-toggles">
                  {supported.map((effort) => (
                    <label key={effort}>
                      <span>{effortLabel(effort)}</span>
                      <input
                        type="checkbox"
                        role="switch"
                        className="switch"
                        checked={visibleLevels.has(effort)}
                        aria-checked={visibleLevels.has(effort)}
                        onChange={(event) =>
                          run(async () =>
                            workspace.setReasoningVisible(provider, effort, event.target.checked),
                          )
                        }
                      />
                    </label>
                  ))}
                </div>
                <small className="subtle">
                  Hidden selections move to the nearest visible level. Automatic is always available,
                  including when all levels are hidden.
                </small>
              </>
            )}
          </section>
        );
      })}
    </>
  );
}
