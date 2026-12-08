import { Library, Requests, Session, System, Variables, type Question, type View } from "../mygo";
import { act, itemKey, windowID } from "./store";
import { credentialStore, thisComputer } from "./platform";

// Questions Go leaves in the view (an alert, a tab closing with changes, a save that needs a choice) are
// asked with the system's own dialog, once each: the view is read again while one is open.

const asking = new Set<string>();

async function ask(key: string, question: Partial<Question> & { message: string; buttons: string[] }, answer: (button: number) => Promise<unknown> | void) {
  if (asking.has(key)) return;
  asking.add(key);
  try {
    const button = await System.ask({ detail: "", destructive: [], cancel: question.buttons.length - 1, ...question });
    await answer(button);
  } finally {
    asking.delete(key);
  }
}

const quote = (name: string) => `“${name}”`;

export function askPending(view: View) {
  if (view.alert) {
    const message = view.alert;
    void ask(`alert:${message}`, { message: "Tavo", detail: message, buttons: ["OK"], cancel: 0 }, () => act(() => Session.dismissAlert()));
  }

  const closing = view.window.closing;
  if (closing) {
    void ask(`closing:${itemKey(closing)}`, {
      message: `Do you want to save the changes to ${quote(view.window.closingName ?? "")}?`,
      detail: "Your changes will be lost if you don't save them.",
      buttons: ["Save", "Don't Save", "Cancel"],
      destructive: [1],
      cancel: 2,
    }, (button) => act(() =>
      button === 0 ? Session.saveAndClose(windowID, closing) : button === 1 ? Session.discardAndClose(windowID, closing) : Session.cancelClose(windowID),
    ));
  }

  const prompt = view.collectionPrompt;
  if (prompt) {
    const detail = prompt.canRelink
      ? `${quote(prompt.existingName)} was at ${prompt.existingPath}, which can't be found. Use this folder for it to keep its secret values, local values and environment on ${thisComputer}, or open it as a separate copy that starts without them.`
      : `${quote(prompt.existingName)} is already open from ${prompt.existingPath}. This folder is a copy; it opens separately, without that copy's secret values and local values on ${thisComputer}.`;
    const buttons = prompt.canRelink ? ["Use This Folder", "Open as a Separate Copy", "Cancel"] : ["Open as a Separate Copy", "Cancel"];
    void ask(`collection:${prompt.path}`, { message: "This collection is already in Tavo.", detail, buttons }, async (button) => {
      const choice = buttons[button];
      await act(() => Session.dismissCollectionPrompt());
      if (choice === "Use This Folder") await act(() => Library.add(windowID, prompt.path, "relink"));
      if (choice === "Open as a Separate Copy") await act(() => Library.add(windowID, prompt.path, "separate"));
    });
  }

  const variable = view.variablePrompt;
  if (variable) {
    const key = `variable:${variable.kind}:${(variable.names ?? []).join(",")}`;
    if (variable.kind === "notice") {
      void ask(key, { message: variable.title ?? "Tavo", detail: variable.message ?? "", buttons: ["OK"], cancel: 0 }, () => act(() => Variables.answerPrompt("")));
    } else if (variable.kind === "sensitive") {
      const names = (variable.names ?? []).join(", ");
      const detail = `${names} look like credentials. ` + (variable.scope.kind === "global"
        ? `Global values are kept in Tavo's local settings file; the ${credentialStore} is safer.`
        : `Collection files are plain text and often shared through Git; the ${credentialStore} keeps them on ${thisComputer} only.`);
      void ask(key, { message: `Store these values in the ${credentialStore}?`, detail, buttons: [`Store in ${credentialStore}`, "Save as Plain Text", "Cancel"], destructive: [1] },
        (button) => act(() => Variables.answerPrompt(button === 0 ? "storeInKeychain" : button === 1 ? "plainText" : "")));
    } else if (variable.kind === "sensitiveOverride") {
      const name = variable.names?.[0] ?? "";
      void ask(key, {
        message: `Keep this value as plain text on ${thisComputer}?`,
        detail: `The local value of ${name} looks like a credential. Local values are kept in Tavo's settings file on ${thisComputer}, readable only by you but not encrypted. To keep it in the ${credentialStore}, make the variable secret instead.`,
        buttons: [`Save on ${thisComputer.replace(/^this/, "This")}`, "Cancel"],
        destructive: [0],
      }, (button) => act(() => Variables.answerPrompt(button === 0 ? "plainText" : "")));
    }
  }

  const editor = view.editor;
  if (!editor) return;
  const item = editor.item;

  if (editor.confirmingSendIn) {
    void ask(`send:${itemKey(item)}`, {
      message: `Send to ${quote(editor.confirmingSendIn)}?`,
      detail: "This environment asks for confirmation before each request is sent.",
      buttons: ["Send", "Cancel"],
      cancel: 1,
    }, (button) => act(() => (button === 0 ? Requests.send(item, true) : Requests.dismissSendConfirmation(item))));
  }

  const save = editor.savePrompt;
  if (save) {
    const key = `save:${itemKey(item)}:${save.kind}`;
    const pending = save.pending;
    if (save.kind === "sensitive") {
      void ask(key, {
        message: "Save values that look like credentials?",
        detail: `${(save.names ?? []).join(", ")} may contain credentials. Collection files are plain text and are often shared through Git. Store as Secrets keeps the values in the ${credentialStore} of ${thisComputer} and saves references to them instead.`,
        buttons: ["Store as Secrets", "Save Without Values", "Save Including Values", "Cancel"],
        destructive: [2],
      }, (button) => act(() => {
        if (button === 0) return Requests.storeCredentialsAsSecrets(windowID, item, pending);
        if (button === 1) return Requests.commit(item, pending, { sensitive: "remove" });
        if (button === 2) return Requests.commit(item, pending, { sensitive: "include" });
        return Requests.dismissSavePrompt(item);
      }));
    } else if (save.kind === "conflict") {
      const buttons = save.canReplace ? ["Save as Copy", "Replace", "Cancel"] : ["Save as Copy", "Cancel"];
      void ask(key, {
        message: "The file changed outside Tavo.",
        detail: (save.message ?? "") + (save.canReplace ? " Replace overwrites the version on disk with yours." : ""),
        buttons,
        destructive: save.canReplace ? [1] : [],
      }, (button) => act(() => {
        if (buttons[button] === "Save as Copy") return Requests.saveAsCopy(windowID, item, pending);
        if (buttons[button] === "Replace") return Requests.commit(item, pending, { replacing: true });
        return Requests.dismissSavePrompt(item);
      }));
    } else if (save.kind === "failed") {
      void ask(key, { message: "The request could not be saved.", detail: save.message ?? "", buttons: ["OK"], cancel: 0 }, () => act(() => Requests.dismissSavePrompt(item)));
    }
  }
}
