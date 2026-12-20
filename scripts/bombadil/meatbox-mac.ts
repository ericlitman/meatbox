import { always, extract, next, now, type JSON } from "@antithesishq/bombadil";
import type { ActionTemplate } from "@antithesishq/bombadil/external";

type AxFrame = {
  x: number;
  y: number;
  width: number;
  height: number;
};

export type AxNode = {
  path?: string | null;
  role?: string | null;
  subrole?: string | null;
  title?: string | null;
  value?: unknown;
  identifier?: string | null;
  description?: string | null;
  help?: string | null;
  placeholder?: string | null;
  enabled?: boolean | null;
  focused?: boolean | null;
  selected?: boolean | null;
  checked?: boolean | null;
  onScreen?: boolean | null;
  frame?: AxFrame | null;
  minimized?: boolean | null;
  main?: boolean | null;
  modal?: boolean | null;
  children?: AxNode[] | null;
};

type LogError = {
  source?: string | null;
  level?: string | null;
  subsystem?: string | null;
  category?: string | null;
  message?: string | null;
};

type ForegroundApp = {
  name?: string | null;
  bundleId?: string | null;
  pid?: number | null;
  isTarget?: boolean | null;
};

type HangEvent = {
  source?: string | null;
  durationMs?: number | null;
  recovered?: boolean | null;
};

export type MacAppState = {
  truncated?: boolean | null;
  depthTruncated?: boolean | null;
  actionError?: string | null;
  alert?: {
    source?: string;
    title?: string | null;
    message?: string | null;
    buttons?: unknown[];
  } | null;
  running?: boolean | null;
  responsive?: boolean | null;
  windows?: AxNode[] | null;
  crashes?: unknown[] | null;
  hangs?: HangEvent[] | null;
  logErrors?: LogError[] | null;
  foregroundApp?: ForegroundApp | null;
  systemAlerts?: unknown[] | null;
};

const FATAL_LOG_PATTERN =
  /(?:Fatal error:|Precondition failed:|Assertion failed:|EXC_BAD_ACCESS|EXC_CRASH|SIGABRT|SIGSEGV|SIGTRAP|SIGBUS)/i;

const UNIVERSAL_ACCESS_WARN_BUNDLE_ID = "com.apple.accessibility.universalaccessauthwarn";

function asMacState(raw: JSON): MacAppState {
  return raw as unknown as MacAppState;
}

export function visibleWindows(state: MacAppState): AxNode[] {
  return (state.windows ?? []).filter((win) => win.minimized !== true);
}

export function nodeTexts(node: AxNode): string[] {
  const fields: string[] = [];
  const labels = [node.title, node.description, node.help, node.placeholder, node.identifier];
  for (const candidate of labels) {
    if (typeof candidate === "string" && candidate.trim().length > 0) {
      fields.push(candidate.trim());
    }
  }
  if (typeof node.value === "string" && node.value.trim().length > 0) {
    fields.push(node.value.trim());
  }
  return fields;
}

function isFatalLogEntry(entry: LogError): boolean {
  if (entry.level === "fatal") {
    return true;
  }
  if (entry.source === "os_log" && entry.level === "fault") {
    return true;
  }
  return typeof entry.message === "string" && FATAL_LOG_PATTERN.test(entry.message);
}

function isStartupExtrasProbeArtifact(
  hang: HangEvent,
  running: boolean,
  responsive: boolean,
): boolean {
  return (
    running === true &&
    responsive === true &&
    hang.source === "ax_attr_AXExtrasMenuBar" &&
    hang.recovered === false &&
    typeof hang.durationMs === "number" &&
    Number.isInteger(hang.durationMs) &&
    hang.durationMs >= 0 &&
    hang.durationMs < 500
  );
}

const isRunning = extract((raw: JSON) => asMacState(raw).running === true);
const isResponsive = extract((raw: JSON) => asMacState(raw).responsive === true);
const crashCount = extract((raw: JSON) => (asMacState(raw).crashes ?? []).length);
const hangCount = extract((raw: JSON) => (asMacState(raw).hangs ?? []).length);
const initialHangCount = extract((raw: JSON) => {
  const state = asMacState(raw);
  const running = state.running === true;
  const responsive = state.responsive === true;
  return (state.hangs ?? []).filter(
    (hang) => !isStartupExtrasProbeArtifact(hang, running, responsive),
  ).length;
});
const hasUnexpectedSystemAlert = extract((raw: JSON) => {
  const state = asMacState(raw);
  const alerts = state.systemAlerts ?? [];
  const bundleId = (state.foregroundApp?.bundleId ?? "").toLowerCase();
  return alerts.length > 0 || bundleId === UNIVERSAL_ACCESS_WARN_BUNDLE_ID;
});
const hasFatalLog = extract((raw: JSON) =>
  (asMacState(raw).logErrors ?? []).some((entry) => isFatalLogEntry(entry)),
);
const actionError = extract((raw: JSON) => asMacState(raw).actionError ?? null);
const isTruncated = extract((raw: JSON) => {
  const state = asMacState(raw);
  return !!(state.truncated || state.depthTruncated);
});
export const noActionErrors = always(() => actionError.current === null);
export const noTreeTruncation = always(() => !isTruncated.current);
export const staysRunning = always(() => isRunning.current);
export const staysResponsive = always(() => isResponsive.current);
export const noCrashes = always(() => crashCount.current === 0);
export const noHangs = now(() => initialHangCount.current === 0).and(
  next(always(() => hangCount.current === 0)),
);
export const noUnexpectedSystemAlerts = always(() => !hasUnexpectedSystemAlert.current);
export const noFatalLogs = always(() => !hasFatalLog.current);

export function loadError(pattern: RegExp) {
  const error = extract((raw: JSON) =>
    visibleWindows(asMacState(raw)).flatMap(tree).some((n) =>
      nodeTexts(n).some((t) => pattern.test(t))),
  );
  return always(() => !error.current);
}

export function tree(node: AxNode): AxNode[] {
  return [node, ...(node.children ?? []).flatMap(tree)];
}

function sameFrame(a?: AxFrame | null, b?: AxFrame | null) {
  return !!a && !!b && a.x === b.x && a.y === b.y && a.width === b.width && a.height === b.height;
}

export function activeWindow(state: MacAppState) {
  const windows = visibleWindows(state).filter((w) => w.onScreen !== false);
  const rawSheets = windows.flatMap(tree).filter((n) =>
    n.onScreen !== false && (n.role === "AXSheet" || n.modal || n.subrole === "AXDialog"),
  );
  const topSheets = windows.filter((w) => w.role === "AXSheet");
  const sheets = rawSheets.filter((n) =>
    topSheets.includes(n) || n.role !== "AXSheet" ||
      !topSheets.some((top) => sameFrame(top.frame, n.frame)),
  );
  const blocking = !!state.alert && !["app_dialog", "app_sheet"].includes(state.alert.source ?? "");
  if (sheets.length || blocking || state.systemAlerts?.length) {
    const root = sheets.length === 1 && !blocking && !state.systemAlerts?.length ? sheets[0] : null;
    return { modal: true, root };
  }
  const focused = windows.filter((w) => w.focused);
  const main = windows.filter((w) => w.main);
  const candidates = focused.length ? focused : main.length ? main :
    windows.filter((w) => w.children?.length || w.title || w.role === "AXMenu");
  const menus = windows.filter((w) => w.role === "AXMenu");
  const active = menus.length ? menus : candidates;
  return { modal: false, root: active.length === 1 ? active[0] : null };
}

export function label(node: AxNode): string {
  return (node.title || node.description || "").trim();
}

export function available(node: AxNode) {
  return !!node.path && node.enabled !== false && node.onScreen !== false;
}

export function matches(node: AxNode, text: string) {
  return [node.title, node.description].some((s) => s === text || s?.startsWith(text + ", "));
}

export const scroll = (path: string, deltaY: number) => ({ Scroll: { path, deltaY } });
export const set = (path: string, value: string) => ({ SetValue: { path, value } });

export const press = (path: string) => ({ Press: { path } });
export const command = (key: string) => ({ Key: { key, modifiers: ["command"] } });

export function openInbox(state: MacAppState, nodes: AxNode[]): ActionTemplate[] {
  const open = nodes.find((n) => available(n) && n.role === "AXButton" &&
    (n.help === "Open Meatbox" || label(n) === "Open Meatbox"));
  if (open?.path) return [press(open.path)];
  if (state.foregroundApp?.isTarget !== true) return ["Activate"];
  return visibleWindows(state).every((w) => !w.title && !w.children?.length)
    ? [command("n")] : [];
}
