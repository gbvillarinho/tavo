import { useEffect, useLayoutEffect, useRef, useState } from "react";
import { System, Variables, type Item, type Reference, type Scope } from "../mygo";
import { thisComputer } from "../lib/platform";
import { act, call, useStore, zeroID } from "../lib/store";
import { openDialog } from "../lib/ui";
import { Icon } from "./Icon";

export interface OpenReference {
  item: Item;
  name: string;
  anchor: DOMRect;
}

/**
 * The popover of a clicked {{name}}: its value, editable in place when it is plain text (Go writes it where
 * it comes from), its source and what it shadows, Reveal for a secret, and Create Variable when nothing
 * defines it. Escape or a click outside closes it and focus goes back to the field.
 */
export function ReferencePopover({ open, onClose }: { open: OpenReference; onClose: () => void }) {
  const { item, name, anchor } = open;
  const view = useStore((s) => s.view);
  const [ref, setRef] = useState<Reference | null>(null);
  const [value, setValue] = useState("");
  const [secret, setSecret] = useState("");
  const [revealed, setRevealed] = useState<string | null>(null);
  const [position, setPosition] = useState({ left: anchor.left, top: anchor.bottom + 6 });
  const box = useRef<HTMLDivElement>(null);
  const editing = useRef(false);
  const saving = useRef<string | null>(null);

  // Read again whenever Go's view changes, so a value edited elsewhere shows here.
  useEffect(() => {
    let live = true;
    void call(() => Variables.reference(item, name)).then((r) => {
      if (!live) return;
      setRef(r);
      if (!editing.current) setValue(r.editable?.value ?? "");
    }).catch(() => {});
    return () => void (live = false);
  }, [item, name, view]);

  useEffect(() => {
    const previous = document.activeElement as HTMLElement | null;
    function outside(event: MouseEvent) {
      if (!box.current?.contains(event.target as Node)) onClose();
    }
    document.addEventListener("mousedown", outside);
    return () => {
      document.removeEventListener("mousedown", outside);
      previous?.focus();
    };
  }, [onClose]);

  // Keep it on screen: below the reference, or above when there is no room.
  useLayoutEffect(() => {
    const rect = box.current?.getBoundingClientRect();
    if (!rect) return;
    const left = Math.max(8, Math.min(anchor.left, innerWidth - rect.width - 8));
    const top = anchor.bottom + 6 + rect.height > innerHeight - 8 ? anchor.top - rect.height - 6 : anchor.bottom + 6;
    setPosition({ left, top });
  }, [anchor, ref]);

  // Focus the first control once loaded, and the value once there is one to edit (after Create Variable).
  useEffect(() => {
    if (ref) box.current?.querySelector<HTMLElement>("input, button")?.focus();
  }, [ref === null, !!ref?.editable]);

  async function save() {
    editing.current = false;
    const source = ref?.editable;
    if (!source || value === source.value || value === saving.current) return;
    saving.current = value;
    await act(() => Variables.setValue(item, source, value));
    saving.current = null;
  }

  function secretScope(): Scope | null {
    const s = ref?.secret;
    if (!s) return null;
    if (s.global) return { kind: "global" };
    const c = view?.collections.find((c) => c.id === s.collection);
    if (c?.variables.some((v) => v.binding.id === s.binding)) return { kind: "collection" };
    return c?.activeEnvironment ? { kind: "environment", environment: c.activeEnvironment } : null;
  }

  async function setSecretValue() {
    const s = ref?.secret;
    const scope = secretScope();
    if (!s || !scope || !secret) return;
    await act(() => Variables.setSecretValue(scope, s.collection ?? zeroID, s.binding, secret));
    setSecret("");
  }

  async function reveal() {
    const s = ref?.secret;
    if (!s) return;
    if (revealed !== null) return setRevealed(null);
    const result = await act(() => Variables.reveal(s.global, s.collection ?? zeroID, s.binding));
    if (result) setRevealed(result.found ? result.value : `Not set on ${thisComputer}`);
  }

  async function create() {
    const target = view?.collections.find((c) => c.id === editorCollection());
    const active = target?.environments.find((e) => e.id === target.activeEnvironment);
    const choice = await act(() => System.contextMenu([
      ...(target && active ? [{ id: "environment", label: `In Environment “${active.name}”` }] : []),
      ...(target ? [{ id: "collection", label: `In Collection “${target.name}”` }] : []),
      { id: "global", label: "Global" },
    ]));
    if (!choice) return;
    const scope: Scope = choice === "environment" ? { kind: "environment", environment: active!.id } : { kind: choice as "collection" | "global" };
    await act(() => Variables.create(scope, target?.id ?? zeroID, name, "", false));
  }

  function editorCollection() {
    return view?.editor?.variableCollection;
  }

  const problem = ref?.info.status === "problem";
  return (
    <div ref={box} className="reference-popover" role="dialog" aria-label={`{{${name}}}`}
      style={{ left: position.left, top: position.top }}
      onKeyDown={(e) => e.key === "Escape" && (e.preventDefault(), e.stopPropagation(), onClose())}>
      <div className="reference-title">
        <span className="code">{`{{${name}}}`}</span>
        {problem && <span className="reference-problem" role="img" aria-label="Unresolved"><Icon name="warning" /></span>}
      </div>
      {!ref ? (
        <p className="reference-note">Loading…</p>
      ) : ref.editable ? (
        <>
          <input className="cell-input code reference-value" aria-label={`Value of ${name}`} placeholder="Value" value={value} spellCheck={false} autoComplete="off"
            onFocus={() => (editing.current = true)}
            onChange={(e) => setValue(e.target.value)}
            onBlur={() => void save()}
            onKeyDown={(e) => {
              if (e.key === "Enter") void save();
              if (e.key === "Escape" && value !== ref.editable!.value) {
                e.stopPropagation();
                setValue(ref.editable!.value);
              }
            }} />
          {ref.source && <p className="reference-note">{ref.source}</p>}
        </>
      ) : (
        <p className={`reference-summary code${problem ? " problem" : ""}`}>{revealed !== null ? `${revealed} — revealed` : ref.info.summary}</p>
      )}
      {!ref?.editable && ref?.source && <p className="reference-note">{ref.source}</p>}
      {!!ref?.shadowed?.length && <p className="reference-note">Also defined in: {ref.shadowed.join(", ")}</p>}
      {ref?.secret && (ref.missing ? (
        <form className="reference-secret" onSubmit={(e) => (e.preventDefault(), void setSecretValue())}>
          <input type="password" className="cell-input code" aria-label={`Value on ${thisComputer}`} placeholder={`Value on ${thisComputer}`}
            value={secret} onChange={(e) => setSecret(e.target.value)} autoComplete="off" />
          <button type="submit" className="button small" disabled={!secret}>Set Value</button>
        </form>
      ) : (
        <button type="button" className="link-button" onClick={() => void reveal()}>{revealed === null ? "Reveal" : "Hide"}</button>
      ))}
      <div className="reference-actions">
        {ref?.undefined && !name.startsWith("$") && (
          <button type="button" className="button small" onClick={() => void create()}>Create Variable…</button>
        )}
        {ref && (!problem || !ref.undefined) && (
          <button type="button" className="link-button" onClick={() => (onClose(), openDialog({ kind: "variables", collection: editorCollection() }))}>
            Manage Variables…
          </button>
        )}
      </div>
    </div>
  );
}
