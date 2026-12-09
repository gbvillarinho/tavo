import { useEffect, useMemo, useRef, useState } from "react";
import type { EditorView } from "@codemirror/view";
import { Requests, Session, System, type Body, type EditorView as RequestView, type HTTPRequest } from "../mygo";
import { cancel, send } from "../lib/commands";
import { mixesLineBreaks } from "../lib/editor/body";
import type { TemplateContext } from "../lib/editor/template";
import { methodColor, methods } from "../lib/methods";
import { shortcut } from "../lib/platform";
import { act, editRequest, editURL, itemKey, useEditorRequest, windowID } from "../lib/store";
import { askText, openDialog, useUI } from "../lib/ui";
import { Banner } from "./Banner";
import { CodeField } from "./CodeField";
import { Icon } from "./Icon";
import { KeyValueTable } from "./KeyValueTable";
import { SectionTabs } from "./SectionTabs";

type Section = "params" | "headers" | "body";

/** Rows that will be sent: enabled and not blank. */
const sent = (rows: HTTPRequest["query"]) => rows.filter((r) => r.enabled && (r.name !== "" || r.value !== "")).length;

export function RequestEditor({ editor, context }: { editor: RequestView; context: TemplateContext }) {
  const current = useEditorRequest()!;
  const request = current.request;
  const item = editor.item;
  const [section, setSection] = useState<Section>("params");
  const readOnly = !!editor.restriction;

  const change = (update: (r: HTTPRequest) => HTTPRequest) => editRequest(item, update);

  return (
    <div className="request-editor">
      {editor.restriction && (
        <p className="read-only-note"><Icon name="lock" /> Read-only: {editor.restriction}</p>
      )}
      <Banners editor={editor} />
      <RequestLine editor={editor} request={request} url={current.url} context={context} />
      <SectionTabs label="Request section" value={section} onChange={setSection} items={[
        { value: "params", title: "Params", count: sent(request.query) },
        { value: "headers", title: "Headers", count: sent(request.headers) },
        { value: "body", title: "Body", count: request.body.type === "text" && request.body.text ? 1 : 0, countLabel: "has content" },
      ]} />
      <div className="request-section" role="tabpanel" id={`request-${section}`} aria-label={section} inert={readOnly || undefined}>
        {section === "params" && (
          <KeyValueTable kind="Parameter" rows={request.query} context={context} onChange={(query) => change((r) => ({ ...r, query }))} />
        )}
        {section === "headers" && (
          <KeyValueTable kind="Header" rows={request.headers} context={context} onChange={(headers) => change((r) => ({ ...r, headers }))} />
        )}
        {section === "body" && <BodyEditor id={itemKey(item)} request={request} context={context} onChange={(body) => change((r) => ({ ...r, body }))} />}
      </div>
    </div>
  );
}

/** Shown above the request line when its file changed, disappeared, can't be read, or a send was blocked. */
function Banners({ editor }: { editor: RequestView }) {
  const item = editor.item;
  const banners: React.ReactNode[] = [];
  const file = editor.file;
  if (file.kind === "changedOnDisk" && !editor.keepsMine) {
    banners.push(
      <Banner key="changed" tone="warning" icon="sync" text="This request was changed outside Tavo, and you have unsaved changes. Nothing is overwritten unless you choose to.">
        <button type="button" onClick={() => void act(() => Requests.reloadFromDisk(item))}>Discard Mine and Reload</button>
        <button type="button" onClick={() => void act(() => Requests.saveMineAsCopy(windowID, item))}>Save Mine as Copy</button>
        <button type="button" onClick={() => void act(() => Requests.keepMine(item))}>Keep Mine</button>
      </Banner>,
    );
  } else if (file.kind === "deleted") {
    banners.push(
      <Banner key="deleted" tone="warning" icon="trash" text="The file of this request was deleted or moved outside Tavo. Save to write it again, or close the tab.">
        <button type="button" onClick={() => void act(() => Session.discardAndClose(windowID, item))}>Close Tab</button>
      </Banner>,
    );
  } else if (file.kind === "unreadable") {
    banners.push(<Banner key="unreadable" tone="warning" icon="warning" text={`The file of this request can't be read right now: ${file.reason ?? ""}`} />);
  }
  if (editor.droppedCredentials.length > 0) {
    banners.push(
      <Banner key="dropped" icon="key" text={`These credential values were not kept when Tavo quit, because Tavo never writes them to disk outside the credential store: ${editor.droppedCredentials.join(", ")}.`}>
        <button type="button" onClick={() => void act(() => Requests.dismissDroppedCredentials(item))}>Dismiss</button>
      </Banner>,
    );
  }
  if (editor.sendProblems.length > 0) {
    banners.push(
      <Banner key="problems" tone="danger" icon="warning" text={`Not sent. ${editor.sendProblems.join(" ")}`}>
        <button type="button" onClick={() => openDialog({ kind: "variables" })}>Show Variables</button>
        <button type="button" onClick={() => void act(() => Requests.dismissSendProblems(item))}>Dismiss</button>
      </Banner>,
    );
  }
  return banners.length > 0 ? <div className="banners">{banners}</div> : null;
}

/** Method and URL share one field, so they read as one address; Send stands beside it as the only accent. */
function RequestLine({ editor, request, url, context }: { editor: RequestView; request: HTTPRequest; url: string; context: TemplateContext }) {
  const item = editor.item;
  const urlView = useRef<EditorView | null>(null);
  const focusRequest = useUI((s) => s.focusURL);
  const [focused, setFocused] = useState(false);
  /** The request a pasted curl command replaced, for Undo. */
  const pasted = useRef<HTTPRequest | null>(null);

  useEffect(() => {
    if (focusRequest) urlView.current?.focus();
  }, [focusRequest]);

  async function chooseMethod(event: React.MouseEvent | React.KeyboardEvent) {
    event.preventDefault();
    const entries = [
      ...methods.map((m) => ({ id: m, label: m, checked: m === request.method })),
      { id: "", label: "", separator: true },
      { id: "custom", label: "Custom…" },
    ];
    const chosen = await act(() => System.contextMenu(entries));
    if (chosen === "custom") {
      askText({
        title: "Custom Method",
        label: "Method",
        initial: request.method,
        action: "Use",
        note: "HTTP method names are case-sensitive, for example PROPFIND or PURGE.",
        validate: (text) => (/^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/.test(text) ? "" : "A method is one word of letters, digits or !#$%&'*+.^_`|~-, without spaces."),
        onSubmit: (method) => editRequest(item, (r) => ({ ...r, method })),
      });
    } else if (chosen) {
      editRequest(item, (r) => ({ ...r, method: chosen }));
    }
  }

  function onPaste(text: string): boolean {
    if (!looksLikeCurl(text)) return false;
    void act(() => Requests.pasteCurl(item, text)).then((result) => {
      if (!result) return;
      if (result.handled) pasted.current = result.previous ?? null;
      else urlView.current?.dispatch(urlView.current.state.replaceSelection(text));
    });
    return true;
  }

  return (
    <div className="request-line">
      <div className={`address${focused ? " focused" : ""}`}>
        <button type="button" className="method-button" aria-label={`Method: ${request.method}`} aria-haspopup="menu" title={`HTTP Method: ${request.method}`}
          onClick={(e) => void chooseMethod(e)}
          onKeyDown={(e) => (e.key === "ArrowDown" || e.key === "ArrowUp") && void chooseMethod(e)}>
          <span className="method" style={{ color: methodColor(request.method) }}>{request.method}</span>
          <Icon name="chevronDown" />
        </button>
        <span className="address-divider" aria-hidden="true" />
        <CodeField kind="line" className="url-field" value={url} label="Request URL" placeholder="Enter URL or paste a curl command"
          context={context} viewRef={urlView}
          onChange={(text) => {
            pasted.current = null;
            editURL(item, text);
          }}
          onSubmit={() => editor.canSend && void send(item)}
          onPaste={onPaste}
          onFocusChange={setFocused}
          onUndo={() => {
            const previous = pasted.current;
            if (!previous) return false;
            pasted.current = null;
            editRequest(item, () => previous);
            return true;
          }} />
      </div>
      {editor.running ? (
        <button type="button" className="button send-button cancel" onClick={() => void cancel(item)} title={`Cancel Request (${shortcut("Mod+.")})`}>
          <span className="spinner" aria-hidden="true" />
          Cancel
        </button>
      ) : (
        <button type="button" className="button primary send-button" onClick={() => void send(item)} disabled={!editor.canSend}
          title={editor.canSend ? `Send (${shortcut("Mod+Enter")})` : "Enter a URL to send"} aria-keyshortcuts={shortcut("Mod+Enter")}>
          Send
          <kbd aria-hidden="true">{shortcut("Mod+Enter")}</kbd>
        </button>
      )}
    </div>
  );
}

/** As internal/interchange.LooksLikeCurl: Go decides, this only keeps other pastes synchronous. */
function looksLikeCurl(text: string): boolean {
  const first = text.trim().split(/\s+/)[0] ?? "";
  const lower = first.toLowerCase();
  return lower === "curl" || lower === "curl.exe" || (first.startsWith("/") && first.endsWith("/curl"));
}

const contentTypes = [
  ["JSON", "application/json"],
  ["XML", "application/xml"],
  ["Text", "text/plain"],
  ["HTML", "text/html"],
] as const;

/**
 * Text bodies set aside by switching to None, per request, so switching back to Text restores them.
 * Only in memory: the file format stores None without text, and a None that is saved and reopened has no body.
 */
const setAside = new Map<string, Body>();

function BodyEditor({ id, request, context, onChange }: { id: string; request: HTTPRequest; context: TemplateContext; onChange: (body: Body) => void }) {
  const body = request.body;
  const isText = body.type === "text";
  const contentType = body.contentType ?? "";
  const text = body.text ?? "";
  const method = request.method.toUpperCase();
  const known = contentTypes.some(([, value]) => value === contentType);
  const json = contentType.toLowerCase().includes("json");
  const mixed = useMemo(() => mixesLineBreaks(text), [text]);
  const kept = !isText ? setAside.get(id) : undefined;

  function choose(type: Body["type"]) {
    if (type === body.type) return;
    if (type === "none") {
      if (text !== "" || contentType !== "application/json") setAside.set(id, body);
      onChange({ type: "none" });
    } else {
      setAside.delete(id);
      onChange(kept ?? { type: "text", text: "", contentType: "application/json" });
    }
  }

  return (
    <div className="body-editor">
      <div className="body-toolbar">
        <div className="segmented" role="radiogroup" aria-label="Body">
          {(["none", "text"] as const).map((type) => (
            <label key={type} className={body.type === type ? "on" : ""}>
              <input type="radio" name="body-type" value={type} checked={body.type === type}
                onChange={() => choose(type)} />
              {type === "none" ? "None" : "Text"}
            </label>
          ))}
        </div>
        {isText && (
          <>
            <select className="select" aria-label="Content type" value={known ? contentType : "custom"}
              onChange={(e) => e.target.value !== "custom" && onChange({ ...body, contentType: e.target.value })}>
              {contentTypes.map(([title, value]) => <option key={value} value={value}>{title}</option>)}
              <option value="custom">{known ? "Other…" : contentType || "Other…"}</option>
            </select>
            <input className="input mono content-type" aria-label="Content type header value" value={contentType} spellCheck={false} autoComplete="off"
              onChange={(e) => onChange({ ...body, contentType: e.target.value })} />
          </>
        )}
        {/* In this row rather than above the editor, so the editor doesn't jump when the first character is typed. */}
        {isText && text !== "" && (method === "GET" || method === "HEAD") && (
          <span className="inline-warning" role="status"><Icon name="warning" />A body is sent with {method}, which many servers and proxies ignore or reject.</span>
        )}
      </div>
      {isText ? (
        <>
          <CodeField kind="body" className="body-field" value={text} json={json} label="Request body" context={context} describedBy="body-help"
            onChange={(next) => onChange({ ...body, text: next })} />
          <p id="body-help" className="field-help">
            {mixed ? "This body mixes line break styles; editing it writes them all as LF. " : ""}
            Tab indents; press Escape, then Tab, to leave the editor.
          </p>
        </>
      ) : (
        <div className="empty-inline">
          <p>This request has no body.</p>
          <button type="button" className="link-button" onClick={() => choose("text")}>{kept ? "Restore the previous body" : "Add a JSON body"}</button>
        </div>
      )}
    </div>
  );
}
