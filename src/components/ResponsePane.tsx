import { useEffect, useRef, useState } from "react";
import { Requests, type BodyPreview, type EditorView as RequestView, type Header, type Item, type ResultView } from "../mygo";
import { cancel } from "../lib/commands";
import { shortcut } from "../lib/platform";
import { act, message } from "../lib/store";
import { announce } from "../lib/ui";
import { CodeField } from "./CodeField";
import { Icon } from "./Icon";
import { SectionTabs } from "./SectionTabs";

type Tab = "body" | "headers" | "timeline";

export function ResponsePane({ editor }: { editor: RequestView }) {
  const result = editor.result;
  const lastAnnounced = useRef<string | undefined>(result?.id);

  // Screen readers hear the outcome of each send once, wherever focus is.
  useEffect(() => {
    if (!result || result.id === lastAnnounced.current) return;
    lastAnnounced.current = result.id;
    announce(result.failure ? `Request failed: ${result.failure.title}` : `Response ${result.statusText ?? ""}`);
  }, [result]);

  return (
    <section className="response" aria-label="Response">
      <header className="response-header">
        <h2>Response</h2>
        {!result && !editor.running && <span className="hint">{shortcut("Mod+Enter")} to send</span>}
      </header>
      {editor.running && (
        <div className="sending" role="status">
          <span className="spinner" aria-hidden="true" />
          <span>Sending…</span>
          <button type="button" className="button small" onClick={() => void cancel(editor.item)}>Cancel</button>
        </div>
      )}
      {result ? (
        result.failure ? (
          <>
            <Failure result={result} />
            {editor.previous && <Detail item={editor.item} result={editor.previous} label={`Previous response, received ${editor.previous.startedAt}, not from the last send`} />}
          </>
        ) : (
          <Detail item={editor.item} result={result} label={editor.stale ? "The request was edited after this response was received." : undefined} />
        )
      ) : (
        !editor.running && (
          <div className="empty-state">
            <p className="empty-title">No response yet</p>
            <p className="secondary">Send a request to see its response here.</p>
          </div>
        )
      )}
    </section>
  );
}

const environmentLabel = (name?: string) => (name ? `Environment: ${name}` : "No Environment");

function Failure({ result }: { result: ResultView }) {
  const failure = result.failure!;
  const canceled = failure.category === "canceled";
  return (
    <div className={`failure${canceled ? " canceled" : ""}`} role={canceled ? "status" : "alert"}>
      <p className="failure-title"><Icon name={canceled ? "close" : "warning"} />{failure.title}</p>
      <p className="failure-message selectable">{failure.message}</p>
      <p className="failure-meta mono">{result.method} {result.url} · {environmentLabel(result.environment)} · {result.duration}</p>
    </div>
  );
}

function Detail({ item, result, label }: { item: Item; result: ResultView; label?: string }) {
  const [tab, setTab] = useState<Tab>("body");
  const [pretty, setPretty] = useState(true);
  const [wrap, setWrap] = useState(false);
  const [copy, setCopy] = useState<"idle" | "copied" | "failed">("idle");

  useEffect(() => setCopy("idle"), [result.id]);

  async function copyBody() {
    const ok = await act(() => Requests.copyResponse(item, result.id));
    setCopy(ok ? "copied" : "failed");
    if (ok) setTimeout(() => setCopy((c) => (c === "copied" ? "idle" : c)), 1500);
  }

  return (
    <div className="response-detail">
      <StatusLine result={result} />
      {(label || result.warnings.length > 0 || copy === "failed") && (
        <div className="response-notes">
          {label && <p className="note warning"><Icon name="clock" />{label}</p>}
          {result.warnings.map((warning) => <p key={warning} className="note"><Icon name="info" />{warning}</p>)}
          {copy === "failed" && <p className="note">The response could not be copied as UTF-8 text.</p>}
        </div>
      )}
      <SectionTabs label="Response section" value={tab} onChange={setTab} items={[
        { value: "body", title: "Body" },
        { value: "headers", title: "Headers", count: result.responseHeaders.length },
        { value: "timeline", title: "Timeline" },
      ]}>
        {tab === "body" && result.hasBody && (
          <>
            <div className="segmented small" role="radiogroup" aria-label="Format">
              {([true, false] as const).map((value) => (
                <label key={String(value)} className={pretty === value ? "on" : ""}>
                  <input type="radio" name={`format-${result.id}`} checked={pretty === value} onChange={() => setPretty(value)} />
                  {value ? "Pretty" : "Raw"}
                </label>
              ))}
            </div>
            <button type="button" className={`button quiet small${wrap ? " on" : ""}`} aria-pressed={wrap} onClick={() => setWrap(!wrap)} title="Wrap long lines">
              Wrap
            </button>
            <button type="button" className="button quiet small" onClick={() => void copyBody()} title="Copy the received body as UTF-8 text">
              <Icon name={copy === "copied" ? "check" : "copy"} />
              <span aria-live="polite">{copy === "copied" ? "Copied" : "Copy"}</span>
            </button>
          </>
        )}
      </SectionTabs>
      <div className="response-section" role="tabpanel" aria-label={tab}>
        {tab === "body" && <BodyView item={item} result={result} pretty={pretty} wrap={wrap} />}
        {tab === "headers" && <HeadersView key={result.id} result={result} />}
        {tab === "timeline" && <TimelineView result={result} />}
      </div>
    </div>
  );
}

/** The status as a soft badge, then the measurements. The color supplements the status text, never replaces it. */
function StatusLine({ result }: { result: ResultView }) {
  const status = result.status ?? 0;
  const tone = status < 300 ? "2xx" : status < 400 ? "3xx" : status < 500 ? "4xx" : "5xx";
  return (
    <p className="status-line">
      <span className={`status-badge s${tone}`}>{result.statusText}</span>
      <span title="Duration">{result.duration}</span>
      <span title="Decoded body size">{result.size}</span>
      {result.protocol && <span>{result.protocol}</span>}
      <span className="status-environment" title={environmentLabel(result.environment)}><Icon name="layers" />{result.environment ?? "No Environment"}</span>
    </p>
  );
}

function BodyView({ item, result, pretty, wrap }: { item: Item; result: ResultView; pretty: boolean; wrap: boolean }) {
  const [preview, setPreview] = useState<BodyPreview | null>(null);
  const [error, setError] = useState("");

  useEffect(() => {
    if (!result.hasBody) return;
    let current = true;
    Requests.responseBody(item, result.id, pretty).then(
      (body) => current && (setPreview(body), setError("")),
      (e) => current && setError(message(e)),
    );
    return () => {
      current = false;
    };
    // The body of a result never changes; only which result and how it is shown.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [result.id, pretty]);

  return (
    <div className="body-view">
      {result.truncated && <p className="note warning"><Icon name="warning" />{result.truncated}</p>}
      {!result.hasBody ? (
        <p className="secondary empty-body">Empty body.</p>
      ) : error ? (
        <p className="note warning">The body could not be shown: {error}</p>
      ) : (
        <>
          {preview?.note && <p className="note">{preview.note}</p>}
          {/* Kept while the next preview loads, so the view doesn't jump. */}
          <CodeField kind="viewer" className="response-body" value={preview?.text ?? ""} json={preview?.json} wrap={wrap} label="Response body" />
        </>
      )}
    </div>
  );
}

function HeadersView({ result }: { result: ResultView }) {
  return (
    <div className="headers-view">
      <HeaderTable title="Response headers" headers={result.responseHeaders} />
      <p className="caption">Shown as received. A server can return secret values; only the usual credential headers are masked.</p>
      <HeaderTable title="Request headers sent" headers={result.sentHeaders} />
      <p className="caption">{result.sentNote}</p>
    </div>
  );
}

/** Header values that usually carry credentials are masked until the user reveals that row. */
function HeaderTable({ title, headers }: { title: string; headers: Header[] }) {
  const [revealed, setRevealed] = useState<Set<number>>(new Set());
  const toggle = (index: number) => setRevealed((s) => {
    const next = new Set(s);
    if (next.has(index)) next.delete(index);
    else next.add(index);
    return next;
  });
  return (
    <div className="header-table">
      <h3>{title}</h3>
      {headers.length === 0 ? (
        <p className="secondary">None.</p>
      ) : (
        <table>
          <tbody>
            {headers.map((header, index) => {
              const hidden = header.sensitive && !revealed.has(index);
              return (
                <tr key={index}>
                  <th scope="row">{header.name}</th>
                  <td className={hidden ? "masked" : "selectable"}>
                    {hidden ? <span aria-label="Hidden value">••••••••</span> : header.value}
                  </td>
                  <td className="reveal">
                    {header.sensitive && (
                      <button type="button" className="icon-button" onClick={() => toggle(index)}
                        aria-label={`${hidden ? "Show" : "Hide"} ${header.name} value`} title={`${hidden ? "Show" : "Hide"} ${header.name} value`}>
                        <Icon name={hidden ? "eye" : "eyeOff"} />
                      </button>
                    )}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      )}
    </div>
  );
}

function TimelineView({ result }: { result: ResultView }) {
  return (
    <div className="timeline-view">
      <table>
        <tbody>
          {result.timeline.map((row, index) => (
            <tr key={index}>
              <th scope="row">{row.title}</th>
              <td className="selectable">{row.value || "—"}</td>
            </tr>
          ))}
        </tbody>
      </table>
      <p className="caption">“—” means the value was not measured.</p>
    </div>
  );
}
