import { always, type JSON } from "@antithesishq/bombadil";
import { actions, extract, weighted, type ActionTemplate } from "@antithesishq/bombadil/external";

type AxFrame = {
  x: number;
  y: number;
  width: number;
  height: number;
};

type AxNode = {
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

type MacAppState = {
  running?: boolean | null;
  responsive?: boolean | null;
  windows?: AxNode[] | null;
  crashes?: unknown[] | null;
  hangs?: unknown[] | null;
  logErrors?: LogError[] | null;
  foregroundApp?: ForegroundApp | null;
  systemAlerts?: unknown[] | null;
};

type UiState = {
  isTargetForeground: boolean;
  windowCount: number;
  hasSettingsWindow: boolean;
  hasInboxWindow: boolean;
  inDecisionCard: boolean;
  hasOpenMenu: boolean;
  hasSearchField: boolean;
  searchFocused: boolean;
  visibleRowCount: number;
};

type TargetCatalog = {
  searchFields: string[];
  filterButtons: string[];
  menuItems: string[];
  decisionRows: string[];
  scrollAreas: string[];
  safeButtons: string[];
};

const FATAL_LOG_PATTERN =
  /(?:Fatal error:|Precondition failed:|Assertion failed:|EXC_BAD_ACCESS|EXC_CRASH|SIGABRT|SIGSEGV|SIGTRAP|SIGBUS)/i;

const INBOX_LOAD_ERROR_PATTERN = /couldn['’]t load inbox/i;

const UNIVERSAL_ACCESS_WARN_BUNDLE_ID = "com.apple.accessibility.universalaccessauthwarn";

const SEARCH_QUERIES = ["", "bars", "chart", "review", "zzzz-no-match"] as const;

const WINDOW_CHROME_SUBROLES = new Set([
  "AXCloseButton",
  "AXMinimizeButton",
  "AXZoomButton",
  "AXFullScreenButton",
]);

const INTERACTIVE_ROLES = new Set([
  "AXButton",
  "AXRadioButton",
  "AXCheckBox",
  "AXPopUpButton",
  "AXMenuButton",
  "AXDisclosureTriangle",
  "AXTab",
]);

const SETTINGS_SAFE_LABELS = new Set(["refresh", "show at top of screen", "preview on hover"]);

const ROW_ROLES = new Set(["AXButton", "AXRow", "AXCell"]);

const LIST_CONTAINER_ROLES = new Set(["AXList", "AXOutline", "AXTable", "AXScrollArea"]);

const BLOCKED_EXACT_LABELS = new Set([
  "quit meatbox",
  "quit",
  "uninstall",
  "disconnect",
  "remove account",
  "remove",
  "sign out",
  "add device",
  "connect",
  "connect t3 code",
  "enable",
  "disable",
  "send",
  "send answer",
  "update answer",
  "submit",
  "approve",
  "allow",
  "deny",
  "reject",
  "pair",
  "pair again",
  "ask back",
  "snooze for one hour",
  "end snooze",
  "mute project",
  "unmute project",
  "request approval",
  "continue setup",
  "use server on another host…",
  "use server on another host",
  "copy install command",
  "terminate:",
]);

const BLOCKED_SUBSTRINGS = [
  "terminate:",
  "quit meatbox",
  "remove account",
  "sign out",
  "connect t3 code",
  "send answer",
  "update answer",
  "install on ",
  "approve https",
  "codes match",
];

const CHROME_BUTTON_LABELS = new Set([
  "refresh",
  "search",
  "filters",
  "more",
  "close",
  "inbox",
  "show inbox",
  "detach",
  "reattach",
  "stay on top",
  "dismiss",
  "clear search",
  "clear filters",
  "clear search and filters",
  "open meatbox",
  "done",
  "cancel",
  "retry",
  "try again",
]);

const DECISION_CARD_MARKERS = [
  "add labels",
  "keep the chart",
  "looks ready",
  "hold for edits",
  "send answer",
  "update answer",
];

const SEEDED_ROW_MARKERS = [
  "label the bars",
  "sample chart",
  "release checklist",
  "before publishing",
];

function asMacState(raw: JSON): MacAppState {
  return raw as unknown as MacAppState;
}

function visibleWindows(state: MacAppState): AxNode[] {
  return (state.windows ?? []).filter((win) => win.minimized !== true);
}

function nodeTexts(node: AxNode): string[] {
  const fields: string[] = [];
  for (const candidate of [node.title, node.description, node.help, node.placeholder, node.identifier]) {
    if (typeof candidate === "string" && candidate.trim().length > 0) {
      fields.push(candidate.trim());
    }
  }
  if (typeof node.value === "string" && node.value.trim().length > 0) {
    fields.push(node.value.trim());
  }
  return fields;
}

function combinedLabel(node: AxNode): string {
  return [node.title, node.description, node.help]
    .filter((v): v is string => typeof v === "string" && v.trim().length > 0)
    .join(" ")
    .trim();
}

function isBlockedControl(node: AxNode): boolean {
  if (node.subrole && WINDOW_CHROME_SUBROLES.has(node.subrole)) {
    return true;
  }
  for (const text of nodeTexts(node)) {
    const normalized = text.toLowerCase();
    if (BLOCKED_EXACT_LABELS.has(normalized)) {
      return true;
    }
    for (const pattern of BLOCKED_SUBSTRINGS) {
      if (normalized.includes(pattern)) {
        return true;
      }
    }
  }
  return false;
}

function isSafeSettingsControl(node: AxNode): boolean {
  return (
    node.role === "AXDisclosureTriangle" ||
    SETTINGS_SAFE_LABELS.has(combinedLabel(node).toLowerCase())
  );
}

function hasTextMatching(nodes: AxNode[], pattern: RegExp): boolean {
  const stack = [...nodes];
  while (stack.length > 0) {
    const node = stack.pop();
    if (!node) continue;
    for (const text of nodeTexts(node)) {
      if (pattern.test(text)) {
        return true;
      }
    }
    if (node.children) {
      for (const child of node.children) {
        stack.push(child);
      }
    }
  }
  return false;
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

function isSearchField(node: AxNode): boolean {
  if (node.role === "AXSearchField") {
    return true;
  }
  if (node.role !== "AXTextField") {
    return false;
  }
  return nodeTexts(node).some((text) => text.toLowerCase().includes("search"));
}

function isFilterButton(node: AxNode): boolean {
  if (node.role !== "AXMenuButton" && node.role !== "AXPopUpButton" && node.role !== "AXButton") {
    return false;
  }
  const label = combinedLabel(node).toLowerCase();
  return label === "filters" || label.startsWith("filters:") || label.startsWith("filters ");
}

function isDecisionRow(node: AxNode, inList: boolean, isSettings: boolean): boolean {
  if (isSettings || !node.role || !ROW_ROLES.has(node.role)) {
    return false;
  }
  const label = combinedLabel(node).toLowerCase();
  if (label.length === 0 || CHROME_BUTTON_LABELS.has(label)) {
    return false;
  }
  if (SEEDED_ROW_MARKERS.some((marker) => label.includes(marker))) {
    return true;
  }
  return inList && node.role === "AXButton" && label.length >= 16;
}

function collectUiAndTargets(state: MacAppState): { ui: UiState; targets: TargetCatalog } {
  const windows = visibleWindows(state);
  const targets: TargetCatalog = {
    searchFields: [],
    filterButtons: [],
    menuItems: [],
    decisionRows: [],
    scrollAreas: [],
    safeButtons: [],
  };

  let hasSettingsWindow = false;
  let hasInboxWindow = false;
  let inDecisionCard = false;
  let searchFocused = false;

  const walk = (node: AxNode, inMenu: boolean, inList: boolean, isSettings: boolean) => {
    const role = node.role ?? "";
    const path = typeof node.path === "string" && node.path.length > 0 ? node.path : null;
    const enabled = node.enabled !== false;
    const onScreen = node.onScreen !== false;
    const label = combinedLabel(node).toLowerCase();

    if (!isSettings) {
      if (label === "inbox" && role === "AXButton") {
        inDecisionCard = true;
      } else if (DECISION_CARD_MARKERS.some((marker) => label.includes(marker))) {
        inDecisionCard = true;
      } else if (label === "inbox" || label === "to answer" || label.startsWith("filters")) {
        hasInboxWindow = true;
      }
    }

    if (role === "AXScrollArea" && path && onScreen) {
      const frame = node.frame;
      if (frame && frame.width > 20 && frame.height > 20) {
        targets.scrollAreas.push(path);
      }
    }

    if (path && enabled && onScreen) {
      if (isSettings) {
        if (isSafeSettingsControl(node)) {
          targets.safeButtons.push(path);
        }
      } else if (isSearchField(node)) {
        targets.searchFields.push(path);
        hasInboxWindow = true;
        if (node.focused === true) {
          searchFocused = true;
        }
      } else if (inMenu && role === "AXMenuItem" && !isBlockedControl(node)) {
        targets.menuItems.push(path);
      } else if (!inMenu && !isBlockedControl(node)) {
        if (isFilterButton(node)) {
          targets.filterButtons.push(path);
          hasInboxWindow = true;
        } else if (isDecisionRow(node, inList, isSettings)) {
          targets.decisionRows.push(path);
          hasInboxWindow = true;
        } else if (INTERACTIVE_ROLES.has(role)) {
          targets.safeButtons.push(path);
        }
      }
    }

    const nextInMenu = inMenu || role === "AXMenu";
    const nextInList = inList || LIST_CONTAINER_ROLES.has(role);
    if (node.children) {
      for (const child of node.children) {
        walk(child, nextInMenu, nextInList, isSettings);
      }
    }
  };

  for (const win of windows) {
    const title = (win.title ?? "").trim().toLowerCase();
    const isSettings = title === "settings";
    if (isSettings) {
      hasSettingsWindow = true;
    }
    walk(win, false, false, isSettings);
  }

  return {
    ui: {
      isTargetForeground: state.foregroundApp?.isTarget === true,
      windowCount: windows.length,
      hasSettingsWindow,
      hasInboxWindow,
      inDecisionCard,
      hasOpenMenu: targets.menuItems.length > 0,
      hasSearchField: targets.searchFields.length > 0,
      searchFocused,
      visibleRowCount: targets.decisionRows.length,
    },
    targets,
  };
}

const isRunning = extract((raw: JSON) => asMacState(raw).running === true);
const isResponsive = extract((raw: JSON) => asMacState(raw).responsive === true);
const crashCount = extract((raw: JSON) => (asMacState(raw).crashes ?? []).length);
const hangCount = extract((raw: JSON) => (asMacState(raw).hangs ?? []).length);
const hasUnexpectedSystemAlert = extract((raw: JSON) => {
  const state = asMacState(raw);
  const alerts = state.systemAlerts ?? [];
  const bundleId = (state.foregroundApp?.bundleId ?? "").toLowerCase();
  return alerts.length > 0 || bundleId === UNIVERSAL_ACCESS_WARN_BUNDLE_ID;
});
const hasFatalLog = extract((raw: JSON) =>
  (asMacState(raw).logErrors ?? []).some((entry) => isFatalLogEntry(entry)),
);
const hasInboxLoadError = extract((raw: JSON) =>
  hasTextMatching(visibleWindows(asMacState(raw)), INBOX_LOAD_ERROR_PATTERN),
);

const uiState = extract((raw: JSON) => collectUiAndTargets(asMacState(raw)).ui);
const targetCatalog = extract(
  (raw: JSON) => collectUiAndTargets(asMacState(raw)).targets,
).setStateKeyBehavior("excluded");

export const staysRunning = always(() => isRunning.current);
export const staysResponsive = always(() => isResponsive.current);
export const noCrashes = always(() => crashCount.current === 0);
export const noHangs = always(() => hangCount.current === 0);
export const noUnexpectedSystemAlerts = always(() => !hasUnexpectedSystemAlert.current);
export const noFatalLogs = always(() => !hasFatalLog.current);
export const noInboxLoadError = always(() => !hasInboxLoadError.current);

function hasInteractiveSurface(): boolean {
  const ui = uiState.current;
  const targets = targetCatalog.current;
  return (
    ui.hasSettingsWindow ||
    ui.hasInboxWindow ||
    ui.inDecisionCard ||
    ui.hasSearchField ||
    targets.filterButtons.length > 0 ||
    targets.decisionRows.length > 0
  );
}

const activateTarget = actions(() => ["Activate"]).when(
  () => !uiState.current.isTargetForeground,
);

const openSurfaceFromCollapsed = actions(() => [
  { Key: { key: "n", modifiers: ["command"] } },
  { Key: { key: ",", modifiers: ["command"] } },
]).when(
  () => uiState.current.isTargetForeground && !uiState.current.hasOpenMenu && !hasInteractiveSurface(),
);

const menuActions = actions(() => {
  const items: ActionTemplate[] = targetCatalog.current.menuItems.map((path) => ({
    Press: { path },
  }));
  items.push("Escape");
  return items;
}).when(() => uiState.current.isTargetForeground && uiState.current.hasOpenMenu);

const searchActions = actions(() => {
  const ui = uiState.current;
  const fields = targetCatalog.current.searchFields;
  if (fields.length > 0) {
    const out: ActionTemplate[] = [];
    for (const path of fields) {
      for (const value of SEARCH_QUERIES) {
        out.push({ SetValue: { path, value } });
      }
    }
    return out;
  }
  if (ui.hasInboxWindow && !ui.inDecisionCard && !ui.hasSettingsWindow) {
    return [{ Key: { key: "f", modifiers: ["command"] } }];
  }
  return [];
});

const filterActions = actions(() =>
  targetCatalog.current.filterButtons.map((path) => ({ Press: { path } })),
);

const decisionCardActions = actions(() => {
  const ui = uiState.current;
  const targets = targetCatalog.current;
  if (ui.inDecisionCard) {
    const out: ActionTemplate[] = ["Escape"];
    for (const path of targets.scrollAreas) {
      out.push({ Scroll: { path, deltaY: -120 } });
      out.push({ Scroll: { path, deltaY: 120 } });
    }
    return out;
  }
  const out: ActionTemplate[] = targets.decisionRows.map((path) => ({ Press: { path } }));
  if (ui.hasInboxWindow && !ui.hasSettingsWindow && !ui.searchFocused && ui.visibleRowCount > 0) {
    out.push({ Key: { key: "down" } });
    out.push({ Key: { key: "up" } });
    out.push({ Key: { key: "return" } });
  }
  return out;
});

const surfaceNavigationActions = actions(() => {
  const ui = uiState.current;
  const out: ActionTemplate[] = [];
  if (!ui.hasInboxWindow || ui.hasSettingsWindow || ui.inDecisionCard) {
    out.push({ Key: { key: "n", modifiers: ["command"] } });
  }
  if (!ui.hasSettingsWindow) {
    out.push({ Key: { key: ",", modifiers: ["command"] } });
  }
  if (ui.hasInboxWindow && !ui.hasSettingsWindow) {
    out.push({ Key: { key: "r", modifiers: ["command"] } });
  }
  if (ui.hasSearchField || ui.inDecisionCard) {
    out.push("Escape");
  }
  return out;
});

const scrollActions = actions(() => {
  const out: ActionTemplate[] = [];
  for (const path of targetCatalog.current.scrollAreas) {
    out.push({ Scroll: { path, deltaY: -120 } });
    out.push({ Scroll: { path, deltaY: 120 } });
  }
  return out;
});

const safeControlActions = actions(() =>
  targetCatalog.current.safeButtons.map((path) => ({ Press: { path } })),
);

const normalWindowActions = weighted([
  [6, decisionCardActions],
  [5, searchActions],
  [4, filterActions],
  [4, safeControlActions],
  [3, surfaceNavigationActions],
  [3, scrollActions],
]).when(
  () => uiState.current.isTargetForeground && !uiState.current.hasOpenMenu && hasInteractiveSurface(),
);

export const meatboxMacActions = weighted([
  [10, activateTarget],
  [10, openSurfaceFromCollapsed],
  [10, menuActions],
  [10, normalWindowActions],
]);
