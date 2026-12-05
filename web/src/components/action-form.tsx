"use client";

import { useActionState, type ReactNode } from "react";

export type ActionState = { ok?: string; error?: string; secret?: string; list?: string[] } | null;
export type FormAction = (prev: ActionState, formData: FormData) => Promise<ActionState>;

/** A form posting to a Server Action, showing pending state and the result. */
export function ActionForm({
  action,
  submit,
  pendingText = "Working…",
  variant,
  children,
  confirmText,
}: {
  action: FormAction;
  submit: string;
  pendingText?: string;
  variant?: "secondary" | "danger";
  children?: ReactNode;
  confirmText?: string;
}) {
  const [state, formAction, pending] = useActionState(action, null);
  return (
    <form
      action={formAction}
      onSubmit={(e) => {
        if (confirmText && !window.confirm(confirmText)) e.preventDefault();
      }}
    >
      {children}
      <div className="actions">
        <button type="submit" className={variant} disabled={pending}>
          {pending ? pendingText : submit}
        </button>
        {state?.ok && <span className="ok">{state.ok}</span>}
        {state?.error && <span className="bad">{state.error}</span>}
      </div>
      {state?.secret && (
        <div>
          <p className="muted">Copy it now. It is not shown again.</p>
          <div className="token">{state.secret}</div>
          <div className="actions">
            <button type="button" className="secondary" onClick={() => navigator.clipboard?.writeText(state.secret!)}>
              Copy
            </button>
          </div>
        </div>
      )}
      {state?.list && (
        <details>
          <summary className="muted">{state.list.length} models</summary>
          <pre>{state.list.join("\n")}</pre>
        </details>
      )}
    </form>
  );
}
