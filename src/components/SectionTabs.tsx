import { useRef } from "react";

export interface SectionTab<T extends string> {
  value: T;
  title: string;
  /** Shown after the title when above zero. */
  count?: number;
  /** For screen readers, what the count means when it isn't a number of rows. */
  countLabel?: string;
}

/** Text tabs with an underline under the selected one; arrows move between them. Trailing controls go in children. */
export function SectionTabs<T extends string>({ label, items, value, onChange, children }: {
  label: string;
  items: SectionTab<T>[];
  value: T;
  onChange: (value: T) => void;
  children?: React.ReactNode;
}) {
  const list = useRef<HTMLDivElement>(null);

  function onKeyDown(event: React.KeyboardEvent, index: number) {
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    let next = index;
    if (event.key === "ArrowRight") next = (index + 1) % items.length;
    else if (event.key === "ArrowLeft") next = (index - 1 + items.length) % items.length;
    else if (event.key === "Home") next = 0;
    else if (event.key === "End") next = items.length - 1;
    else return;
    event.preventDefault();
    onChange(items[next]!.value);
    list.current?.querySelectorAll<HTMLElement>("[role=tab]")[next]?.focus();
  }

  return (
    <div className="section-tabs">
      <div role="tablist" aria-label={label} ref={list}>
        {items.map((item, index) => {
          const selected = item.value === value;
          const count = item.count ?? 0;
          return (
            <button key={item.value} type="button" role="tab" aria-selected={selected} tabIndex={selected ? 0 : -1}
              className={selected ? "selected" : ""} onClick={() => onChange(item.value)} onKeyDown={(e) => onKeyDown(e, index)}>
              {item.title}
              {count > 0 && (item.countLabel
                ? <span className="tab-count dot" aria-label={item.countLabel} role="img" />
                : <span className="tab-count">{count}</span>)}
            </button>
          );
        })}
      </div>
      {children && <div className="section-tabs-tools">{children}</div>}
    </div>
  );
}
