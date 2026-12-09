// One small icon set, drawn on a 16 px grid with a 1.5 px stroke, so every icon has the same weight.
// Icons sit beside text or carry an accessible name on their button; they are never announced themselves.

const paths = {
  plus: "M8 3.5v9M3.5 8h9",
  close: "M4.5 4.5l7 7M11.5 4.5l-7 7",
  chevronDown: "M4.5 6.5L8 10l3.5-3.5",
  chevronRight: "M6.5 4.5L10 8l-3.5 3.5",
  folder: "M2.5 4.5a1 1 0 0 1 1-1h3l1.5 1.5h4.5a1 1 0 0 1 1 1v6a1 1 0 0 1-1 1h-9a1 1 0 0 1-1-1z",
  code: "M5.5 5L2.5 8l3 3M10.5 5l3 3-3 3M9 3.5l-2 9",
  eye: "M1.75 8S4 3.75 8 3.75 14.25 8 14.25 8 12 12.25 8 12.25 1.75 8 1.75 8zM8 9.75a1.75 1.75 0 1 0 0-3.5 1.75 1.75 0 0 0 0 3.5z",
  eyeOff: "M2.5 2.5l11 11M6.6 4a6.6 6.6 0 0 1 1.4-.25C12 3.75 14.25 8 14.25 8a10 10 0 0 1-1.7 2.2M10.3 11.8A5.9 5.9 0 0 1 8 12.25C4 12.25 1.75 8 1.75 8A10.3 10.3 0 0 1 4.2 5",
  copy: "M5.5 5.5V3.25c0-.4.35-.75.75-.75h6.5c.4 0 .75.35.75.75v6.5c0 .4-.35.75-.75.75H10.5M3.25 5.5h6.5c.4 0 .75.35.75.75v6.5c0 .4-.35.75-.75.75h-6.5a.75.75 0 0 1-.75-.75v-6.5c0-.4.35-.75.75-.75z",
  check: "M3.5 8.5l3 3 6-7",
  warning: "M8 2.5l6 10.5H2zM8 6.5v3M8 11.25v.01",
  lock: "M4.5 7.5h7v5.5h-7zM5.75 7.5V5.5a2.25 2.25 0 0 1 4.5 0v2",
  braces: "M5.5 2.5c-1.5 0-2 .75-2 2v1.25c0 1-.5 1.75-1.5 2.25 1 .5 1.5 1.25 1.5 2.25v1.25c0 1.25.5 2 2 2M10.5 2.5c1.5 0 2 .75 2 2v1.25c0 1 .5 1.75 1.5 2.25-1 .5-1.5 1.25-1.5 2.25v1.25c0 1.25-.5 2-2 2",
  layers: "M8 2.5l5.5 3L8 8.5l-5.5-3zM2.5 8L8 11l5.5-3M2.5 10.5L8 13.5l5.5-3",
  more: "M3.75 8h.01M8 8h.01M12.25 8h.01",
  clock: "M8 13.5a5.5 5.5 0 1 0 0-11 5.5 5.5 0 0 0 0 11zM8 5v3l2 1.25",
  info: "M8 13.5a5.5 5.5 0 1 0 0-11 5.5 5.5 0 0 0 0 11zM8 7.5V11M8 5.25v.01",
  key: "M10 9.5a3.5 3.5 0 1 0-3.4-2.7L2.5 10.9V13h2.25v-1.25H6V10.5h1.3l.8-.8A3.5 3.5 0 0 0 10 9.5zM10.75 5.75v.01",
  sync: "M13 6.5A5 5 0 0 0 3.6 5M3 9.5A5 5 0 0 0 12.4 11M3.5 2.5V5H6M12.5 13.5V11H10",
  trash: "M3 4.5h10M6.5 4.5V3h3v1.5M4.5 4.5l.5 8.5h6l.5-8.5",
  sidebar: "M3.5 2.75h9c.41 0 .75.34.75.75v9c0 .41-.34.75-.75.75h-9a.75.75 0 0 1-.75-.75v-9c0-.41.34-.75.75-.75zM6.25 2.75v10.5",
} as const;

export type IconName = keyof typeof paths;

export function Icon({ name, className }: { name: IconName; className?: string }) {
  return (
    <svg className={`icon ${className ?? ""}`} viewBox="0 0 16 16" width="16" height="16" aria-hidden="true" focusable="false">
      <path d={paths[name]} fill="none" stroke="currentColor" strokeWidth="1.5" strokeLinecap="round" strokeLinejoin="round" />
    </svg>
  );
}

/** The owner's "Round trip" mark (docs/design/brand): a request leaving and coming back. */
export function Logo({ size = 40 }: { size?: number }) {
  return (
    <svg className="logo" viewBox="0 0 100 100" width={size} height={size} aria-hidden="true" focusable="false">
      <path d="M42 24H62A26 26 0 0 1 62 76H30A8 8 0 0 1 30 60H62A10 10 0 0 0 62 40H42A8 8 0 0 1 42 24Z" fill="var(--logo-ink)" />
      <circle cx="17" cy="32" r="9" fill="var(--logo-dot)" />
    </svg>
  );
}
