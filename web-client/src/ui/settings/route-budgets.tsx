import { useState } from "react";
import { failure } from "../../workspace/load-state";
import { budgetReset, budgetUsage, type RouteBudget } from "../../workspace/router-routes";
import { Dialog } from "../design-system/dialog";
import { useSnapshot, useWorkspace } from "../workspace-context";

type BudgetSelection = { hostId: string; id: string; name: string; budget: RouteBudget };

export function RouteBudgets() {
  const workspace = useWorkspace();
  const { selectedHostId } = useSnapshot();
  const [editing, setEditing] = useState<BudgetSelection>();
  const budgets = selectedHostId ? workspace.routeBudgets(selectedHostId) : [];

  return (
    <>
      {selectedHostId && budgets.length > 0 && (
        <section className="settings-section account-section">
          <h3>Route Budgets</h3>
          {budgets.map(
            ({ id, name, budget }) =>
              budget && (
                <button
                  type="button"
                  className="account-choice"
                  key={id}
                  onClick={() => setEditing({ hostId: selectedHostId, id, name, budget })}
                >
                  <span>{name}</span>
                  <small className="subtle">{budgetUsage(budget)}</small>
                </button>
              ),
          )}
        </section>
      )}
      {editing && <BudgetEditor selection={editing} close={() => setEditing(undefined)} />}
    </>
  );
}

function BudgetEditor({ selection, close }: { selection: BudgetSelection; close(): void }) {
  const workspace = useWorkspace();
  const [amount, setAmount] = useState(String(selection.budget.limitUsd));
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState<string>();
  const limit = Number(amount);
  const canSave = Number.isFinite(limit) && limit > 0 && limit !== selection.budget.limitUsd && !saving;
  const save = async () => {
    if (!canSave) return;
    setSaving(true);
    setError(undefined);
    try {
      await workspace.setMonthlyBudget(selection.hostId, selection.id, limit);
      close();
    } catch (reason) {
      setError(failure(reason));
      setSaving(false);
    }
  };

  return (
    <Dialog title={selection.name} close={() => !saving && close()}>
      <form
        className="settings-form"
        onSubmit={(event) => {
          event.preventDefault();
          void save();
        }}
      >
        <label>
          USD per month
          <input
            type="number"
            step="any"
            inputMode="decimal"
            value={amount}
            required
            disabled={saving}
            onChange={(event) => setAmount(event.target.value)}
          />
        </label>
        <small className="subtle">
          {budgetUsage(selection.budget)} · {budgetReset(selection.budget)}
        </small>
        {error && <p className="error">{error}</p>}
        <button type="submit" className="primary" disabled={!canSave}>
          Save
        </button>
      </form>
    </Dialog>
  );
}
