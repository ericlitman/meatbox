import { always, eventually, extract, next, now, type JSON } from "@antithesishq/bombadil";
import { actions, string, weighted, type ActionTemplate } from "@antithesishq/bombadil/external";
import {
  activeWindow, available, command, discoverChaosControls, focusRecovers as checkFocus, label,
  loadError, matches, menuItem, nodeTexts, openInbox, press, recoverFocus, scroll, set, targets,
  tree, visibleWindows, type AxNode, type MacAppState,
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

const uncountedRow = /(?:^|, | {3})(?:Update required|Snoozed|Muted)(?:$|, | {3})/;

function countedRow(text: string) {
  return !uncountedRow.test(text);
}

function expectedNext(queue: string[], answered: string) {
  const index = queue.indexOf(answered);
  if (index < 0) return null;
  const at = index + 1;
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
    isTarget: state.foregroundApp?.isTarget === true,
    foregroundBundleId: state.foregroundApp?.bundleId ?? "",
    chaosControls: discoverChaosControls(state, {
      excludeLabels: ["Record cobalt", "Record amber"],
    }),
    inlineWeb: false, loading: false,
    screen: "unknown", paths, offscreen, query: "", token: false, backgroundOpen: false,
    image: false, cobalt: false, amber: false, sendEnabled: false, position: "",
    listFocused: false,
    seededSelection: false, rows: [] as string[], queue: [] as string[], headings: [] as string[],
    queueKnown: false, projectScope: "", scope: "", tag: "", question: "", closed: false,
    noMatches: false, consistent: true,
    settings: (state.windows ?? []).some((w) => w.title === "Settings"), raised: false,
    moving: buttons.some((n) => n.help === "Open Meatbox"), webHeight: 0, scrollHeight: 0,
    recover: recoverFocus(state, state.foregroundApp?.isTarget !== true),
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
    const onScreenWindows = visibleWindows(state).filter((w) => w.onScreen !== false);
    view.closed = state.running === true && state.responsive === true && !modal &&
      !state.actionError && !state.systemAlerts?.length && onScreenWindows.length === 0;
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
    view.screen = "dialog";
    if (web && button("Done")) {
      view.screen = "sheet";
      target("done", button("Done"));
    }
    return view;
  }

  const menu = nodes.find((n) => n.role === "AXMenu" && n.onScreen !== false);
  if (menu) {
    view.screen = "popup";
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
    const filterParts = typeof scope === "string" ? scope.split(" · ") : [];
    view.scope = filterParts[0] ?? "";
    view.projectScope = filterParts[1] ?? "All projects";
    view.noMatches = texts.includes("No matches");
    target("search", buttons.find((n) => label(n) === "Search" || n.help === "Search (⌘F)"));
    target("field", search);
    view.query = typeof search?.value === "string" ? search.value : "";
    let section = "";
    let rowIndex = -1;
    let firstVisible = -1;
    let lastVisible = -1;
    const named: [string, AxNode, number][] = [];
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
      rowIndex += 1;
      if (row.onScreen === true && row.frame && row.frame.width > 0 && row.frame.height > 0) {
        if (firstVisible < 0) firstVisible = rowIndex;
        lastVisible = rowIndex;
      }
      const text = label(row);
      const tag = text.match(tagged)?.[1];
      const status = text.match(/, (To answer|Answered|Reference)(?:, |$)/)?.[1] ??
        (text.includes("Saved · Waiting for agent") ? "Answered" : "");
      const answered = (section || status) === "Answered" && (!status || status === "Answered");
      const name = !tag ? Object.entries(questions).find(([, q]) => matches(row, q))?.[0]
        : !answered ? "disposable" : tag === currentTag ? "history" : undefined;
      view.rows.push(name ?? (answered ? "prior" : "row:" + text));
      if (section === "To answer" && countedRow(text)) view.queue.push(name ?? "row:" + text);
      view.consistent &&= !!section && (!status || status === section) &&
        (!name || section === (name === "history" ? "Answered" : "To answer"));
      if (name) {
        named.push([name, row, rowIndex]);
        view.seededSelection ||= !!row.selected || !!n.selected;
      }
    }
    for (const [name, row, index] of named) {
      const above = firstVisible < 0 ? undefined : index < firstVisible ? true
        : index > lastVisible ? false : undefined;
      if (!paths[name] && !offscreen[name]) target(name, row, above);
    }
    view.listFocused = !search?.focused && controls.some((n) =>
      n.focused && ["AXList", "AXOutline", "AXTable"].includes(n.role ?? ""));
    view.queueKnown = !view.query && (view.scope === "All" || view.scope === "To answer") &&
      view.projectScope === "All projects";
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
  const onScreenWindows = visibleWindows(state).filter((w) => w.onScreen !== false);
  const hasPill = nodes.some((n) => n.help === "Open Meatbox" && available(n));
  const hasPeek = nodes.some((n) => label(n).startsWith("Open Inbox, ") && available(n));
  const healthy = state.running === true && state.responsive === true && !modal &&
    !state.actionError && !state.systemAlerts?.length;
  view.closed = healthy && (onScreenWindows.length === 0 ||
    (onScreenWindows.length === 1 && root === onScreenWindows[0] && !inbox && !reader &&
      !settings && !chooser && !other && !unseeded && (hasPill || hasPeek)));
  return view;
}

type View = ReturnType<typeof observe>;

function facts(
  v: View, baseline: string[], baselineHeadings: string[], sent: boolean, expected: string | null,
) {
  const arrived = v.screen === "unseeded" && !!v.question && !!expected &&
    (expected === "row:" + v.question || expected.startsWith("row:" + v.question + ", "));
  return {
    baseline, baselineHeadings, sent, expected, queueKnown, closed: v.closed,
    isTarget: v.isTarget,
    foregroundBundleId: v.foregroundBundleId,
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
    : s.queueKnown && s.closed),
  expand: (s: Facts) => s.screen === "sheet",
  done: (s: Facts) => s.screen === "evidence",
  menu_inbox: (s: Facts) => s.screen === "inbox",
  menu_settings: (s: Facts) => s.screen === "settings",
  window_raise: (s: Facts) => s.screen === "settings" && s.raised,
  window_close: (s: Facts) => !s.settings,
};
type Phase = keyof typeof results;
const setupSteps = ["settings>chooser", "chooser>other", "other>chooser", "chooser>inbox"];
let pending: Phase | "" = "";
const completed = new Set<Phase>();
let previous: View | undefined;
let hasAnswers = false;
let sawDisposable = false;
let baseline: string[] = [];
let baselineHeadings: string[] = [];
let openQueue: string[] = [];
let unfilteredOpenQueue: string[] = [];
let queueKnown = false;
let sentExpected: string | null = null;
let menuOrigin = "";
let background = false;
let pictured = false;
let inline = false;
let scrolled = false;
let history = false;
let setupStep = 0;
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
      if (p.window && !completed.has("window_close")) return "window_close";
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

function track(view: View) {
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
  if (screen === "inbox" && view.queueKnown) {
    queueKnown = true;
    unfilteredOpenQueue = view.queue;
  }
  view.queueKnown ||= queueKnown;
  const expected = pending === "send" ? sentExpected :
    expectedNext(openQueue, "disposable") ?? expectedNext(unfilteredOpenQueue, "disposable");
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
    previous?.screen === "inbox";
  if (screen === "menu" && previous?.screen !== "menu") menuOrigin = previous?.screen ?? "";
  if (previous && screen !== previous.screen && screen !== "unknown") {
    setupStep = setupSteps[setupStep] === `${previous.screen}>${screen}` ? setupStep + 1 : 0;
    if (setupStep === setupSteps.length) {
      setup = true;
      setupStep = 0;
    }
  }
  const returning = setupStep === 3;
  previous = view;
  const moving = view.moving && screen !== "unknown" && screen !== "menu";
  const trigger = !view.isTarget || pending || moving ? "" : triggerFor(view);
  if (trigger === "send") sentExpected = expected;
  const waiting = !!pending || moving;
  pending ||= trigger;
  return {
    ...view, baseline, baselineHeadings, expected, trigger, waiting,
    completed: [...completed],
    background, pictured, inline, hasAnswers, history, returning, setup, sawDisposable,
  };
}

type Controls = ReturnType<typeof track>;
const controls = extract((raw: JSON) => {
  const view = track(observe(raw as MacAppState));
  return { ...view, exploring: idle(view) };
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

export const focusRecovers = checkFocus(() => !surface.current.isTarget);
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
const isPriorityOne = (v: Controls) =>
  !v.isTarget || v.waiting || v.trigger !== "" ||
  v.screen === "unknown" || v.screen === "menu" || v.screen === "sheet";
const readerRevisit = ["review", "walkthrough", "evidence", "history"];
const scrollScreens = ["inbox", "settings", "chooser", "other"];

function inboxGoals(v: Controls) {
  const p = v.paths;
  const needs = (phase: Phase) => !v.completed.includes(phase);
  const names: string[] = [];
  if (needs("search")) names.push("search");
  if (needs("reset") && v.query === query) names.push("clear");
  if (needs("to_answer") || needs("reference") || (v.scope !== "All" && needs("all")) ||
      (needs("answered") && v.hasAnswers)) {
    names.push("filters");
  }
  if (v.sawDisposable && needs("send")) names.push("disposable");
  if (v.sawDisposable && !v.history && !needs("send")) names.push("history");
  if (needs("done") || needs("expand")) names.push("evidence");
  if (needs("menu_settings") || needs("window_raise") || needs("window_close")) {
    names.push(p.app ? "app" : "settings");
  } else if (!v.setup) {
    names.push("settings");
  }
  const reading = names.some((k) => ["disposable", "history", "evidence"].includes(k));
  if (needs("menu_inbox") && !reading) {
    if (p.file) {
      const reader = readerRevisit.find((k) => p[k] || v.offscreen[k]);
      names.push(reader ?? "review");
    } else if (!names.includes("settings")) {
      names.push("settings");
    }
  }
  return names;
}

const idle = (v: Controls) => !isPriorityOne(v) && inboxGoals(v).length === 0;

const goals = actions((): ActionTemplate[] => {
  const v = controls.current;
  const p = v.paths;
  if (!v.isTarget) return v.recover;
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
    if (p.file && (!v.open.length || needs("menu_inbox"))) return [press(p.file)];
    return v.open.length ? v.open : [wait];
  }
  if (["menu", "popup", "dialog"].includes(v.screen)) return ["Escape"];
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
      const names = inboxGoals(v);
      const options = names.filter((k) => p[k]).map((k) => press(p[k]));
      if (options.length) return options;
      const hidden = names.find((k) => v.offscreen[k]);
      return hidden ? [scroll(v.offscreen[hidden])] : [wait];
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
      if (!v.background && v.backgroundOpen && p.scroll && v.scrollHeight) {
        return [scroll({ path: p.scroll, height: v.scrollHeight, up: false })];
      }
      if (v.offscreen.expand && (!v.inline || (v.pictured && v.background))) {
        return choose("expand");
      }
      return p.scroll && v.scrollHeight
        ? [scroll({ path: p.scroll, height: v.scrollHeight, up: !v.pictured })] : [wait];
    default:
      return v.open.length ? v.open : [wait];
  }
}).when(() => !controls.current.exploring);

const explore = actions((): ActionTemplate[] => {
  const v = controls.current;
  const p = v.paths;
  const out: ActionTemplate[] = v.chaosControls.map((c) => press(c.path));
  if (v.screen === "inbox") {
    if (v.listFocused) {
      for (const key of ["down", "up"]) out.push({ Key: { key } });
      if (v.seededSelection) out.push({ Key: { key: "return" } });
    }
    out.push(command("r"));
  }
  if (["filters", "popup", "dialog"].includes(v.screen)) out.push("Escape");
  if (v.screen === "settings") out.push(command("w"));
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
const exploration = weighted([[1, explore], [1, queries]]).when(() => controls.current.exploring);

export const meatboxMacActions = weighted([[4, goals], [1, exploration]]);
