import { always, eventually, extract, next, now, type JSON } from "@antithesishq/bombadil";
import { actions } from "@antithesishq/bombadil/external";
import {
  activeWindow, available, label, loadError, nodeTexts, openInbox, press, tree, type MacAppState,
} from "./meatbox-mac.ts";
export {
  noActionErrors, noTreeTruncation, staysRunning, staysResponsive, noCrashes, noHangs,
  noUnexpectedSystemAlerts, noFatalLogs,
} from "./meatbox-mac.ts";

export const noRawInboxLoadError = loadError(/couldn['’]t load inbox|serverUpdateRequired/i);

const recovery = "Update your Meatbox server, then try again. " +
  "If it’s already current, check the server address.";
let attempted = false;
const controls = extract((raw: JSON) => {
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
  const attempt = !!path && !attempted;
  attempted ||= attempt;
  const responsive = state.running === true && state.responsive === true;
  return {
    path, attempt, ready, canRetry: !!path, responsive,
    open: modal || ready || attempted ? [] : openInbox(state, nodes),
  };
}).named("retryControls").setStateKeyBehavior("excluded");
const banner = controls.map(({ attempt, ready, canRetry, responsive }) => ({
  attempt, ready, canRetry, responsive,
})).named("banner");

export const retryKeepsBanner = always(now(() => banner.current.attempt).implies(
  next(eventually(() => banner.current.ready && banner.current.canRetry &&
    banner.current.responsive).within(5, "seconds")),
));

export const recoveryActions = actions(() => {
  const { attempt, path, open } = controls.current;
  if (attempt) return [press(path)];
  return open.length ? open : [{ Wait: {} }];
});
