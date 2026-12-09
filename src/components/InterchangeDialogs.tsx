import { useEffect, useId, useState } from "react";
import {
  Interchange, Library, System,
  type ExportFormat, type ExportFormatChoice, type ExportPreview, type FindingView, type ImportPreview, type ImportSource, type InterchangeScope, type Severity,
} from "../mygo";
import { act, call, useStore } from "../lib/store";
import { credentialStore, fileManager } from "../lib/platform";
import { findNode } from "../lib/tree";
import { closeDialog } from "../lib/ui";
import { Dialog } from "./Dialog";

const message = (error: unknown) => (error instanceof Error ? error.message : String(error));
const severities: Severity[] = ["fatal", "security", "lossy", "info"];

/** A sheet id names this dialog's preview in Go; closing the dialog drops it. */
function useSheet() {
  const [sheet] = useState(() => crypto.randomUUID());
  useEffect(() => () => void Interchange.discard(sheet).catch(() => {}), [sheet]);
  return sheet;
}

/** What a recipient (or the imported collection) would see differently, grouped by severity. */
function Findings({ findings, heading }: { findings: FindingView[]; heading: (severity: Severity, count: number) => string }) {
  if (findings.length === 0) return null;
  return (
    <div className="findings" tabIndex={0} role="region" aria-label="Findings">
      {severities.map((severity) => {
        const group = findings.filter((f) => f.severity === severity);
        return group.length === 0 ? null : (
          <section key={severity} className="finding-group">
            <h3 className="finding-heading">{heading(severity, group.length)}</h3>
            <ul>
              {group.map((f, i) => (
                <li key={i} className={f.blocking ? "finding blocking" : "finding"}>
                  <span className="finding-label">{f.label + (f.field ? `, ${f.field}` : "")}</span>
                  <span className="finding-message">{f.message}</span>
                </li>
              ))}
            </ul>
          </section>
        );
      })}
    </div>
  );
}

/** The preview's state line: reading, what it holds, or why there is none. Keeps its height while reading. */
function Summary({ title, text, problem }: { title?: string; text?: string; problem?: string }) {
  return (
    <div className={title === undefined ? "interchange-summary" : "interchange-summary titled"} aria-live="polite">
      {title !== undefined && <p className="interchange-format">{title}</p>}
      {problem ? <p className="field-problem" role="alert">{problem}</p> : <p className="field-help">{text ?? "Reading…"}</p>}
    </div>
  );
}

function Done({ title, detail, warning, children }: { title: string; detail?: string; warning?: string; children?: React.ReactNode }) {
  return (
    <Dialog title={title} className="interchange-dialog" onSubmit={closeDialog} footer={<>{children}<button type="submit" className="button primary" data-autofocus>Done</button></>}>
      <div role="status" className="dialog-fields">
        {detail && <p className="field-help path">{detail}</p>}
        {warning && <p className="field-warning">{warning}</p>}
      </div>
    </Dialog>
  );
}

// Import

/**
 * Import of a file, folder or clipboard text. It previews what would be created and every finding, asks
 * about credentials only when there are some, and writes nothing until Import: a new collection, or one new
 * folder in an open collection with its conflicts listed.
 */
export function ImportDialog({ source, collection: initial }: { source: ImportSource; collection?: string }) {
  const collections = (useStore((s) => s.view?.collections) ?? []).filter((c) => c.available);
  const sheet = useSheet();
  const id = useId();
  const [credentials, setCredentials] = useState("secrets");
  const [destination, setDestination] = useState(initial ?? "");
  const [variables, setVariables] = useState("keepExisting");
  const [accept, setAccept] = useState(false);
  const [preview, setPreview] = useState<ImportPreview>();
  const [problem, setProblem] = useState("");
  const [name, setName] = useState("");
  const [nameProblem, setNameProblem] = useState("");
  const [parent, setParent] = useState("");
  const [isDefault, setIsDefault] = useState(true);
  const [busy, setBusy] = useState(false);
  const [done, setDone] = useState<{ message: string; warning?: string }>();

  useEffect(() => void call(() => Library.defaultLocation()).then(setParent, () => {}), []);
  useEffect(() => {
    let live = true;
    const request = { source, credentials, collection: destination || undefined, variables, acceptDifferences: accept };
    call(() => Interchange.previewImport(sheet, request)).then(
      (p) => {
        if (!live) return;
        setPreview(p);
        setProblem("");
        setName((n) => n || p.suggestedName);
      },
      (error) => live && (setPreview(undefined), setProblem(message(error))),
    );
    return () => void (live = false);
  }, [sheet, source, credentials, destination, variables, accept]);

  async function chooseFolder() {
    const chosen = await act(() => System.chooseFolder("Choose the folder where the imported collection will be created."));
    if (chosen) (setParent(chosen), setIsDefault(false));
  }

  async function submit() {
    if (!preview || preview.blocked || busy) return;
    if (!destination) {
      const found = await call(() => Library.nameProblem(name));
      if (found) return setNameProblem(found);
    }
    setBusy(true);
    try {
      setDone(await call(() => Interchange.commitImport(sheet, name.trim(), parent, isDefault)));
    } catch (error) {
      setProblem(message(error));
    } finally {
      setBusy(false);
    }
  }

  if (done) return <Done title="Imported" detail={done.message} warning={done.warning} />;

  const title = source.path ? `Import “${source.path.split(/[\\/]/).pop()}”` : `Import from ${source.name || "Clipboard"}`;
  const target = collections.find((c) => c.id === destination);
  const variableConflicts = preview?.conflicts.some((c) => c.kind === "variable");
  return (
    <Dialog title={title} className="interchange-dialog" onSubmit={() => void submit()} footer={
      <>
        <button type="button" className="button" onClick={closeDialog} disabled={busy}>Cancel</button>
        <button type="submit" className="button primary" disabled={!preview || preview.blocked || busy}>{busy ? "Importing…" : "Import"}</button>
      </>
    }>
      <p className="field-help">Nothing in the import is run or sent, and the original is not changed.</p>
      <Summary title={preview?.formatTitle ?? ""} text={preview?.summary} problem={problem} />
      {preview && (
        <>
          <Findings findings={preview.findings} heading={(severity, count) =>
            ({ fatal: "Can't import", security: "Credentials", lossy: "Not imported exactly", info: count === 1 ? "Note" : "Notes" })[severity]} />
          {preview.hasLossy && (
            <label className="checkbox-row">
              <input type="checkbox" checked={accept} onChange={(e) => setAccept(e.target.checked)} />
              <span>Import with the differences listed above</span>
            </label>
          )}
          <div className="dialog-fields">
            {preview.hasCredentials && (
              <div className="field">
                <label className="field-label" htmlFor={`${id}-credentials`}>Credentials</label>
                <select id={`${id}-credentials`} className="select" value={credentials} onChange={(e) => setCredentials(e.target.value)}>
                  <option value="secrets">Store in the {credentialStore} as secret variables</option>
                  <option value="plainText">Keep as text in the collection files</option>
                </select>
                <p className="field-help">Credentials are recognized by name and pattern, which can miss some. Review the imported requests before sharing the collection.</p>
              </div>
            )}
            <div className="field">
              <label className="field-label" htmlFor={`${id}-destination`}>Destination</label>
              <select id={`${id}-destination`} className="select" value={destination} onChange={(e) => setDestination(e.target.value)}>
                <option value="">New collection</option>
                {collections.map((c) => <option key={c.id} value={c.id}>{c.name}</option>)}
              </select>
            </div>
            {!destination ? (
              <>
                <div className="field">
                  <label className="field-label" htmlFor={`${id}-name`}>Name</label>
                  <input id={`${id}-name`} className="input" value={name} spellCheck={false} autoComplete="off"
                    aria-invalid={!!nameProblem || undefined} aria-describedby={nameProblem ? `${id}-name-problem` : undefined}
                    onChange={(e) => (setName(e.target.value), setNameProblem(""))} />
                  {nameProblem && <p id={`${id}-name-problem`} className="field-problem" role="alert">{nameProblem}</p>}
                </div>
                <div className="field">
                  <div className="field-row">
                    <span className="field-label">Location</span>
                    <button type="button" className="link-button" onClick={() => void chooseFolder()} disabled={busy}>Choose Folder…</button>
                  </div>
                  <p className="field-help path">Saved in {parent || "…"}</p>
                </div>
              </>
            ) : preview.conflicts.length > 0 && (
              <div className="field">
                <span className="field-label">Already in “{target?.name}”</span>
                {variableConflicts && (
                  <select aria-label="Collection variables with the same name" className="select" value={variables} onChange={(e) => setVariables(e.target.value)}>
                    <option value="keepExisting">Keep the existing variable values</option>
                    <option value="useImported">Use the imported variable values</option>
                  </select>
                )}
                <ul className="conflicts">{preview.conflicts.map((c, i) => <li key={i} className="field-help">{c.message}</li>)}</ul>
              </div>
            )}
          </div>
        </>
      )}
    </Dialog>
  );
}

// Export

/**
 * Export of a collection, folder, request or environments. It previews the exact output from the saved
 * files and lists what a recipient would see differently; it publishes only once each kind of finding is
 * accepted: suspected credentials by exporting a redacted copy, differences by accepting them.
 */
export function ExportDialog({ collection: collectionID, scope, format: requested }: { collection: string; scope: InterchangeScope; format?: ExportFormat }) {
  const collection = useStore((s) => s.view?.collections.find((c) => c.id === collectionID));
  const environments = collection?.environments ?? [];
  const sheet = useSheet();
  const id = useId();
  const [formats, setFormats] = useState<ExportFormatChoice[]>([]);
  const [format, setFormat] = useState<ExportFormat>(requested ?? "tavo");
  const [included, setIncluded] = useState<string[]>(() => (scope.kind === "collection" ? environments.map((e) => e.id) : []));
  const [resolveShared, setResolveShared] = useState(false);
  const [curlEnvironment, setCurlEnvironment] = useState(collection?.activeEnvironment ?? "");
  const [redact, setRedact] = useState(false);
  const [accept, setAccept] = useState(false);
  const [preview, setPreview] = useState<ExportPreview>();
  const [problem, setProblem] = useState("");
  const [busy, setBusy] = useState(false);
  const [copied, setCopied] = useState(false);
  const [published, setPublished] = useState("");

  useEffect(() => {
    void call(() => Interchange.exportFormats(scope)).then((choices) => {
      setFormats(choices);
      setFormat((f) => (choices.some((c) => c.value === f) ? f : choices[0]?.value ?? "tavo"));
    }, () => {});
  }, [scope]);

  useEffect(() => {
    let live = true;
    setCopied(false);
    const request = {
      collection: collectionID, scope, format, environments: included, resolveShared,
      curlEnvironment: resolveShared && curlEnvironment ? curlEnvironment : undefined, redact, acceptDifferences: accept,
    };
    call(() => Interchange.previewExport(sheet, request)).then(
      (p) => live && (setPreview(p), setProblem(p.problem ?? "")),
      (error) => live && (setPreview(undefined), setProblem(message(error))),
    );
    return () => void (live = false);
  }, [sheet, collectionID, scope, format, included, resolveShared, curlEnvironment, redact, accept]);

  async function submit() {
    if (!preview || preview.blocked || busy) return;
    setBusy(true);
    setProblem("");
    try {
      if (format === "curl") {
        await call(() => Interchange.copyExport(sheet));
        setCopied(true);
      } else {
        const path = await call(() => Interchange.publishExport(sheet, preview.suggestedName, preview.directory));
        if (path) setPublished(path);
      }
    } catch (error) {
      setProblem(message(error));
    } finally {
      setBusy(false);
    }
  }

  if (published) {
    const name = published.split(/[\\/]/).pop();
    return (
      <Done title={`Exported “${name}”`} detail={published.slice(0, published.length - (name?.length ?? 0))}>
        <button type="button" className="button" onClick={() => void act(() => System.reveal(published))}>Show in {fileManager}</button>
      </Done>
    );
  }

  const tree = collection?.tree ?? [];
  const nodeName = findNode(tree, scope.id)?.name ?? "";
  const envName = (envID: string) => environments.find((e) => e.id === envID)?.name ?? "";
  const title =
    scope.kind === "collection" ? `Export “${collection?.name ?? "Collection"}”`
    : scope.kind === "folder" ? `Export Folder “${nodeName}”`
    : scope.kind === "request" ? (format === "curl" ? `Copy “${nodeName}” as cURL` : `Export Request “${nodeName}”`)
    : scope.environments?.length === 1 ? `Export Environment “${envName(scope.environments[0]!)}”` : "Export Environments";
  const formatTitle = formats.find((f) => f.value === format)?.title ?? format;
  const showEnvironments = format !== "curl" && scope.kind !== "environments" && environments.length > 0;
  const toggle = (envID: string, on: boolean) => setIncluded((list) => (on ? [...list, envID] : list.filter((x) => x !== envID)));

  return (
    <Dialog title={title} className="interchange-dialog" onSubmit={() => void submit()} footer={
      <>
        <button type="button" className="button" onClick={closeDialog} disabled={busy}>Cancel</button>
        <button type="submit" className="button primary" disabled={!preview || preview.blocked || busy}>
          {format === "curl" ? (copied ? "Copied" : "Copy") : busy ? "Exporting…" : "Export…"}
        </button>
      </>
    }>
      <p className="field-help">Exports the saved files. Secrets, local values and global variables are never included.</p>
      <div className="dialog-fields">
        {formats.length > 1 && (
          <div className="field">
            <label className="field-label" htmlFor={`${id}-format`}>Format</label>
            <select id={`${id}-format`} className="select" value={format} autoFocus onChange={(e) => setFormat(e.target.value as ExportFormat)}>
              {formats.map((f) => <option key={f.value} value={f.value}>{f.title}</option>)}
            </select>
          </div>
        )}
        {format === "curl" && (
          <div className="field">
            <label className="field-label" htmlFor={`${id}-values`}>Variables</label>
            <select id={`${id}-values`} className="select" value={resolveShared ? "shared" : "keep"} onChange={(e) => setResolveShared(e.target.value === "shared")}>
              <option value="keep">Keep references ({"{{name}}"})</option>
              <option value="shared">Use shared values</option>
            </select>
            {resolveShared && (
              <select aria-label="Environment" className="select" value={curlEnvironment} onChange={(e) => setCurlEnvironment(e.target.value)}>
                <option value="">No environment</option>
                {environments.map((e) => <option key={e.id} value={e.id}>{e.name}</option>)}
              </select>
            )}
          </div>
        )}
        {showEnvironments && (
          <fieldset className="field">
            <legend className="field-label">Environments</legend>
            {environments.map((e) => (
              <label key={e.id} className="checkbox-row">
                <input type="checkbox" checked={included.includes(e.id)} onChange={(event) => toggle(e.id, event.target.checked)} />
                <span>{e.name}</span>
              </label>
            ))}
          </fieldset>
        )}
      </div>
      <Summary text={preview && (preview.summary + (preview.edited > 0 ? ` • ${preview.edited} edited request${preview.edited === 1 ? "" : "s"} excluded, the saved versions are exported` : ""))}
        problem={problem} />
      {preview && (
        <>
          <Findings findings={preview.findings} heading={(severity, count) =>
            ({ fatal: "Can't export", security: redact ? "Removed from the copy" : "Possible credentials", lossy: `Differences in ${formatTitle}`, info: count === 1 ? "Note" : "Notes" })[severity]} />
          {(preview.hasSecurity || redact) && (
            <label className="checkbox-row">
              <input type="checkbox" checked={redact} onChange={(e) => setRedact(e.target.checked)} />
              <span>Export a redacted copy, without values that look like credentials</span>
            </label>
          )}
          {preview.hasLossy && (
            <label className="checkbox-row">
              <input type="checkbox" checked={accept} onChange={(e) => setAccept(e.target.checked)} />
              <span>Accept the differences listed above</span>
            </label>
          )}
        </>
      )}
    </Dialog>
  );
}
