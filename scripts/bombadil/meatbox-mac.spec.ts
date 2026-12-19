import { extract, type JSON } from "@antithesishq/bombadil";
import { actions, weighted, type ActionTemplate } from "@antithesishq/bombadil/external";
import {
  activeWindow, available, command, label, loadError, nodeTexts, openInbox, press, tree,
  type AxNode, type MacAppState,
} from "./meatbox-mac.ts";
export {
  staysRunning, staysResponsive, noCrashes, noHangs, noUnexpectedSystemAlerts, noFatalLogs,
} from "./meatbox-mac.ts";

export const noInboxLoadError = loadError(/couldn['’]t load inbox|server update required/i);

const questions = {
  walkthrough: "Should we label the bars in the sample chart?",
  review: "Review the synthetic release checklist before publishing?",
  evidence: "Inspect the synthetic layout proof?",
  disposable: "Record the disposable Bombadil answer?",
};
const filters = [
  "All sections", "To answer", "Waiting", "Answered", "Reference",
  "All projects", "Local", "Clear filters",
];
const image = "Bombadil evidence image with three blue bars";
const syncError = /couldn['’]t|server update required|offline|can’t reach|disconnected|try again/i;
const answerError = /not sent|failed|error|read only|update answer|changed while sending/i;

function matches(node: AxNode, text: string) {
  return [node.title, node.description].some((s) => s === text || s?.startsWith(text + ", "));
}

function webPosition(web: AxNode, viewport: AxNode = web) {
  return tree(web).flatMap((node) => {
    const heading = nodeTexts(node).find((t) => /^Synthetic Layout Proof (Top|Bottom)$/.test(t));
    if (!heading) return [];
    const y = node.frame && viewport.frame ? node.frame.y - viewport.frame.y : null;
    return [{ heading, y, visible: node.onScreen === true }];
  });
}

function observe(state: MacAppState, previous: string) {
  const { root, modal } = activeWindow(state);
  const nodes = root ? tree(root) : [];
  const controls = nodes.filter(available);
  const buttons = controls.filter((n) => n.role === "AXButton");
  const button = (text: string) => buttons.find((n) => label(n) === text);
  const texts = nodes.flatMap(nodeTexts);
  const visible = nodes.filter((n) => n.onScreen === true).flatMap(nodeTexts);
  const paths: Record<string, string> = {};
  const target = (key: string, node?: AxNode) => {
    if (node?.path) paths[key] = node.path;
  };
  const view = {
    isTarget: state.foregroundApp?.isTarget === true, inlineWeb: false, loading: false,
    screen: "unknown", paths, query: "", token: false, backgroundOpen: false, image: false,
    cobalt: false, position: "", listFocused: false, seededSelection: false,
    open: [] as ActionTemplate[],
  };
  if (!root) {
    if (!modal) view.open = openInbox(state, nodes);
    return view;
  }

  const web = controls.find((n) => n.role === "AXWebArea" && n.onScreen === true &&
    webPosition(n).length > 0);
  if (web) {
    const viewport = controls.filter((n) => n.role === "AXScrollArea" && tree(n).includes(web)).at(-1);
    view.position = JSON.stringify(webPosition(web, viewport ?? web));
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
    if (!["inbox", "filters", "more"].includes(previous)) return view;
    const items = tree(menu).filter((n) => n.role === "AXMenuItem" && available(n));
    const settings = items.find((n) => label(n) === "Settings");
    if (items.some((n) => label(n) === "All sections" || label(n) === "All projects")) {
      view.screen = "filters";
      for (const item of items) if (filters.includes(label(item))) target(label(item), item);
    } else if (settings) {
      view.screen = "more";
      target("settings", settings);
    }
    return view;
  }

  const chooser = texts.includes("Set up Meatbox") || texts.includes("Choose your Meatbox server");
  const other = texts.includes("Server on another host") || texts.includes("Servers found");
  const readers = Object.entries(questions).filter(([, q]) =>
    nodes.some((n) => ["AXStaticText", "AXHeading"].includes(n.role ?? "") &&
      nodeTexts(n).includes(q)),
  );
  const filter = controls.find((n) =>
    ["AXMenuButton", "AXPopUpButton", "AXButton"].includes(n.role ?? "") &&
    (label(n) === "Filters" || n.help?.startsWith("Filters:")),
  );
  const search = controls.find((n) => n.role === "AXSearchField" ||
    (n.role === "AXTextField" && [n.title, n.description, n.placeholder].includes("Search")));
  const inbox = !!filter || (!!search && texts.includes("Inbox") && !button("Inbox"));
  const settings = root.title === "Settings";
  const reader = button("Inbox") && readers.length > 0;
  if ([settings, chooser, other, inbox, reader].filter(Boolean).length > 1) return view;
  if (settings) {
    view.screen = "settings";
    target("setup", button("Continue setup"));
    controls.forEach((n, i) => {
      if (n.role === "AXDisclosureTriangle" || (n.role === "AXButton" && label(n) === "Refresh")
        || (["AXCheckBox", "AXSwitch"].includes(n.role ?? "") && label(n) === "Preview on hover")) {
        target("setting" + i, n);
      }
    });
  } else if (inbox) {
    view.screen = "inbox";
    target("filters", filter);
    target("more", controls.find((n) =>
      ["AXMenuButton", "AXPopUpButton", "AXButton"].includes(n.role ?? "") &&
      (label(n) === "More" || n.help === "More")));
    target("clear", button("Clear filters"));
    target("search", buttons.find((n) => label(n) === "Search" || n.help === "Search (⌘F)"));
    target("field", search);
    view.query = typeof search?.value === "string" ? search.value : "";
    let submittedSection = false;
    for (const n of nodes) {
      const texts = nodeTexts(n);
      if (texts.includes("Waiting") || texts.includes("Answered")) submittedSection = true;
      if (texts.includes("To answer") || texts.includes("Reference")) submittedSection = false;
      if (!available(n) || !["AXRow", "AXCell", "AXButton"].includes(n.role ?? "")) continue;
      for (const [key, q] of Object.entries(questions)) {
        if (!matches(n, q)) continue;
        const history = key === "disposable" && (submittedSection ||
          /\bAnswered\b|Saved · Waiting for agent/.test(label(n)));
        const name = history ? "history" : key;
        if (!paths[name]) target(name, n);
        view.seededSelection ||= !!n.selected;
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
      if (visible.includes("Your answer")) {
        view.screen = "receipt";
        const answer = visible.slice(visible.indexOf("Your answer") + 1);
        const options = answer.indexOf("Options");
        const chosen = options < 0 ? answer : answer.slice(0, options);
        view.cobalt = chosen.includes("Record cobalt") && !chosen.includes("Record amber");
      } else if (cobalt && amber && !nodes.some((n) => n.role === "AXAlert")
          && !texts.some((t) => syncError.test(t) || answerError.test(t))
          && !state.actionError && !state.systemAlerts?.length) {
        target("cobalt", cobalt);
        view.cobalt = cobalt.selected === true && !amber.selected;
        if (!amber.selected) {
          target("send", buttons.find((n) => label(n) === "Send" && n.enabled === true));
        }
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
      target("background", controls.find((n) =>
        (n.role === "AXDisclosureTriangle" || n.role === "AXButton") && label(n) === "Background"));
      const preview = nodes.findIndex((n) => nodeTexts(n).includes("Design preview"));
      if (preview >= 0) {
        target("expand", nodes.slice(preview + 1).find((n) =>
          available(n) && n.role === "AXButton" && label(n) === "Expand"));
      }
    }
  } else if (!reader) {
    view.open = openInbox(state, nodes);
  }
  target("scroll", controls.find((n) => n.role === "AXScrollArea"));
  return view;
}

type View = ReturnType<typeof observe>;
let last: View | undefined;
let known = "";
let searched = false;
let filtered = false;
let background = false;
let pictured = false;
let sawInlineWeb = false;
let scrolled = false;
let expanded = false;
let history = false;
let returning = false;
let setup = false;
let selected = false;

const surface = extract((raw: JSON) => {
  const state = raw as MacAppState;
  const view = observe(state, known);
  const { screen } = view;
  if (screen !== "unknown") known = screen;
  const before = last;
  last = view;
  sawInlineWeb ||= view.inlineWeb;
  if (!state.actionError && before) {
    searched ||= before.screen === "inbox" && !!before.paths.field && !!view.query;
    filtered ||= before.screen === "inbox" && screen === "filters";
    if (screen === "evidence") {
      background ||= before.screen === "evidence" && !before.token && view.token;
      pictured ||= view.image;
      expanded ||= before.screen === "sheet";
    }
    scrolled ||= screen === "sheet" && before.screen === screen && !!before.position &&
      before.position !== view.position;
    history ||= before.screen === "inbox" && !!before.paths.history && screen === "receipt" &&
      view.cobalt;
    returning ||= before.screen === "other" && screen === "chooser";
    setup ||= returning && before.screen === "chooser" && screen === "inbox";
  }
  selected = screen === "disposable" && before?.screen === "disposable" &&
    !!before.paths.cobalt && !state.actionError && (view.cobalt ||
      (!!view.paths.send && (!before.paths.send || selected)));
  return { ...view, selected, searched, filtered, background, pictured, sawInlineWeb, scrolled,
    expanded, history, returning, setup };
}).named("surface");

const scroll = (path: string, deltaY: number) => ({ Scroll: { path, deltaY } });
const set = (path: string, value: string) => ({ SetValue: { path, value } });

const directed = actions((): ActionTemplate[] => {
  const v = surface.current;
  const p = v.paths;
  const choose = (path: string) => path ? [press(path)] : [{ Wait: {} }];
  switch (v.screen) {
    case "inbox":
      if (p.clear) return choose(p.clear);
      if (!v.searched) return p.field ? [set(p.field, "disposable")] : choose(p.search);
      if (p.disposable) return choose(p.disposable);
      if (v.query && p.field) return [set(p.field, "")];
      if (!v.history) {
        if (p.history) return choose(p.history);
        if (p.scroll) return [scroll(p.scroll, -900)];
      }
      if (!v.filtered) return choose(p.filters);
      if (!v.expanded) {
        if (p.evidence) return choose(p.evidence);
        if (p.scroll) return [scroll(p.scroll, 900)];
      }
      if (v.isTarget) return [command(",")];
      return p.more ? choose(p.more) : ["Activate"];
    case "more": return choose(p.settings);
    case "filters": return p["All sections"] ? choose(p["All sections"]) : ["Escape"];
    case "settings": return choose(p.setup);
    case "chooser": return choose(v.returning ? p.inbox : p.other);
    case "other": return choose(p.back);
    case "disposable": return choose(v.selected && p.send ? p.send : p.cobalt);
    case "receipt": return choose(p.inbox);
    case "evidence": {
      if (v.expanded) return choose(p.inbox);
      if (v.loading) return [{ Wait: {} }];
      if (!v.background && !v.backgroundOpen && p.background) return choose(p.background);
      const ready = v.sawInlineWeb && v.pictured && v.background;
      if (ready && p.expand) return choose(p.expand);
      return p.scroll ? [scroll(p.scroll, ready ? 480 : -480)] : [{ Wait: {} }];
    }
    case "sheet":
      return v.scrolled ? choose(p.done) : [scroll(p.web, -240)];
    case "walkthrough":
    case "review": return choose(p.inbox);
    default: return v.open.length ? v.open : [{ Wait: {} }];
  }
});

const explore = actions((): ActionTemplate[] => {
  const v = surface.current;
  const p = v.paths;
  const out: ActionTemplate[] = [];
  const add = (...names: string[]) => {
    for (const name of names) if (p[name]) out.push(press(p[name]));
  };
  switch (v.screen) {
    case "inbox":
      add("search", "filters", "clear", "evidence", "history", "walkthrough", "review");
      if (p.field) {
        for (const q of ["", "bars", "review", "zzzz-no-match"]) out.push(set(p.field, q));
      }
      if (v.isTarget && v.listFocused) {
        for (const key of ["down", "up"]) out.push({ Key: { key } });
        if (v.seededSelection) out.push({ Key: { key: "return" } });
      }
      if (v.isTarget) out.push(command("r"), command(","));
      break;
    case "filters": add(...filters); break;
    case "settings": add(...Object.keys(p).filter((key) => key.startsWith("setting"))); break;
    case "chooser": add("inbox", "other"); break;
    case "other": add("inbox", "back"); break;
    case "evidence": add("inbox", "expand", "background"); break;
    case "disposable": add("inbox"); break;
    case "sheet": add("done"); break;
    case "walkthrough":
    case "review":
      if (v.isTarget) out.push("Escape");
      else add("inbox");
      break;
  }
  if (["other", "evidence", "receipt", "walkthrough", "review"].includes(v.screen) && p.scroll) {
    out.push(scroll(p.scroll, -240), scroll(p.scroll, 240));
  }
  if (["sheet", "evidence"].includes(v.screen) && p.web) {
    out.push(scroll(p.web, -240), scroll(p.web, 240));
  }
  return out;
}).when(() => surface.current.setup);

export const meatboxMacActions = weighted([[1, directed], [4, explore]]);
