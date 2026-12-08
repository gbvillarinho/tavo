import { useRef, useState } from "react";

const minTop = 220;
const minBottom = 160;

/** The editor above the response, with a divider that drags or moves with the arrow keys. */
export function Split({ top, bottom }: { top: React.ReactNode; bottom: React.ReactNode }) {
  const [fraction, setFraction] = useState(0.45);
  const box = useRef<HTMLDivElement>(null);

  const clamp = (value: number) => {
    const height = box.current?.clientHeight ?? 0;
    if (height <= minTop + minBottom) return fraction;
    return Math.min(Math.max(value, minTop / height), (height - minBottom) / height);
  };

  function onPointerDown(event: React.PointerEvent) {
    event.preventDefault();
    const target = event.currentTarget as HTMLElement;
    target.setPointerCapture(event.pointerId);
    const rect = box.current!.getBoundingClientRect();
    const move = (e: PointerEvent) => setFraction(clamp((e.clientY - rect.top) / rect.height));
    const up = () => {
      target.removeEventListener("pointermove", move);
      target.removeEventListener("pointerup", up);
    };
    target.addEventListener("pointermove", move);
    target.addEventListener("pointerup", up);
  }

  function onKeyDown(event: React.KeyboardEvent) {
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const step = event.key === "ArrowUp" ? -0.05 : event.key === "ArrowDown" ? 0.05 : 0;
    if (!step) return;
    event.preventDefault();
    setFraction((f) => clamp(f + step));
  }

  return (
    <div className="split" ref={box} style={{ gridTemplateRows: `minmax(${minTop}px, ${fraction}fr) auto minmax(${minBottom}px, ${1 - fraction}fr)` }}>
      <div className="split-top">{top}</div>
      <div className="split-divider" role="separator" aria-orientation="horizontal" aria-label="Response divider" tabIndex={0}
        aria-valuenow={Math.round(fraction * 100)} aria-valuemin={0} aria-valuemax={100}
        onPointerDown={onPointerDown} onKeyDown={onKeyDown} onDoubleClick={() => setFraction(0.45)} />
      <div className="split-bottom">{bottom}</div>
    </div>
  );
}
