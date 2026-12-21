import { always, eventually, now, type JSON } from "@antithesishq/bombadil";
import {
  actions, extract, string, weighted, type ActionTemplate,
} from "@antithesishq/bombadil/external";

const fixture = false;
const question = "Keep this proof identifier?";
const answer = "Use a shorter name";
const query = fixture ? "identifier" : "zzmeatboxnomatch";
const fatalMarkers = [
  "Fatal error:", "Precondition failed:", "Assertion failed:",
  "Terminating app due to uncaught exception", "panicked at", "EXC_BAD_ACCESS", "EXC_CRASH",
  "SIGABRT", "SIGSEGV", "SIGTRAP", "SIGBUS", "0x8badf00d",
];
const loadErrorPattern =
  /^(?:Offline|You’re offline|Can’t reach (?:your )?server|This device was disconnected|Server update required|Couldn’t load inbox)(?: · |$)/;
const lifecycleDaemons = new Set([
  "runningboardd", "SpringBoard", "ReportCrash", "assertiond", "backboardd",
]);
const daemonFatalPattern =
  /\b(?:crash\w*|terminat\w*|jetsam\s+(?:kill\w*|event|exit)|watchdog|0x8badf00d|abort\w*|killed|saved crash|formulating fatal)\b|\.ips\b|\b(?:with|by)\s+signal\b|\bsignal\s+\d+\b/i;

function isFatalLog(entry: string): boolean {
  if (fatalMarkers.some(m => entry.includes(m))) return true;
  const match = /^\[[^\s\]]+\s+([^\s(\]]+)(?:\(\d+\))?\]\s*(.*)$/.exec(entry);
  if (!match) return false;
  const [, processName, message] = match;
  if (!lifecycleDaemons.has(processName)) return false;
  return processName === "ReportCrash" || daemonFatalPattern.test(message);
}

type Element = {
  type: string;
  name: string | null;
  label: string | null;
  value: string | null;
  traits?: string;
  placeholderValue?: string;
  isFocused?: string;
  isEnabled: string;
  isHittable: string;
  isVisible: string;
  children?: Element[];
};

type State = {
  tree: Element | null;
  appState: string;
  responsive: boolean;
  crashes: JSON[];
  hangs: JSON[];
  actionError: string | null;
  alert: JSON;
  logErrors: string[];
};

function flatten(node: Element | null): Element[] {
  return node ? [node, ...(node.children ?? []).flatMap(flatten)] : [];
}

function observe(state: State) {
  const all = flatten(state.tree);
  const visible = all.filter(n => n.isVisible === "1");
  const buttons = visible.filter(n => n.type === "Button");
  const matches = (n: Element, key: string) => n.name === key || n.label === key;
  const button = (key: string) => buttons.find(n => matches(n, key));
  const title = (key: string) => visible.some(n => n.type === "NavigationBar" && matches(n, key));
  const texts = visible.filter(n => n.type === "StaticText").map(n => n.label);
  const field = visible.find(n => n.type === "SearchField");
  const search = field?.value === field?.placeholderValue ? "" : field?.value ?? "";
  const rows = visible.filter(n => n.type === "Cell").flatMap(flatten).filter(n =>
    n.type === "Button" && n.isVisible === "1" &&
    !!n.children?.some(c => c.type === "StaticText"));
  const headers = visible.filter(n => n.type === "StaticText" && n.traits?.includes("Header"));
  const sections = headers.map(n => n.label);
  const otherSections = sections.includes("Answered") || sections.includes("Reference");
  const proof = rows.find(n => n.label?.startsWith(question + ","));
  const searching = !!field && (field.isFocused === "1" || !!button("close") ||
    !!button("Cancel") || visible.some(n => n.type === "Keyboard"));
  const filters = button("Filters");
  const scope = texts.find(t => t?.startsWith("Showing "))?.slice(8) ?? "";
  const menu = !!button("All sections");
  const settings = title("Settings") && !!button("Done");
  const asking = title("Ask Back") && !!button("Cancel") &&
    visible.some(n => ["TextField", "TextView"].includes(n.type) &&
      (n.placeholderValue === "Question" || n.value === "Question"));
  const back = button("BackButton") ?? button("Meatbox");
  const reader = !!back && !!button("Request actions");
  const active = reader ? headers[0]?.label ?? "" : "";
  const receipt = texts.indexOf("Your answer");
  const choice = button(answer);
  const selected = choice?.value === "1" || !!choice?.traits?.split(", ").includes("Selected");
  const sendEnabled = button("Send")?.isEnabled === "1";
  const ask = button("Ask back");
  const screen = asking ? "ask" : settings ? "settings" : menu ? "filters" :
    ask ? "actions" : reader ? "card" : title("Meatbox") || field ? "inbox" : "unknown";
  const alert = state.alert != null || visible.some(n => n.type === "Alert");
  const targets: Record<string, Record<string, string | number>> = {};
  function target(key: string, n?: Element) {
    if (!n || n.isEnabled !== "1" || n.isHittable === "0" || alert) return;
    const type = n.type;
    for (const attr of ["name", "label"] as const) {
      const value = n[attr];
      if (value && all.filter(e => e.type === type && e[attr] === value).length === 1) {
        targets[key] = { type, [attr]: value };
        return;
      }
    }
  }

  if (screen === "inbox") {
    target("search", field);
    target("reset", button("close") ?? button("Cancel") ?? button("Clear search"));
    target("filters", filters);
    target("clear", button("Clear filters"));
    target("settings", button("Settings"));
    target("open", fixture ? proof : rows[0]);
  } else if (menu) {
    target("select", button("To answer"));
  } else if (settings) {
    target("done", button("Done"));
  } else if (asking) {
    target("cancel", button("Cancel"));
  } else if (ask) {
    target("ask", ask);
  } else if (reader) {
    target("back", back);
    if (receipt < 0 && button("Send")) target("actions", button("Request actions"));
    if (fixture && active === question && receipt < 0) {
      if (!selected) target("choose", choice);
      if (selected && sendEnabled) target("send", button("Send"));
    }
  }
  const facts = {
    screen, query: search, scope, settings, asking, active, selected, sendEnabled,
    searching, rows: rows.length, otherSections,
    proofOnly: !!proof && rows.length === 1 && sections.includes("To answer, 1") && !otherSections,
    noMatches: texts.includes("No matches"),
    receipt: receipt >= 0, shorter: receipt >= 0 && texts[receipt + 1] === answer,
  };
  const fatalLogs = state.logErrors.filter(isFatalLog).length;
  const controls = {
    targets, fatalLogs, nonfatalLogs: state.logErrors.length - fatalLogs,
    foreground: state.appState === "runningForeground", responsive: state.responsive === true,
    crashes: state.crashes.length, hangs: state.hangs.length, alert,
    error: state.actionError != null,
    loadError: texts.some(t => !!t && loadErrorPattern.test(t)),
  };
  return { facts, controls };
}

type Facts = ReturnType<typeof observe>["facts"];
let baseline = 0;
const inbox = (s: Facts) => s.screen === "inbox" && !s.query && s.rows > 0;
const restored = (s: Facts) => inbox(s) && s.rows >= baseline;
const card = (s: Facts) => s.screen === "card" && !!s.active && (!fixture || s.active === question);
const results = {
  focus: (s: Facts) => s.searching,
  search: (s: Facts) => s.query === query && (fixture ? s.proofOnly : s.noMatches),
  reset: restored,
  filters: (s: Facts) => s.screen === "filters",
  select: (s: Facts) =>
    s.screen === "inbox" && s.scope === "To answer" && !s.otherSections && s.rows > 0,
  clear: (s: Facts) => restored(s) && !s.scope,
  settings: (s: Facts) => s.settings,
  done: inbox,
  open: card,
  actions: (s: Facts) => s.screen === "actions",
  ask: (s: Facts) => s.asking,
  cancel: card,
  choose: (s: Facts) => card(s) && s.selected && s.sendEnabled,
  send: (s: Facts) => card(s) && s.receipt && s.shorter,
  back: (s: Facts) => s.screen === "inbox",
};
type Phase = keyof typeof results;
const route = (Object.keys(results) as Phase[]).filter(p =>
  fixture || (p !== "choose" && p !== "send"));
let step = 0;
let pending = false;

const controls = extract((raw: JSON) => observe(raw as State).controls)
  .named("controls").setStateKeyBehavior("excluded");

const surface = extract((raw: JSON) => {
  const { facts, controls: { targets } } = observe(raw as State);
  if (!baseline && facts.screen === "inbox" && !facts.query && !facts.scope) {
    baseline = facts.rows;
  }
  if (pending && results[route[step]](facts)) {
    step++;
    pending = false;
  }
  const phase = step < route.length ? route[step] : "explore";
  const trigger = !pending && !!targets[phase === "focus" ? "search" : phase];
  if (trigger) pending = true;
  return { ...facts, phase, trigger };
}).named("surface");

export const staysForeground = always(() => controls.current.foreground);
export const staysResponsive = always(() => controls.current.responsive);
export const noCrashes = always(() => controls.current.crashes === 0);
export const noHangs = always(() => controls.current.hangs === 0);
export const noActionErrors = always(() => !controls.current.error);
export const noUnexpectedAlerts = always(() => !controls.current.alert);
export const noFatalLogs = always(() => controls.current.fatalLogs === 0);
export const noInboxLoadError = always(() => !controls.current.loadError);

function transition(phase: Phase) {
  return always(now(() => surface.current.phase === phase && surface.current.trigger)
    .implies(eventually(() => results[phase](surface.current)).within(5, "seconds")));
}

export const searchFocuses = transition("focus");
export const searchFilters = transition("search");
export const searchResets = transition("reset");
export const filtersOpen = transition("filters");
export const sectionApplies = transition("select");
export const filtersClear = transition("clear");
export const settingsOpen = transition("settings");
export const doneReturnsToInbox = transition("done");
export const cardOpens = transition("open");
export const requestActionsOpen = transition("actions");
export const askBackOpens = transition("ask");
export const cancelReturnsToCard = transition("cancel");
export const choiceEnablesSend = transition("choose");
export const sendShowsReceipt = transition("send");
export const backReturnsToInbox = transition("back");

const wait = { Wait: { ms: 30 } };
const directed = actions((): ActionTemplate[] => {
  const { phase, trigger } = surface.current;
  if (!trigger) return [wait];
  if (phase === "search") return [{ TypeText: { text: query } }];
  return [{ Tap: controls.current.targets[phase === "focus" ? "search" : phase] }];
}).when(() => surface.current.phase !== "explore");

const explore = actions((): ActionTemplate[] => {
  const { screen } = surface.current;
  const { targets } = controls.current;
  const out: ActionTemplate[] = [wait, { Activate: {} }];
  for (const [key, target] of Object.entries(targets)) {
    if (!["choose", "send"].includes(key)) out.push({ Tap: target });
  }
  if (screen === "inbox" || screen === "card") {
    out.push({ Swipe: { direction: "up" } }, { Swipe: { direction: "down" } });
  }
  if (targets.search && surface.current.searching) {
    out.push({ TypeText: { text: string({ Regexp: "[a-z]+" }) } });
  }
  return out;
}).when(() => surface.current.phase === "explore");

export const meatboxIOSActions = weighted([[1, directed], [1, explore]]);
