import { useEffect, useId, useState } from "react";
import { Requests, System, type Item, type Snippet, type SnippetFormat } from "../mygo";
import { act, call, itemKey } from "../lib/store";
import { scanShell } from "../lib/shell";
import { closeDialog } from "../lib/ui";
import { Dialog } from "./Dialog";

const formats: { value: SnippetFormat; title: string }[] = [{ value: "curl", title: "cURL" }, { value: "httpie", title: "HTTPie" }];
const stored = (): SnippetFormat => (localStorage.getItem("snippetFormat") === "httpie" ? "httpie" : "curl");

/** The command with its tokens colored, as the body viewer colors JSON. */
function Command({ text, label }: { text: string; label: string }) {
  const parts: React.ReactNode[] = [];
  let at = 0;
  for (const t of scanShell(text)) {
    if (t.from > at) parts.push(text.slice(at, t.from));
    parts.push(<span key={t.from} className={`tok-${t.kind}`}>{text.slice(t.from, t.to)}</span>);
    at = t.to;
  }
  parts.push(text.slice(at));
  return <pre className="snippet selectable" tabIndex={0} aria-label={label}>{parts}</pre>;
}

/**
 * The request as a cURL or HTTPie command. Variables are resolved as they are now; secret values stay
 * `{{name}}` placeholders unless the user includes them (Go decides which values are secret).
 */
export function SnippetDialog({ item }: { item: Item }) {
  const [format, setFormat] = useState<SnippetFormat>(stored);
  const [includeSecrets, setIncludeSecrets] = useState(false);
  const [snippet, setSnippet] = useState<Snippet>();
  const [copied, setCopied] = useState(false);
  const id = useId();

  // The item is a new object after each view refresh; only another request should read again.
  const key = itemKey(item);
  useEffect(() => {
    let live = true;
    setCopied(false);
    localStorage.setItem("snippetFormat", format);
    void call(() => Requests.snippet(item, format, includeSecrets)).then((s) => live && setSnippet(s), () => {});
    return () => void (live = false);
  }, [key, format, includeSecrets]);

  async function copy() {
    if (!snippet) return;
    await act(() => System.copyText(snippet.text));
    setCopied(true);
  }

  const title = formats.find((f) => f.value === format)!.title;
  return (
    <Dialog title="Copy as Command" className="snippet-dialog" onSubmit={() => void copy()} footer={
      <>
        <button type="button" className="button" onClick={closeDialog}>Done</button>
        <button type="submit" className="button primary" disabled={!snippet}>{copied ? "Copied" : "Copy"}</button>
      </>
    }>
      <div className="field-row">
        <p className="field-help">Run it in a terminal or share it. Variables use their current values.</p>
        <label className="visually-hidden" htmlFor={`${id}-format`}>Format</label>
        <select id={`${id}-format`} className="select snippet-format" value={format} onChange={(e) => setFormat(e.target.value as SnippetFormat)}>
          {formats.map((f) => <option key={f.value} value={f.value}>{f.title}</option>)}
        </select>
      </div>
      <Command text={snippet?.text ?? ""} label={`${title} command`} />
      {snippet?.usesSecrets && (
        <div className="field">
          <label className="checkbox-row">
            <input type="checkbox" checked={includeSecrets} onChange={(e) => setIncludeSecrets(e.target.checked)} />
            <span>Include secret values</span>
          </label>
          {includeSecrets
            ? <p className="field-warning" role="alert">The command contains secret values. Anyone who sees it can use them.</p>
            : <p className="field-help">Secret values are shown as {"{{name}}"} placeholders.</p>}
        </div>
      )}
      {snippet?.problems.map((p, i) => <p key={i} className="field-help">{p}</p>)}
      <p className="visually-hidden" role="status">{copied ? `${title} command copied` : ""}</p>
    </Dialog>
  );
}
