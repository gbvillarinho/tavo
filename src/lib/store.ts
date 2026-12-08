import { isCallError, isMyGo } from "mygo-runtime";
import { create } from "zustand";
import { Requests, Session, events, type HTTPRequest, type Item, type View } from "../mygo";
import { displayURL, withDisplayURL } from "./url";

// Go owns every request, collection and variable (internal/workspace); this page draws Session.View and
// sends edits. Calls run in the order they were made (each Go call runs on its own goroutine, so two
// edits sent at once could land out of order), and the request being typed in is kept here until Go has
// every edit, so a view read meanwhile never rewinds the field under the cursor.

/** Go's zero ID: what an ID field holds when it names nothing (a collection export's scope id). */
export const zeroID = "00000000-0000-0000-0000-000000000000";

export const windowID = new URLSearchParams(location.search).get("window") ?? "";

/** The selected request as typed, ahead of Go. */
interface Local {
  key: string;
  request: HTTPRequest;
  url: string;
}

interface State {
  view: View | null;
  local: Local | null;
  /** Go calls not yet answered; Send shows them as busy only for what it owns. */
  busy: number;
}

export const useStore = create<State>(() => ({ view: null, local: null, busy: 0 }));

export const itemKey = (item: Item) => `${item.collection ?? ""}/${item.request}`;
export const sameItem = (a?: Item | null, b?: Item | null) => !!a && !!b && itemKey(a) === itemKey(b);

export function message(error: unknown): string {
  if (isCallError(error)) return error.message;
  return error instanceof Error ? error.message : String(error);
}

let chain: Promise<unknown> = Promise.resolve();
let started = 0;
let finished = 0;

/** Runs a Go call after the ones before it. Errors reject; see `act` for calls whose error is just shown. */
export function call<T>(work: () => Promise<T>): Promise<T> {
  started++;
  useStore.setState((s) => ({ busy: s.busy + 1 }));
  const result = chain.then(work);
  chain = result
    .catch(() => {})
    .finally(() => {
      finished++;
      useStore.setState((s) => ({ busy: s.busy - 1 }));
      if (finished === started) void refresh();
    });
  return result;
}

/** A call whose failure is shown in the window's alert. */
export function act<T>(work: () => Promise<T>): Promise<T | undefined> {
  return call(work).catch((error) => {
    void Session.alert(message(error));
    return undefined;
  });
}

let fetching: Promise<void> | null = null;
let again = false;

/** Reads the view; while a read is running, asks for one more and waits for it. */
export function refresh(): Promise<void> {
  if (!isMyGo() || !windowID) return Promise.resolve();
  if (fetching) {
    again = true;
    return fetching;
  }
  fetching = (async () => {
    try {
      do {
        again = false;
        const settled = finished === started;
        const before = started;
        const view = await Session.view(windowID);
        // Only a view read after every edit was answered replaces what is being typed.
        const current = settled && started === before;
        useStore.setState((s) => ({ view, local: current ? null : s.local }));
      } while (again);
    } catch (error) {
      console.error("Reading the window's view failed:", message(error));
    } finally {
      fetching = null;
    }
  })();
  return fetching;
}

/** Reads the view now and whenever Go says it changed; returns how to stop. */
export function start(): () => void {
  const stop = events.stateChanged.on(() => void refresh());
  void refresh();
  return stop;
}

/** The selected request as the editor shows it: what was typed, or Go's. */
export function useEditorRequest(): { request: HTTPRequest; url: string } | null {
  const editor = useStore((s) => s.view?.editor);
  const local = useStore((s) => s.local);
  if (!editor) return null;
  if (local && local.key === itemKey(editor.item)) return local;
  return { request: editor.document.http, url: editor.url };
}

function current(item: Item): Local | null {
  const s = useStore.getState();
  const editor = s.view?.editor;
  if (s.local && s.local.key === itemKey(item)) return s.local;
  if (editor && sameItem(editor.item, item)) return { key: itemKey(item), request: editor.document.http, url: editor.url };
  return null;
}

/** Replaces the request (rows, method, body) with what the user typed. */
export function editRequest(item: Item, change: (request: HTTPRequest) => HTTPRequest) {
  const before = current(item);
  if (!before) return;
  const request = change(before.request);
  // The URL field follows the rows it shows, unless it is the field being typed in.
  const url = request.query === before.request.query && request.url === before.request.url ? before.url : displayURL(request);
  useStore.setState({ local: { key: itemKey(item), request, url } });
  void act(() => Requests.edit(item, request));
}

/** Text typed in the URL field: kept as typed, and parsed into the URL and its rows. */
export function editURL(item: Item, text: string) {
  const before = current(item);
  if (!before) return;
  useStore.setState({ local: { key: itemKey(item), request: withDisplayURL(before.request, text), url: text } });
  void act(() => Requests.setURL(item, text));
}
