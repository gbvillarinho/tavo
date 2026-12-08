import { useEffect, useId, useState } from "react";
import { Library, System, type NodeView } from "../mygo";
import { act, call, useStore } from "../lib/store";
import { findNode, folders, parentOf } from "../lib/tree";
import { closeDialog } from "../lib/ui";
import { Dialog } from "./Dialog";

/** A new local collection: a name and where it goes (the default folder unless another is chosen). */
export function NewCollectionDialog() {
  const [name, setName] = useState("");
  const [parent, setParent] = useState("");
  const [isDefault, setIsDefault] = useState(true);
  const [problem, setProblem] = useState("");
  const [submitted, setSubmitted] = useState(false);
  const [busy, setBusy] = useState(false);
  const id = useId();

  useEffect(() => void call(() => Library.defaultLocation()).then(setParent, () => {}), []);
  // Go checks the name as it is typed; it is shown once the user tries to create.
  useEffect(() => {
    let live = true;
    void call(() => Library.nameProblem(name)).then((p) => live && setProblem(p), () => {});
    return () => void (live = false);
  }, [name]);

  async function chooseFolder() {
    const chosen = await act(() => System.chooseFolder("Choose the folder where the new collection will be created."));
    if (chosen) (setParent(chosen), setIsDefault(false));
  }

  async function submit() {
    setSubmitted(true);
    if (problem || busy) return;
    setBusy(true);
    try {
      await call(() => Library.create(name.trim(), parent, isDefault));
      closeDialog();
    } catch (error) {
      setProblem(error instanceof Error ? error.message : String(error));
    } finally {
      setBusy(false);
    }
  }

  const shown = submitted && problem;
  return (
    <Dialog title="New Collection" onSubmit={() => void submit()} footer={
      <>
        <button type="button" className="button" onClick={closeDialog} disabled={busy}>Cancel</button>
        <button type="submit" className="button primary" disabled={busy}>{busy ? "Creating…" : "Create"}</button>
      </>
    }>
      <div className="dialog-fields">
        <div className="field">
          <label className="field-label" htmlFor={`${id}-name`}>Name</label>
          <input id={`${id}-name`} className="input" value={name} autoFocus spellCheck={false} autoComplete="off"
            aria-invalid={!!shown || undefined} aria-describedby={`${id}-where${shown ? ` ${id}-problem` : ""}`}
            onChange={(e) => (setName(e.target.value), setSubmitted(false))} />
          {shown && <p id={`${id}-problem`} className="field-problem" role="alert">{problem}</p>}
        </div>
        <div className="field">
          <div className="field-row">
            <span className="field-label">Location</span>
            <button type="button" className="link-button" onClick={() => void chooseFolder()} disabled={busy}>Choose Folder…</button>
          </div>
          <p id={`${id}-where`} className="field-help path">Saved in {parent || "…"}</p>
        </div>
      </div>
    </Dialog>
  );
}

/** Move a folder or request to another folder of its collection (or its top level). */
export function MoveToDialog({ collection: collectionID, id: nodeID }: { collection: string; id: string }) {
  const collection = useStore((s) => s.view?.collections.find((c) => c.id === collectionID));
  const tree = collection?.tree ?? [];
  const node = findNode(tree, nodeID);
  const [destination, setDestination] = useState(() => parentOf(tree, nodeID) ?? "");
  const id = useId();
  if (!collection || !node) return null;

  // A folder can't move into itself or anything inside it.
  const inside = (candidate: NodeView) => node.folder && (candidate.id === node.id || !!findNode(node.children ?? [], candidate.id));
  const choices = folders(tree).filter(({ node: f }) => !inside(f));

  function submit() {
    const parent = destination || null;
    const siblings = (parent ? findNode(tree, parent)?.children ?? [] : tree).filter((n) => n.id !== nodeID);
    void act(() => Library.move(collectionID, nodeID, parent, siblings.length));
    closeDialog();
  }

  return (
    <Dialog title={`Move “${node.name}”`} onSubmit={submit} footer={
      <>
        <button type="button" className="button" onClick={closeDialog}>Cancel</button>
        <button type="submit" className="button primary">Move</button>
      </>
    }>
      <div className="dialog-fields">
        <div className="field">
          <label className="field-label" htmlFor={`${id}-to`}>To</label>
          <select id={`${id}-to`} className="select" value={destination} autoFocus onChange={(e) => setDestination(e.target.value)}>
            <option value="">Top level of “{collection.name}”</option>
            {choices.map(({ node: f, depth }) => (
              <option key={f.id} value={f.id}>{"    ".repeat(depth + 1)}{f.name}</option>
            ))}
          </select>
        </div>
      </div>
    </Dialog>
  );
}
