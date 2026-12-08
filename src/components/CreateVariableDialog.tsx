import { useId, useState } from "react";
import { Variables, type BindingView, type Scope, type View } from "../mygo";
import { credentialStore, thisComputer } from "../lib/platform";
import { act, useStore, zeroID } from "../lib/store";
import { validName } from "../lib/editor/template";
import { closeDialog } from "../lib/ui";
import { Dialog } from "./Dialog";


function bindingsIn(view: View | null, scope: string, collection?: string): BindingView[] {
  if (scope === "global") return view?.globals ?? [];
  const c = view?.collections.find((c) => c.id === collection);
  if (scope === "collection") return c?.variables ?? [];
  return c?.environments.find((e) => e.id === scope)?.variables ?? [];
}

/** "Create Variable from Selection…": name it and choose where it lives; the selection becomes {{name}}. */
export function CreateVariableDialog({ value, replace }: { value: string; replace: (name: string) => void }) {
  const view = useStore((s) => s.view);
  const collection = view?.collections.find((c) => c.id === view.editor?.variableCollection);
  const active = collection?.environments.find((e) => e.id === collection.activeEnvironment);
  const [name, setName] = useState("");
  const [scope, setScope] = useState(active?.id ?? (collection ? "collection" : "global"));
  const [secret, setSecret] = useState(false);
  const [submitted, setSubmitted] = useState(false);
  const [busy, setBusy] = useState(false);
  const id = useId();

  const taken = bindingsIn(view, scope, collection?.id).some((b) => b.binding.name === name);
  const problem = !name ? "Enter a name." : !validName(name) ? "Names start with a letter or _, then letters, digits, _, . or -."
    : taken ? "A variable with this name already exists there." : "";

  async function submit() {
    setSubmitted(true);
    if (problem) return;
    const target: Scope = scope === "global" || scope === "collection" ? { kind: scope } : { kind: "environment", environment: scope };
    setBusy(true);
    const created = await act(() => Variables.create(target, collection?.id ?? zeroID, name, value, secret));
    setBusy(false);
    closeDialog();
    // A value that looks like a credential makes Go ask first; replace the text once the variable exists.
    if (created) return replace(name);
    const stop = useStore.subscribe((s) => {
      if (s.view?.variablePrompt) return;
      stop();
      if (bindingsIn(s.view, scope, collection?.id).some((b) => b.binding.name === name)) replace(name);
    });
  }

  return (
    <Dialog title="Create Variable" onSubmit={() => void submit()} footer={
      <>
        <button type="button" className="button" onClick={closeDialog}>Cancel</button>
        <button type="submit" className="button primary" disabled={busy}>Create</button>
      </>
    }>
      <div className="dialog-fields">
        <div className="field">
          <label className="field-label" htmlFor={`${id}-name`}>Name</label>
          <input id={`${id}-name`} className="input code" value={name} autoFocus spellCheck={false} autoComplete="off"
            aria-invalid={(submitted && !!problem) || undefined} aria-describedby={submitted && problem ? `${id}-problem` : undefined}
            onChange={(e) => setName(e.target.value.trim())} />
          {submitted && problem && <p id={`${id}-problem`} className="field-problem" role="alert">{problem}</p>}
        </div>
        <div className="field">
          <label className="field-label" htmlFor={`${id}-scope`}>Defined in</label>
          <select id={`${id}-scope`} className="select" value={scope} onChange={(e) => setScope(e.target.value)}>
            {active && <option value={active.id}>Environment “{active.name}”</option>}
            {collection && <option value="collection">Collection “{collection.name}”</option>}
            <option value="global">Global ({thisComputer})</option>
          </select>
        </div>
        <label className="checkbox-row">
          <input type="checkbox" checked={secret} onChange={(e) => setSecret(e.target.checked)} />
          <span>Secret (stored in the {credentialStore})</span>
        </label>
        <div className="field">
          <span className="field-label">Value</span>
          <p className="field-help code">{secret ? "••••••••" : value}</p>
        </div>
      </div>
    </Dialog>
  );
}
