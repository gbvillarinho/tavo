import { useRef } from "react";
import { Session, System, type TabView } from "../mygo";
import { closeTab, newRequest } from "../lib/commands";
import { methodColor } from "../lib/methods";
import { shortcut } from "../lib/platform";
import { act, itemKey, sameItem, useStore, windowID } from "../lib/store";
import { Icon } from "./Icon";

const noTabs: TabView[] = [];

/**
 * The window's open requests. An italic title marks the preview tab, which the next request opened from
 * the sidebar replaces until it is edited or double-clicked. The edited dot and the close button share
 * one slot: the dot marks unsaved changes and turns into the close button on hover or focus.
 */
export function TabBar({ children }: { children?: React.ReactNode }) {
  const tabs = useStore((s) => s.view?.window.tabs) ?? noTabs;
  const selection = useStore((s) => s.view?.window.selection);
  const list = useRef<HTMLDivElement>(null);

  function onKeyDown(event: React.KeyboardEvent, index: number) {
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    let next = index;
    if (event.key === "ArrowRight") next = (index + 1) % tabs.length;
    else if (event.key === "ArrowLeft") next = (index - 1 + tabs.length) % tabs.length;
    else if (event.key === "Home") next = 0;
    else if (event.key === "End") next = tabs.length - 1;
    else if (event.key === "Delete") {
      event.preventDefault();
      void closeTab(tabs[index]!.item);
      return;
    } else return;
    event.preventDefault();
    const tab = tabs[next]!;
    void act(() => Session.open(windowID, tab.item, tab.preview));
    list.current?.querySelectorAll<HTMLElement>("[role=tab]")[next]?.focus();
  }

  return (
    <div className="tab-bar">
      <div className="tabs" role="tablist" aria-label="Open requests" ref={list}>
        {tabs.map((tab, index) => (
          <Tab key={itemKey(tab.item)} tab={tab} selected={sameItem(tab.item, selection)} onKeyDown={(e) => onKeyDown(e, index)} />
        ))}
        <button type="button" className="icon-button tab-new" aria-label="New Tab" title={`New Tab (${shortcut("Mod+T")})`} onClick={() => void newRequest()}>
          <Icon name="plus" />
        </button>
      </div>
      {children}
    </div>
  );
}

function Tab({ tab, selected, onKeyDown }: { tab: TabView; selected: boolean; onKeyDown: (e: React.KeyboardEvent) => void }) {
  async function menu(event: React.MouseEvent) {
    event.preventDefault();
    const entries = [
      ...(tab.preview ? [{ id: "pin", label: "Keep Open" }] : []),
      { id: "close", label: "Close Tab" },
      { id: "others", label: "Close Other Tabs" },
    ];
    const chosen = await act(() => System.contextMenu(entries));
    if (chosen === "pin") await act(() => Session.pin(windowID, tab.item));
    if (chosen === "close") await closeTab(tab.item);
    if (chosen === "others") await act(() => Session.closeOthers(windowID, tab.item));
  }

  const label = tab.name + (tab.edited ? ", edited" : "") + (tab.preview ? ", preview" : "");
  return (
    <div className={`tab${selected ? " selected" : ""}${tab.edited ? " edited" : ""}`} onContextMenu={(e) => void menu(e)}
      onAuxClick={(e) => e.button === 1 && void closeTab(tab.item)}>
      <button type="button" role="tab" aria-selected={selected} aria-label={label} tabIndex={selected ? 0 : -1} className="tab-title"
        title={tab.name}
        onClick={() => void act(() => Session.open(windowID, tab.item, tab.preview))}
        onDoubleClick={() => void act(() => Session.pin(windowID, tab.item))}
        onKeyDown={onKeyDown}>
        <span className="method" style={{ color: methodColor(tab.method) }}>{tab.method}</span>
        <span className={`tab-name${tab.preview ? " preview" : ""}`}>{tab.name}</span>
      </button>
      <span className="tab-slot">
        {tab.edited && <span className="edited-dot" aria-hidden="true" />}
        <button type="button" className="tab-close" aria-label={`Close ${tab.name}`} title={`Close Tab (${shortcut("Mod+W")})`} tabIndex={-1}
          onClick={() => void closeTab(tab.item)}>
          <Icon name="close" />
        </button>
      </span>
    </div>
  );
}
