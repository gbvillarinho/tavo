import { useEffect, useId, useRef, useState } from "react";
import type { TextPromptRequest } from "../lib/ui";
import { closeDialog } from "../lib/ui";

/**
 * An in-page dialog for what needs typing (native dialogs have no text field). A modal <dialog>: the page
 * behind it is inert, focus stays inside, Escape closes it, and focus returns where it was.
 */
export function Dialog({ title, onClose, children, className, footer, onSubmit }: {
  title: string;
  onClose?: () => void;
  children: React.ReactNode;
  footer: React.ReactNode;
  onSubmit?: () => void;
  className?: string;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  const titleID = useId();
  const close = onClose ?? closeDialog;

  useEffect(() => {
    const dialog = ref.current!;
    const previous = document.activeElement as HTMLElement | null;
    dialog.showModal();
    // showModal focuses the first control; a dialog can name another (React's autoFocus runs too early).
    dialog.querySelector<HTMLElement>("[data-autofocus]")?.focus();
    return () => {
      if (dialog.open) dialog.close();
      previous?.focus();
    };
  }, []);

  return (
    <dialog ref={ref} className={`dialog ${className ?? ""}`} aria-labelledby={titleID}
      onCancel={(e) => (e.preventDefault(), close())}>
      <form method="dialog" onSubmit={(e) => (e.preventDefault(), onSubmit?.())}>
        <h2 id={titleID} className="dialog-title">{title}</h2>
        <div className="dialog-body">{children}</div>
        <div className="dialog-footer">{footer}</div>
      </form>
    </dialog>
  );
}

/** Rename, New Folder, Custom Method: one field, its problem next to it once submitted. */
export function TextPrompt({ request }: { request: TextPromptRequest }) {
  const [text, setText] = useState(request.initial);
  const [problem, setProblem] = useState("");
  const [busy, setBusy] = useState(false);
  const id = useId();

  async function submit() {
    const value = text.trim();
    if (!value) return setProblem("Enter a name.");
    const found = (await request.validate?.(value)) ?? "";
    if (found) return setProblem(found);
    setBusy(true);
    try {
      await request.onSubmit(value);
      closeDialog();
    } finally {
      setBusy(false);
    }
  }

  return (
    <Dialog title={request.title} onSubmit={() => void submit()} footer={
      <>
        <button type="button" className="button" onClick={closeDialog}>Cancel</button>
        <button type="submit" className="button primary" disabled={busy}>{request.action}</button>
      </>
    }>
      <label className="field-label" htmlFor={id}>{request.label}</label>
      <input id={id} className="input" value={text} autoFocus spellCheck={false} autoComplete="off" aria-invalid={!!problem || undefined}
        aria-describedby={`${id}-note`}
        onFocus={(e) => e.target.select()}
        onChange={(e) => {
          setText(e.target.value);
          if (problem) setProblem("");
        }} />
      <p id={`${id}-note`} className={problem ? "field-problem" : "field-help"}>{problem || request.note || ""}</p>
    </Dialog>
  );
}
