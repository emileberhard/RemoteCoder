import { Check, RotateCw } from "lucide-react";
import {
  canonicalModelID,
  clampedEffort,
  type PreferenceValues,
  reasoningEffort,
  reasoningLevels,
} from "../../preferences";
import type { ModelChoice } from "../../workspace/host-services";
import { ProviderMark } from "../design-system/provider-mark";
import { effortLabel } from "../formatting";
import { useRun, useSnapshot, useWorkspace } from "../workspace-context";
import { themes } from "./themes";

const relative = new Intl.RelativeTimeFormat(undefined, { numeric: "auto" });
function updatedText(milliseconds: number) {
  const seconds = Math.round((milliseconds - Date.now()) / 1000);
  const units: [Intl.RelativeTimeFormatUnit, number][] = [
    ["day", 86_400],
    ["hour", 3_600],
    ["minute", 60],
  ];
  const [unit, size] = units.find(([, size]) => Math.abs(seconds) >= size) ?? ["second", 1];
  return relative.format(Math.round(seconds / size), unit);
}
const modelDetails = (choice: ModelChoice) =>
  [
    choice.summary,
    choice.images ? undefined : "Text only",
    choice.upstreamDefault ? "Host default" : undefined,
  ]
    .filter(Boolean)
    .join(" · ");

function CatalogSource() {
  const workspace = useWorkspace();
  const run = useRun();
  useSnapshot();
  const host = workspace.selectedHost;
  if (!host) return null;
  return (
    <div className="catalog-source">
      <small className="subtle">
        Source {host.host.name} · Updated{" "}
        {host.catalogFetchedAt === undefined ? "Unknown" : updatedText(host.catalogFetchedAt)}
      </small>
      <button
        type="button"
        className="text-button"
        disabled={host.catalogRefreshing}
        onClick={() => run(() => workspace.refreshModelCatalog())}
      >
        <RotateCw size={13} className={host.catalogRefreshing ? "spinning" : undefined} aria-hidden="true" />
        Refresh
      </button>
      {(host.catalogError ?? (host.choices.status === "failed" ? host.choices.error : undefined)) && (
        <p className="error">
          {host.catalogError ?? (host.choices.status === "failed" ? host.choices.error : undefined)}
          {host.catalogError && " Showing the last list the host reported."}
        </p>
      )}
    </div>
  );
}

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
      {(["codex", "claude", "antigravity"] as const).map((provider) => {
        const choices = models.filter((choice) => choice.provider === provider);
        if (!choices.length) return null;
        const supported = reasoningLevels.filter((level) =>
          choices.some((choice) => choice.efforts.includes(level)),
        );
        const visibleLevels =
          provider === "antigravity" ? undefined : workspace.visibleReasoningLevels(provider);
        return (
          <section className="settings-section" key={provider}>
            <div className="account-heading">
              <h3>
                {provider === "claude" ? "Claude Code" : provider === "antigravity" ? "Gemini" : "Codex"}
              </h3>
              <small className="subtle">
                {choices.filter((choice) => choice.visible).length} of {choices.length}
              </small>
            </div>
            <CatalogSource />
            {(provider !== "claude"
              ? [
                  { title: "Shown in Pickers", entries: choices.filter((choice) => !choice.hiddenUpstream) },
                  { title: "Hidden by the Host", entries: choices.filter((choice) => choice.hiddenUpstream) },
                ]
              : [
                  { title: "Shown in Pickers", entries: choices.filter((choice) => !choice.modelProvider) },
                  { title: "From the Host", entries: choices.filter((choice) => choice.modelProvider) },
                ]
            ).map(
              ({ title, entries }) =>
                entries.length > 0 && (
                  <div key={title} className="model-group">
                    <h4>{title}</h4>
                    <div className="model-toggles">
                      {entries.map((choice) => (
                        <label key={choice.id}>
                          <ProviderMark provider={provider} />
                          <span className="model-toggle-title">
                            <span>{choice.name}</span>
                            {modelDetails(choice) && <small className="subtle">{modelDetails(choice)}</small>}
                          </span>
                          <input
                            type="checkbox"
                            role="switch"
                            className="switch"
                            checked={choice.visible}
                            aria-checked={choice.visible}
                            onChange={(event) =>
                              run(async () =>
                                workspace.setModelVisible(provider, choice.id, event.target.checked),
                              )
                            }
                          />
                        </label>
                      ))}
                    </div>
                  </div>
                ),
            )}
            {supported.length > 0 && provider !== "antigravity" && visibleLevels && (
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
