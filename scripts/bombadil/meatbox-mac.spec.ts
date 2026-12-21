import { always, eventually, extract, next, now, type JSON } from "@antithesishq/bombadil";
import { actions, string, weighted, type ActionTemplate } from "@antithesishq/bombadil/external";
import {
  activeWindow, available, command, label, loadError, matches, nodeTexts, openInbox, press, scroll,
  menuItem, set, targets, tree,
  type AxNode, type MacAppState,
} from "./meatbox-mac.ts";
export {
  noActionErrors, noTreeTruncation, staysRunning, staysResponsive, noCrashes, noHangs,
  noUnexpectedSystemAlerts, noFatalLogs,
} from "./meatbox-mac.ts";

export const noInboxLoadError = loadError(/couldn['’]t load inbox|server update required/i);

const questions = {
  walkthrough: "Should we label the bars in the sample chart?",
  review: "Review the synthetic release checklist before publishing?",
  evidence: "Inspect the synthetic layout proof?",
};
const tagged = /^Record the disposable Bombadil answer\? \[(bmb-[0-9a-f]{8})\](?:, |$)/;
const sections = {
  to_answer: "To answer", answered: "Answered", reference: "Reference", all: "All sections",
};
const query = "zzmeatboxnomatch";
const image = "Bombadil evidence image with three blue bars";
const syncError = /couldn['’]t|server update required|offline|can’t reach|disconnected|try again/i;
const answerError = /not sent|failed|error|read only|update answer|changed while sending/i;
let currentTag = "";

function expectedNext(queue: string[], answered: string) {
  const at = queue.indexOf(answered) + 1;
  return [...queue.slice(at), ...queue.slice(0, at)].find((key) => key !== answered) ?? null;
}

function webPosition(web: AxNode, viewport: AxNode = web) {
  return tree(web).flatMap((node) => {
    const heading = nodeTexts(node).find((t) => /^Synthetic Layout Proof (Top|Bottom)$/.test(t));
    if (!heading) return [];
    const y = node.frame && viewport.frame ? node.frame.y - viewport.frame.y : null;
    return [{ heading, y, visible: node.onScreen === true }];
  });
}

function observe(state: MacAppState) {
  const { root, modal } = activeWindow(state);
  const nodes = root ? tree(root) : [];
  const controls = nodes.filter(available);
  const buttons = nodes.filter((n) => n.role === "AXButton");
  const button = (text: string) => buttons.find((n) => label(n) === text);
  const texts = nodes.flatMap(nodeTexts);
  const visible = nodes.filter((n) => n.onScreen === true).flatMap(nodeTexts);
  const { paths, offscreen, add: target } = targets(root);
  const view = {
    isTarget: state.foregroundApp?.isTarget === true, inlineWeb: false, loading: false,
    screen: "unknown", paths, offscreen, query: "", token: false, backgroundOpen: false,
    image: false, cobalt: false, amber: false, sendEnabled: false, position: "",
    listFocused: false,
    seededSelection: false, rows: [] as string[], queue: [] as string[], headings: [] as string[],
    scope: "", tag: "", question: "",
    noMatches: false, consistent: true,
    settings: (state.windows ?? []).some((w) => w.title === "Settings"), raised: false,
    moving: buttons.some((n) => n.help === "Open Meatbox"), webHeight: 0, scrollHeight: 0,
    open: [] as ActionTemplate[],
  };
  if (!modal) {
    const inbox = menuItem(state, "File", "Open Inbox");
    const settings = menuItem(state, "Meatbox", "Settings…");
    target("file", inbox.bar);
    target("app", settings.bar);
    target("menu_inbox", inbox.entry);
    target("menu_settings", settings.entry);
    if (paths.menu_inbox || paths.menu_settings) {
      view.screen = "menu";
      return view;
    }
  }
  if (!root) {
    if (!modal) view.open = openInbox(state, nodes);
    return view;
  }

  const web = controls.find((n) => n.role === "AXWebArea" && n.onScreen === true &&
    webPosition(n).length > 0);
  if (web) {
    const viewport = controls.filter((n) =>
      n.role === "AXScrollArea" && tree(n).includes(web)).at(-1);
    view.position = JSON.stringify(webPosition(web, viewport ?? web));
    view.webHeight = (viewport ?? web).frame?.height ?? 0;
    target("web", viewport ?? web);
  }
  if (modal) {
    if (web && button("Done")) {
      view.screen = "sheet";
      target("done", button("Done"));
    }
    return view;
  }

  const menu = nodes.find((n) => n.role === "AXMenu" && n.onScreen !== false);
  if (menu) {
    const items = tree(menu).filter((n) => n.role === "AXMenuItem" && available(n));
    if (items.some((n) => label(n) === "All sections" || label(n) === "All projects")) {
      view.screen = "filters";
      for (const [key, title] of Object.entries(sections)) {
        target(key, items.find((item) => label(item) === title && item.enabled === true));
      }
    }
    return view;
  }

  const chooser = texts.includes("Set up Meatbox") || texts.includes("Choose your Meatbox server");
  const other = texts.includes("Server on another host") || texts.includes("Servers found");
  const asked = nodes.filter((n) => ["AXStaticText", "AXHeading"].includes(n.role ?? ""))
    .flatMap(nodeTexts);
  const readers = Object.entries(questions).filter(([, q]) => asked.includes(q));
  const readerTag = asked.map((t) => t.match(tagged)?.[1]).find(Boolean);
  if (readerTag) readers.push(["disposable", readerTag]);
  const filter = controls.find((n) =>
    ["AXMenuButton", "AXPopUpButton", "AXButton"].includes(n.role ?? "") &&
    (label(n) === "Filters" || n.help?.startsWith("Filters:")),
  );
  const search = controls.find((n) => n.role === "AXSearchField" ||
    (n.role === "AXTextField" && [n.title, n.description, n.placeholder].includes("Search")));
  const header = nodes.some((n) => ["AXStaticText", "AXHeading"].includes(n.role ?? "") &&
    nodeTexts(n).includes("Meatbox"));
  const inbox = !!filter || (!!search && header && !button("Inbox"));
  const settings = root.title === "Settings";
  const reader = button("Inbox") && readers.length > 0;
  const heading = nodes.find((n) => n.role === "AXHeading");
  const unseeded = !settings && !chooser && !other && !inbox && readers.length === 0 &&
    !!button("Inbox") && !!heading && !texts.includes("Request unavailable") &&
    !visible.includes("Your answer");
  if ([settings, chooser, other, inbox, reader].filter(Boolean).length > 1) return view;
  if (settings) {
    view.screen = "settings";
    target("setup", button("Continue setup") ?? button("Configure Server…"));
    target("window", root);
    view.raised = root.main === true || root.focused === true;
  } else if (inbox) {
    view.screen = "inbox";
    target("filters", filter);
    target("settings", buttons.find((n) => label(n) === "Settings" || n.help === "Settings"));
    target("clear", button("Clear search and filters") ?? button("Clear filters")
      ?? button("Clear search"));
    const scope = filter?.help?.replace(/^Filters: /, "") ?? filter?.value;
    view.scope = typeof scope === "string" ? scope.split(" · ")[0] : "";
    view.noMatches = texts.includes("No matches");
    target("search", buttons.find((n) => label(n) === "Search" || n.help === "Search (⌘F)"));
    target("field", search);
    view.query = typeof search?.value === "string" ? search.value : "";
    let section = "";
    for (const n of nodes) {
      if (n.role === "AXHeading") {
        const heading = Object.values(sections).find((name) => matches(n, name));
        if (heading) {
          view.headings.push(heading);
          section = heading;
        }
      }
      if (n.role !== "AXRow") continue;
      const row = tree(n).find((child) => child.role === "AXButton");
      if (!row) continue;
      const text = label(row);
      const tag = text.match(tagged)?.[1];
      const status = text.match(/, (To answer|Answered|Reference)(?:, |$)/)?.[1] ??
        (text.includes("Saved · Waiting for agent") ? "Answered" : "");
      const answered = (section || status) === "Answered" && (!status || status === "Answered");
      const name = !tag ? Object.entries(questions).find(([, q]) => matches(row, q))?.[0]
        : !answered ? "disposable" : tag === currentTag ? "history" : undefined;
      view.rows.push(name ?? (answered ? "prior" : "row:" + text));
      if (section === "To answer") view.queue.push(name ?? "row:" + text);
      view.consistent &&= !!section && (!status || status === section) &&
        (!name || section === (name === "history" ? "Answered" : "To answer"));
      if (name) {
        if (!paths[name] && !offscreen[name]) target(name, row);
        view.seededSelection ||= !!row.selected || !!n.selected;
      }
    }
    view.listFocused = !search?.focused && controls.some((n) =>
      n.focused && ["AXList", "AXOutline", "AXTable"].includes(n.role ?? ""));
  } else if (chooser || other) {
    view.screen = chooser ? "chooser" : "other";
    target("inbox", button("Inbox"));
    if (chooser) target("other", button("Use server on another host…"));
    if (other) target("back", buttons.find((n) => label(n) === "Back" || n.help === "Back"));
  } else if (reader && readers.length === 1) {
    target("inbox", button("Inbox"));
    view.screen = readers[0][0];
    if (view.screen === "disposable") {
      const cobalt = buttons.find((n) => matches(n, "Record cobalt"));
      const amber = buttons.find((n) => matches(n, "Record amber"));
      view.tag = readerTag ?? "";
      if (visible.includes("Your answer")) {
        view.screen = "receipt";
        const answer = visible.slice(visible.indexOf("Your answer") + 1);
        const options = answer.indexOf("Options");
        const chosen = options < 0 ? answer : answer.slice(0, options);
        view.cobalt = view.tag === currentTag && chosen.includes("Record cobalt") &&
          !chosen.includes("Record amber");
      } else if (cobalt && amber && !nodes.some((n) => n.role === "AXAlert")
          && !texts.some((t) => syncError.test(t) || answerError.test(t))
          && !state.actionError && !state.systemAlerts?.length) {
        currentTag = view.tag;
        target("cobalt", cobalt);
        view.amber = amber.selected === true;
        view.cobalt = cobalt.selected === true && !view.amber;
        const send = buttons.find((n) => label(n) === "Send" && n.enabled === true);
        view.sendEnabled = !!send;
        if (view.cobalt) target("send", send);
      } else {
        view.screen = "unknown";
      }
    } else if (view.screen === "evidence") {
      view.inlineWeb = !!web;
      view.loading = visible.includes("Loading evidence");
      view.token = visible.some((t) => t.includes("BMB-BG-42"));
      view.backgroundOpen = texts.some((t) => t.includes("BMB-BG-42"));
      view.image = nodes.some((n) => n.role === "AXImage" && n.onScreen === true &&
        nodeTexts(n).includes(image));
      target("background", nodes.find((n) =>
        (n.role === "AXDisclosureTriangle" || n.role === "AXButton") && label(n) === "Background"));
      const preview = nodes.findIndex((n) => nodeTexts(n).includes("Design preview"));
      if (preview >= 0) {
        target("expand", nodes.slice(preview + 1).find((n) =>
          n.role === "AXButton" && label(n) === "Expand"));
      }
    }
  } else if (unseeded) {
    view.screen = "unseeded";
    view.question = typeof heading.value === "string" ? heading.value.trim() : "";
    target("inbox", button("Inbox"));
  } else if (!reader) {
    view.open = openInbox(state, nodes);
    const peek = buttons.find((n) => available(n) && matches(n, "Open Inbox"));
    if (!view.open.length && peek?.path) view.open = [press(peek.path)];
  }
  const area = controls.find((n) => n.role === "AXScrollArea");
  target("scroll", area);
  view.scrollHeight = area?.frame?.height ?? 0;
  return view;
}

type View = ReturnType<typeof observe>;

function facts(
  v: View, baseline: string[], baselineHeadings: string[], sent: boolean, expected: string | null,
) {
  const arrived = v.screen === "unseeded" && !!v.question && !!expected &&
    (expected === "row:" + v.question || expected.startsWith("row:" + v.question + ", "));
  return {
    baseline, baselineHeadings, sent, expected,
    screen: arrived ? expected : v.screen, empty: !v.query, searched: v.query === query,
    rows: v.rows,
    noMatches: v.noMatches, scope: v.scope, headings: v.headings,
    consistent: v.consistent,
    cobalt: v.cobalt, amber: v.amber, send: v.sendEnabled,
    inlineWeb: v.inlineWeb, raised: v.raised, settings: v.settings,
  };
}

type Facts = ReturnType<typeof facts>;
const isolated = (s: Facts, name: string) => s.screen === "inbox" && s.scope === name &&
  s.consistent && (
    (s.rows.length > 0 && s.headings.includes(name)) ||
    (name === "Reference" && s.noMatches && !s.rows.length)
  );
const results = {
  search: (s: Facts) => s.screen === "inbox" && s.searched && s.noMatches && !s.rows.length,
  reset: (s: Facts) => s.screen === "inbox" && s.empty && !s.noMatches &&
    s.baseline.length > 0 && s.rows.length >= s.baseline.length &&
    s.baseline.every((row) => s.rows.includes(row)),
  to_answer: (s: Facts) => isolated(s, "To answer"),
  answered: (s: Facts) => isolated(s, "Answered"),
  reference: (s: Facts) => isolated(s, "Reference"),
  all: (s: Facts) => s.screen === "inbox" && s.scope === "All" && s.consistent &&
    s.baseline.length > 0 && s.baselineHeadings.every((h) => s.headings.includes(h)) &&
    s.baseline.every((row) => s.rows.includes(row) ||
      (row === "disposable" && s.sent && s.rows.includes("history"))),
  cobalt: (s: Facts) => s.screen === "disposable" && s.cobalt && !s.amber && s.send,
  send: (s: Facts) => (s.screen === "receipt" && s.cobalt) || (s.expected
    ? s.screen === s.expected
    : s.screen === "inbox" && !s.rows.includes("disposable") &&
      (s.scope === "To answer" || s.rows.includes("history"))),
  expand: (s: Facts) => s.screen === "sheet",
  done: (s: Facts) => s.screen === "evidence",
  menu_inbox: (s: Facts) => s.screen === "inbox",
  menu_settings: (s: Facts) => s.screen === "settings",
  window_raise: (s: Facts) => s.screen === "settings" && s.raised,
  window_close: (s: Facts) => !s.settings,
};
type Phase = keyof typeof results;
const requiredPhases: Phase[] = [
  "search", "reset", "to_answer", "reference", "all", "expand", "done",
  "menu_inbox", "menu_settings", "window_raise", "window_close",
];
let pending: Phase | "" = "";
const completed = new Set<Phase>();
let previous: View | undefined;
let lastScreen = "";
let hasAnswers = false;
let sawDisposable = false;
let exploring = false;
let inboxKey = "";
let stale = 0;
let scanUp = false;
let sawTop = false;
let scannedOpen = false;
let baseline: string[] = [];
let baselineHeadings: string[] = [];
let openQueue: string[] = [];
let sentExpected: string | null = null;
let menuOrigin = "";
let background = false;
let pictured = false;
let inline = false;
let scrolled = false;
let history = false;
let returning = false;
let setup = false;

function triggerFor(v: View): Phase | "" {
  const p = v.paths;
  switch (v.screen) {
    case "menu":
      if (p.menu_inbox) return menuOrigin === "inbox" ? "" : "menu_inbox";
      return "menu_settings";
    case "inbox":
      if (v.query === query && p.clear) return "reset";
      if (p.field && !v.query && v.rows.length && v.scope === "All" && !completed.has("search")) {
        return "search";
      }
      break;
    case "filters":
      if (v.query) break;
      if (p.to_answer && !completed.has("to_answer")) return "to_answer";
      if (p.answered && hasAnswers && !completed.has("answered")) return "answered";
      if (p.reference && !completed.has("reference")) return "reference";
      if (p.all && v.scope && v.scope !== "All" && !completed.has("all")) return "all";
      break;
    case "settings":
      if (p.window && !completed.has("window_raise")) return "window_raise";
      if (p.window && (!completed.has("window_close") || setup)) return "window_close";
      break;
    case "disposable":
      if (v.amber) break;
      if (p.cobalt && !v.cobalt) return "cobalt";
      if (p.send && v.cobalt && completed.has("cobalt")) return "send";
      break;
    case "evidence":
      if (!completed.has("done") && p.expand && inline && pictured && background) return "expand";
      break;
    case "sheet":
      if (p.done && scrolled) return "done";
      break;
  }
  return "";
}

const controls = extract((raw: JSON) => {
  const view = observe(raw as MacAppState);
  const { screen } = view;
  if (screen === "filters") {
    view.query = previous?.query ?? "";
    view.scope = previous?.scope ?? "";
  }
  if (screen === "inbox" && view.scope !== "All") {
    view.consistent &&= view.headings.every((h) => h === view.scope) &&
      !(completed.has("send") && view.rows.includes("disposable"));
  }
  if (screen === "inbox" && view.queue.includes("disposable")) openQueue = view.queue;
  const expected = pending === "send" ? sentExpected : expectedNext(openQueue, "disposable");
  const state = facts(view, baseline, baselineHeadings, completed.has("send"), expected);
  if (pending && results[pending](state)) {
    completed.add(pending);
    pending = "";
  }
  if (!pending && screen === "inbox" && !view.query && view.scope === "All" && view.rows.length) {
    baseline = view.rows;
    baselineHeadings = view.headings;
  }
  if (screen === "inbox") hasAnswers ||= view.headings.includes("Answered");
  sawDisposable ||= screen === "disposable" || view.rows.includes("disposable");
  if (screen === "evidence") {
    background ||= view.token;
    pictured ||= view.image;
    inline ||= view.inlineWeb;
  }
  if (screen === "sheet" && previous?.screen === screen && previous.position &&
      view.position && previous.position !== view.position) scrolled = true;
  history ||= completed.has("send") && screen === "receipt" && view.cobalt &&
    lastScreen === "inbox";
  if (screen === "menu" && lastScreen !== "menu") menuOrigin = lastScreen;
  returning ||= screen === "chooser" && lastScreen === "other";
  setup ||= returning && screen === "inbox" && lastScreen === "chooser";
  if (screen !== "unknown") lastScreen = screen;
  previous = view;
  const moving = view.moving && screen !== "unknown" && screen !== "menu";
  const trigger = pending || moving ? "" : triggerFor(view);
  if (trigger === "send") sentExpected = expected;
  const waiting = !!pending || moving;
  pending ||= trigger;
  const cleanInbox = screen === "inbox" && !view.query && view.scope === "All";
  if (cleanInbox) {
    if (!view.paths.scroll || !view.scrollHeight) {
      sawTop = true;
      scannedOpen = true;
    }
    const key = JSON.stringify([view.headings, view.rows, Object.keys(view.paths).sort()]);
    if (!inboxKey) scanUp = !view.headings.includes("To answer");
    if (!pending && !view.moving && !exploring && inboxKey && key === inboxKey) {
      stale += 1;
      if (stale >= 2) {
        if (scanUp) sawTop = true;
        else if (sawTop) scannedOpen = true;
        scanUp = !scanUp;
        stale = 0;
      }
    } else {
      stale = 0;
    }
    if (view.headings.includes("To answer")) sawTop = true;
    if (sawTop && view.headings.includes("Answered")) scannedOpen = true;
    inboxKey = key;
  } else {
    inboxKey = "";
    stale = 0;
    if (!scannedOpen) sawTop = false;
  }
  const goalsDone = requiredPhases.every((phase) => completed.has(phase)) &&
    setup &&
    (sawDisposable || scannedOpen) &&
    (!sawDisposable || (completed.has("send") && history)) &&
    (!(hasAnswers || sawDisposable) || completed.has("answered"));
  exploring = (exploring || cleanInbox) && goalsDone;
  return {
    ...view, baseline, baselineHeadings, expected, trigger, waiting,
    completed: [...completed],
    background, pictured, inline, hasAnswers, history, returning, setup,
    sawDisposable, exploring, scanUp, sawTop, scannedOpen,
  };
}).named("controls").setStateKeyBehavior("excluded");
const surface = controls.map((v) => ({
  ...facts(v, v.baseline, v.baselineHeadings, v.completed.includes("send"), v.expected),
  trigger: v.trigger,
})).named("surface");

function transition(phase: Phase) {
  return always(now(() => surface.current.trigger === phase).implies(
    next(eventually(() => results[phase](surface.current)).within(5, "seconds")),
  ));
}

export const searchFilters = transition("search");
export const searchResets = transition("reset");
export const toAnswerIsolated = transition("to_answer");
export const answeredIsolated = transition("answered");
export const referenceIsolated = transition("reference");
export const filterScopeConsistent = always(() => {
  const s = surface.current;
  return s.screen !== "inbox" || !["To answer", "Answered", "Reference"].includes(s.scope) ||
    s.consistent;
});
export const allSectionsRestored = transition("all");
export const cobaltEnablesSend = transition("cobalt");
export const sendShowsReceipt = transition("send");
export const expandShowsBrief = transition("expand");
export const doneReturnsToCard = transition("done");
export const menuOpensInbox = transition("menu_inbox");
export const menuOpensSettings = transition("menu_settings");
export const settingsRaised = transition("window_raise");
export const settingsClosed = transition("window_close");

const wait = { Wait: {} };
const pageScroll = (path: string, height: number, up: boolean) =>
  ({ Scroll: { path, deltaY: up ? height : -height } });
const isPriorityOne = (v: typeof controls.current) =>
  v.waiting || v.trigger !== "" ||
  v.screen === "unknown" || v.screen === "menu" || v.screen === "sheet";
const rowGoals = ["disposable", "history", "evidence", "review", "walkthrough"];
const readerRevisit = ["review", "walkthrough", "evidence", "history"];
const scrollScreens = ["inbox", "settings", "chooser", "other"];

const goals = actions((): ActionTemplate[] => {
  const v = controls.current;
  const p = v.paths;
  if (v.waiting) return [wait];
  switch (v.trigger) {
    case "search": return [{ TypeText: { path: p.field, text: query } }];
    case "reset": return [press(p.clear)];
    case "window_raise": return [{ RaiseWindow: { path: p.window } }];
    case "window_close": return [{ CloseWindow: { path: p.window } }];
    case "": break;
    default: return [press(p[v.trigger])];
  }
  const needs = (phase: Phase) => !v.completed.includes(phase);
  if (v.screen === "unknown") {
    if (p.file && v.isTarget && (!v.open.length || needs("menu_inbox"))) return [press(p.file)];
    return v.open.length ? v.open : [wait];
  }
  if (v.screen === "menu") return ["Escape"];
  if (v.screen === "sheet") {
    return p.web && v.webHeight
      ? [scroll({ path: p.web, height: v.webHeight, up: false })] : [wait];
  }
  const choose = (name: string) => p[name] ? [press(p[name])] :
    v.offscreen[name] ? [scroll(v.offscreen[name])] : [wait];
  const back = needs("menu_inbox") && p.file ? "file" : "inbox";
  switch (v.screen) {
    case "inbox": {
      if (v.query) return p.clear ? choose("clear") : p.field ? [set(p.field, "")] : [wait];
      if (v.scope !== "All") return choose(needs("all") ? "filters" : "clear");
      const names: string[] = [];
      if (needs("search")) names.push("search");
      if (needs("to_answer") || needs("reference") || (needs("answered") && v.hasAnswers)) {
        names.push("filters");
      }
      if (v.sawDisposable && needs("send")) names.push("disposable");
      if (v.sawDisposable && !v.history && !needs("send")) names.push("history");
      if (needs("done")) names.push("evidence");
      if (needs("menu_settings")) names.push(p.app ? "app" : "settings");
      else if (!v.setup && !needs("window_close")) names.push("settings");
      if (needs("menu_inbox") && p.file &&
          !names.some((k) => ["disposable", "history", "evidence"].includes(k))) {
        const reader = readerRevisit.find((k) => p[k] || v.offscreen[k]);
        names.push(reader ?? "review");
      }
      const options = names.filter((k) => p[k]).map((k) => press(p[k]));
      if (options.length) return options;
      const hidden = names.find((k) => v.offscreen[k]);
      if (hidden) return [scroll(v.offscreen[hidden])];
      if (names.some((k) => rowGoals.includes(k)) && p.scroll && v.scrollHeight) {
        return [pageScroll(p.scroll, v.scrollHeight, v.scanUp)];
      }
      if (!names.length && !v.sawDisposable && !v.scannedOpen && p.scroll && v.scrollHeight) {
        return [pageScroll(p.scroll, v.scrollHeight, !v.sawTop)];
      }
      return [wait];
    }
    case "filters": return ["Escape"];
    case "settings": return choose("setup");
    case "chooser": return choose(v.returning ? "inbox" : "other");
    case "other": return choose("back");
    case "disposable":
      if (v.amber) return choose("inbox");
      if (v.cobalt) return choose(needs("cobalt") ? "cobalt" : "send");
      return v.offscreen.cobalt ? choose("cobalt") : [wait];
    case "receipt":
    case "unseeded":
    case "walkthrough":
    case "review": return choose(back);
    case "evidence":
      if (!needs("done")) return choose(back);
      if (v.loading) return [wait];
      if (!v.background && !v.backgroundOpen && (p.background || v.offscreen.background)) {
        return choose("background");
      }
      if (!v.background && v.offscreen.background) return [scroll(v.offscreen.background)];
      if (v.offscreen.expand && (!v.inline || (v.pictured && v.background))) {
        return choose("expand");
      }
      return p.scroll && v.scrollHeight
        ? [scroll({ path: p.scroll, height: v.scrollHeight, up: !v.pictured })] : [wait];
    default:
      return v.open.length ? v.open : [wait];
  }
}).when(() => !controls.current.exploring || isPriorityOne(controls.current));

const explore = actions((): ActionTemplate[] => {
  const v = controls.current;
  const p = v.paths;
  const out: ActionTemplate[] = [];
  const add = (...names: string[]) => {
    for (const name of names) if (p[name]) out.push(press(p[name]));
  };
  switch (v.screen) {
    case "inbox":
      add("search", "filters", "settings", "clear", "evidence", "history", "walkthrough", "review");
      if (v.isTarget && v.listFocused) {
        for (const key of ["down", "up"]) out.push({ Key: { key } });
        if (v.seededSelection) out.push({ Key: { key: "return" } });
      }
      if (v.isTarget) out.push(command("r"));
      break;
    case "filters":
      add(...Object.keys(sections));
      out.push("Escape");
      break;
    case "settings": add("setup"); break;
    case "chooser": add("inbox", "other"); break;
    case "other": add("inbox", "back"); break;
    case "evidence": add("inbox"); break;
    case "disposable":
      if (!v.cobalt || v.completed.includes("send")) add("inbox");
      break;
    case "receipt":
    case "unseeded":
    case "walkthrough":
    case "review": add("inbox"); break;
  }
  if (scrollScreens.includes(v.screen) && p.scroll && v.scrollHeight) {
    for (const up of [true, false]) {
      out.push(scroll({ path: p.scroll, height: v.scrollHeight, up }));
    }
  }
  return out.length ? out : [wait];
});
const queries = weighted([
  [1, string({ Regexp: "[[:alpha:]]+" })],
  [1, ""], [1, " "], [1, "bars"], [1, "disposable"], [1, "レビュー"],
]).flatMap((text): ActionTemplate[] => {
  const path = controls.current.paths.field;
  return [{ SetValue: { path, value: text } }, { TypeText: { path, text } }];
}).when(() => !!controls.current.paths.field);
const exploration = weighted([[1, explore], [1, queries]]).when(() => {
  const v = controls.current;
  return v.exploring && !isPriorityOne(v);
});

export const meatboxMacActions = weighted([[4, goals], [1, exploration]]);
