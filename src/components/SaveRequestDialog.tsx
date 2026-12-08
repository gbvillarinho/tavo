import { useId, useState } from "react";
import { Requests, type EditorView } from "../mygo";
import { act, useStore } from "../lib/store";
import { folders } from "../lib/tree";
import { Dialog } from "./Dialog";

/** Saving a scratch request: a name, an open collection and a folder in it. */
export function SaveRequestDialog({ editor }: { editor: EditorView }) {
  const collections = useStore((s) => s.view?.collections ?? []).filter((c) => c.available);
  const [name, setName] = useState(editor.document.name === "Untitled Request" ? editor.suggestedName : editor.document.name);
  const [collection, setCollection] = useState(
    collections.find((c) => c.id === editor.variableCollection)?.id ?? collections[0]?.id ?? "");
  const [folder, setFolder] = useState("");
  const [problem, setProblem] = useState("");
  const id = useId();
  const tree = collections.find((c) => c.id === collection)?.tree ?? [];
  const choices = folders(tree);
  const close = () => void act(() => Requests.dismissSavePrompt(editor.item));

  function submit() {
    if (!name.trim()) return setProblem("Enter a name.");
    if (!collection) return;
    void act(() => Requests.saveTo(editor.item, name.trim(), collection, folder || null));
  }

  return (
    <Dialog title="Save Request" onClose={close} onSubmit={submit} footer={
      <>
        <button type="button" className="button" onClick={close}>Cancel</button>
        <button type="submit" className="button primary" disabled={!collection}>Save</button>
      </>
    }>
      <div className="dialog-fields">
        <div className="field">
          <label className="field-label" htmlFor={`${id}-name`}>Name</label>
          <input id={`${id}-name`} className="input" value={name} autoFocus spellCheck={false} autoComplete="off"
            aria-invalid={!!problem || undefined} aria-describedby={problem ? `${id}-problem` : undefined}
            onFocus={(e) => e.target.select()}
            onChange={(e) => (setName(e.target.value), setProblem(""))} />
          {problem && <p id={`${id}-problem`} className="field-problem" role="alert">{problem}</p>}
        </div>

        <div className="field">
          <label className="field-label" htmlFor={`${id}-collection`}>Collection</label>
          {collections.length ? (
            <select id={`${id}-collection`} className="select" value={collection}
              onChange={(e) => (setCollection(e.target.value), setFolder(""))}>
              {collections.map((c) => <option key={c.id} value={c.id}>{c.name}</option>)}
            </select>
          ) : (
            <p id={`${id}-collection`} className="field-help">No open collections. Create or open one from the sidebar first.</p>
          )}
        </div>

        {choices.length > 0 && (
          <div className="field">
            <label className="field-label" htmlFor={`${id}-folder`}>Folder</label>
            <select id={`${id}-folder`} className="select" value={folder} onChange={(e) => setFolder(e.target.value)}>
              <option value="">Top level</option>
              {choices.map(({ node }) => <option key={node.id} value={node.id}>{node.directory ?? node.name}</option>)}
            </select>
          </div>
        )}
      </div>
    </Dialog>
  );
}
