import { extract, type JSON } from "@antithesishq/bombadil";
import { actions } from "@antithesishq/bombadil/external";
import {
  activeWindow, available, label, loadError, nodeTexts, openInbox, press, tree, type MacAppState,
} from "./meatbox-mac.ts";
export {
  staysRunning, staysResponsive, noCrashes, noHangs, noUnexpectedSystemAlerts, noFatalLogs,
} from "./meatbox-mac.ts";

export const noRawInboxLoadError = loadError(/couldn['’]t load inbox|serverUpdateRequired/i);

const recovery = "Update your Meatbox server, then try again. " +
  "If it’s already current, check the server address.";
let pending = false;
let retried = false;
const banner = extract((raw: JSON) => {
  const state = raw as MacAppState;
  const { root, modal } = activeWindow(state);
  const nodes = root ? tree(root).filter((n) => n.onScreen === true) : [];
  const texts = nodes.flatMap(nodeTexts);
  const ready = !modal &&
    texts.some((t) => /^Server update required(?: · Last synced .+)?$/.test(t)) &&
    texts.includes(recovery);
  const retry = nodes.find((n) => available(n) && n.enabled === true &&
    n.role === "AXButton" && label(n) === "Try Again");
  const path = ready ? retry?.path ?? "" : "";
  retried ||= pending && !state.actionError;
  const attempt = !!path && !retried;
  pending = attempt;
  return { path, attempt, open: modal || ready ? [] : openInbox(state, nodes) };
}).named("banner");

export const recoveryActions = actions(() => {
  const { attempt, path, open } = banner.current;
  if (attempt) return [press(path)];
  return open.length ? open : [{ Wait: {} }];
});
