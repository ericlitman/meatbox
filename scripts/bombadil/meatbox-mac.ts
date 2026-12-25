import { always, eventually, extract, next, now, type JSON } from "@antithesishq/bombadil";
import { integer, type ActionTemplate } from "@antithesishq/bombadil/external";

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
  menuBar?: AxNode[] | null;
  statusItems?: AxNode[] | null;
  treeTruncated?: boolean | null;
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
  return !!(state.treeTruncated || state.truncated || state.depthTruncated);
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

export type Viewport = { path: string; height: number; up: boolean; x?: number; y?: number };

export function scroll({ height, up, ...target }: Viewport) {
  return { Scroll: { ...target, deltaY: up ? integer([1, height]) : -height } };
}

function viewport(root: AxNode | null) {
  const areas = (root ? tree(root) : []).filter((n) => n.role === "AXScrollArea" && n.frame)
    .map((area) => ({ area, descendants: new Set(tree(area)) }));
  return (node: AxNode, above?: boolean): Viewport | true | undefined => {
    let clip = root?.frame;
    let hint: Viewport | undefined;
    for (const { area, descendants } of areas) {
      const f = area.frame;
      if (!f || area === node || !descendants.has(node)) continue;
      const x = Math.max(f.x, clip?.x ?? f.x);
      const y = Math.max(f.y, clip?.y ?? f.y);
      const right = Math.min(f.x + f.width, clip ? clip.x + clip.width : Infinity);
      const bottom = Math.min(f.y + f.height, clip ? clip.y + clip.height : Infinity);
      const height = bottom - y;
      if (height <= 0 || right <= x) return;
      clip = { x, y, width: right - x, height };
      const frame = node.frame;
      if (!frame || frame.width <= 0 || frame.height <= 0) {
        if (above === undefined || !area.path) return;
        hint = { path: area.path, height, up: above, x: x + 1, y: y + height / 2 };
        continue;
      }
      const cx = frame.x + frame.width / 2;
      const cy = frame.y + frame.height / 2;
      if (cx < x || cx >= right) return;
      if (cy < y || cy >= bottom) {
        if (!area.path) return;
        return { path: area.path, height, up: cy < y, x: x + 1, y: y + height / 2 };
      }
    }
    return hint ?? true;
  };
}

export function targets(root: AxNode | null) {
  const paths: Record<string, string> = {};
  const offscreen: Record<string, Viewport> = {};
  const locate = viewport(root);
  function add(name: string, node?: AxNode, above?: boolean) {
    if (!node?.path || node.enabled === false) return;
    const position = locate(node, above);
    if (position === true) {
      if (available(node)) paths[name] = node.path;
    } else if (position) offscreen[name] = position;
  }
  return { paths, offscreen, add };
}

const pressable = new Set([
  "AXButton", "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle", "AXMenuButton",
  "AXPopUpButton",
]);
const chrome = new Set(["AXCloseButton", "AXMinimizeButton", "AXFullScreenButton", "AXZoomButton"]);
const unsafeActions = [
  "quit meatbox", "hide meatbox", "send", "clear recent history", "undo", "snooze for one hour",
  "end snooze", "mute project", "unmute project", "attach files", "share", "open build",
  "open file", "copy", "paste", "talk it through", "remove", "update answer", "decline",
  "review & authorize", "recheck selection", "approve build", "request changes", "reject build",
  "submit as later", "stop early with feedback", "change answer", "authorize", "edit here",
  "use this draft", "start from latest answer", "replace latest answer", "retry replacement",
  "add account", "add device", "pair again", "use https", "set up tailscale https",
  "uninstall", "connect", "edit projects", "open system settings", "configure server",
  "continue setup", "install", "new code", "request approval", "codes match", "use a code",
  "approve once", "approve https and install", "cut", "stay on top", "about meatbox",
];
const normalize = (s: string) => s.trim().toLowerCase().replace(/\s+/g, " ")
  .replace(/(?:…|\.\.\.)$/, "");

export function discoverChaosControls(
  state: MacAppState,
  options: { excludeLabels?: string[]; excludePaths?: string[] } = {},
) {
  const controls: { path: string; role: string; label: string }[] = [];
  const { root, modal } = activeWindow(state);
  if (!root?.frame || needsActivation(state)) {
    return controls;
  }
  const nodes = tree(root);
  if (nodes.some((n) => n.role === "AXAlert" && n.onScreen !== false)) return controls;
  const menu = nodes.find((n) => n.role === "AXMenu" && n.onScreen !== false);
  const settings = root.title === "Settings";
  const setup = modal || nodes.flatMap(nodeTexts).some((t) =>
    /^(Set up Meatbox|Choose your Meatbox server|Server on another host|Servers found)/i.test(t) ||
    /^(Device approval|Connect your inbox|Pairing|Approval|Approve access)/i.test(t) ||
    /^(Allow .* to join|Approve (workflow )?publisher)/i.test(t));
  const deny = [...unsafeActions, ...(options.excludeLabels ?? []).map(normalize)];
  if (settings) deny.push("switch to", "start", "stop", "retry", "cancel");
  if (setup) deny.push("approve", "deny", "allow", "continue");
  const seen = new Set(options.excludePaths);
  const locate = viewport(root);
  const bounds = root.frame;
  for (const node of menu ? tree(menu) : nodes) {
    const { path, role, frame } = node;
    if (!path?.trim() || seen.has(path) || !role || chrome.has(node.subrole ?? "") ||
        node.enabled !== true || node.onScreen !== true ||
        (menu ? role !== "AXMenuItem" : !pressable.has(role))) continue;
    if (settings && (role === "AXCheckBox" || role === "AXPopUpButton" ||
        node.subrole === "AXSwitch")) continue;
    if (!frame || !(frame.width > 0 && frame.height > 0)) continue;
    const cx = frame.x + frame.width / 2;
    const cy = frame.y + frame.height / 2;
    if (!(cx >= bounds.x && cx < bounds.x + bounds.width &&
          cy >= bounds.y && cy < bounds.y + bounds.height) || locate(node) !== true) continue;
    const labels = [node.title, node.description, node.help].map((s) => s?.trim() ?? "");
    if (labels.map(normalize).some((text) =>
      deny.some((key) => text === key || text.startsWith(key + " ") ||
        text.startsWith(key + ",")) ||
      /^open (?!inbox\b|meatbox\b)/.test(text) || /^approve \d/.test(text) ||
      (menu && /:\/\/|\b[\w-]+\.[a-z]{2,}\b|^[\w-]+-\d+\b|#\d+\b/.test(text)))) continue;
    seen.add(path);
    controls.push({ path, role, label: labels.find(Boolean) ?? "" });
  }
  return controls;
}

export function menuItem(state: MacAppState, title: string, item: string) {
  const bar = state.menuBar?.find((n) => n.role === "AXMenuBarItem" && label(n) === title &&
    n.enabled === true && available(n));
  const entry = bar && tree(bar).find((n) => n.role === "AXMenuItem" && label(n) === item &&
    n.enabled === true && available(n));
  return { bar, entry };
}

export const set = (path: string, value: string) => ({ SetValue: { path, value } });

export const press = (path: string) => ({ Press: { path } });
export const command = (key: string) => ({ Key: { key, modifiers: ["command"] } });

export function needsActivation(state: MacAppState, hovering = false) {
  return !hovering && state.foregroundApp?.isTarget !== true;
}

export function focusRecovers(unexpectedLoss: () => boolean) {
  return always(now(unexpectedLoss).implies(
    eventually(() => !unexpectedLoss()).within(5, "seconds"),
  ));
}

export function openInbox(state: MacAppState, nodes: AxNode[]): ActionTemplate[] {
  const open = nodes.find((n) => available(n) && n.role === "AXButton" &&
    (n.help === "Open Meatbox" || label(n) === "Open Meatbox" ||
      label(n).startsWith("Open Inbox, ")));
  if (open?.path) return [press(open.path)];
  if (state.foregroundApp?.isTarget !== true) return ["Activate"];
  return visibleWindows(state).every((w) => !w.title && !w.children?.length)
    ? [command("n")] : [];
}

let triedActivate = false;

export function recoverFocus(state: MacAppState, needed: boolean): ActionTemplate[] {
  if (!needed) {
    triedActivate = false;
    return [];
  }
  const windows = visibleWindows(state);
  const nodes = windows.flatMap(tree);
  const open = nodes.find((n) => available(n) && n.role === "AXButton" &&
    (n.help === "Open Meatbox" || label(n) === "Open Meatbox" ||
      label(n).startsWith("Open Inbox, ")));
  if (open?.path) return [press(open.path)];
  const { root, modal } = activeWindow(state);
  if (!modal && root && !windows.some((w) => w.subrole === "AXStandardWindow")) {
    const close = tree(root).find((n) =>
      available(n) && n.role === "AXButton" && label(n) === "Close");
    if (close?.path) {
      triedActivate = !triedActivate;
      return [triedActivate ? "Activate" : press(close.path)];
    }
  }
  return ["Activate"];
}
