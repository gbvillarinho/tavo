import { useState } from "react";
import type { KeyValue } from "../mygo";
import type { TemplateContext } from "../lib/editor/template";
import { CodeField } from "./CodeField";
import { Icon } from "./Icon";

/**
 * Ordered, editable name/value rows; duplicates and disabled rows are kept. A blank row always follows the
 * last one: typing in it makes it a real row and a new blank row appears below, so adding needs no button
 * and the empty state is the table itself. Rows move with Alt+Up/Down in a row, or by dragging the grip.
 */
export function KeyValueTable({ rows, onChange, kind, context }: {
  rows: KeyValue[];
  onChange: (rows: KeyValue[]) => void;
  /** "Parameter" or "Header", for the accessible names. */
  kind: string;
  context: TemplateContext;
}) {
  const [dragging, setDragging] = useState<number | null>(null);
  const [over, setOver] = useState<number | null>(null);
  const shown = [...rows, { name: "", value: "", enabled: true }];
  const lower = kind.toLowerCase();

  const update = (index: number, row: KeyValue) => {
    const next = [...rows];
    if (index === rows.length) next.push(row);
    else next[index] = row;
    onChange(next);
  };

  const move = (from: number, to: number) => {
    if (to < 0 || to >= rows.length || from === to) return;
    const next = [...rows];
    const [row] = next.splice(from, 1);
    next.splice(to, 0, row!);
    onChange(next);
  };

  return (
    <div className="kv-table" role="table" aria-label={`${kind}s`}>
      {rows.length > 0 && (
        // Column titles only once there are rows; the blank row's placeholders name the columns before that.
        <div className="kv-head" role="row">
          <span role="columnheader" className="kv-toggle"><span className="visually-hidden">Send</span></span>
          <span role="columnheader">Key</span>
          <span role="columnheader">Value</span>
          <span role="columnheader" className="kv-actions"><span className="visually-hidden">Actions</span></span>
        </div>
      )}
      {shown.map((row, index) => {
        const blank = index === rows.length;
        const name = row.name || lower;
        return (
          <div key={index} role="row"
            className={`kv-row${row.enabled ? "" : " disabled"}${blank ? " blank" : ""}${over === index && dragging !== null ? " drop-before" : ""}`}
            onKeyDown={(e) => {
              if (blank || !e.altKey || (e.key !== "ArrowUp" && e.key !== "ArrowDown")) return;
              e.preventDefault();
              move(index, index + (e.key === "ArrowUp" ? -1 : 1));
            }}
            onDragOver={(e) => {
              if (dragging === null) return;
              e.preventDefault();
              setOver(index);
            }}
            onDrop={(e) => {
              e.preventDefault();
              if (dragging !== null) move(dragging, index > dragging ? index - 1 : index);
              setDragging(null);
              setOver(null);
            }}>
            <span role="cell" className="kv-toggle">
              <input type="checkbox" checked={blank ? false : row.enabled} disabled={blank} aria-hidden={blank || undefined} tabIndex={blank ? -1 : 0}
                aria-label={`Send ${name}`} onChange={(e) => update(index, { ...row, enabled: e.target.checked })} />
            </span>
            <span role="cell" className="kv-cell">
              <CodeField kind="line" value={row.name} label={blank ? `New ${lower} name` : `${kind} name`} placeholder="Key" context={context}
                onChange={(text) => update(index, { ...row, name: text })} />
            </span>
            <span role="cell" className="kv-cell">
              <CodeField kind="line" value={row.value} label={blank ? `New ${lower} value` : `${kind} value`} placeholder="Value" context={context}
                onChange={(text) => update(index, { ...row, value: text })} />
            </span>
            <span role="cell" className="kv-actions">
              {!blank && (
                <>
                  <span className="kv-grip" draggable aria-hidden="true" title="Drag to reorder (or Alt+Up/Down)"
                    onDragStart={(e) => {
                      e.dataTransfer.effectAllowed = "move";
                      e.dataTransfer.setData("text/plain", "");
                      setDragging(index);
                    }}
                    onDragEnd={() => (setDragging(null), setOver(null))}>
                    <Icon name="more" />
                  </span>
                  <button type="button" className="icon-button kv-remove" aria-label={`Remove ${name}`} title={`Remove ${lower}`}
                    onClick={() => onChange(rows.filter((_, i) => i !== index))}>
                    <Icon name="close" />
                  </button>
                </>
              )}
            </span>
          </div>
        );
      })}
    </div>
  );
}
