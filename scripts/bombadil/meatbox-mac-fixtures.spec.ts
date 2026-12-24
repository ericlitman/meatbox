import { always, extract, type JSON } from "@antithesishq/bombadil";
import { actions, type ActionTemplate } from "@antithesishq/bombadil/external";
import {
  activeWindow, available, command, discoverChaosControls, focusRecovers as checkFocus, label,
  matches, needsActivation, nodeTexts, openInbox, press, recoverFocus, scroll, set, targets, tree,
  visibleWindows, type AxNode, type MacAppState,
} from "./meatbox-mac.ts";
export {
  staysRunning, staysResponsive, noCrashes, noHangs, noUnexpectedSystemAlerts, noFatalLogs,
  noActionErrors, noTreeTruncation,
} from "./meatbox-mac.ts";

const questions: Record<string, string> = {
  cover: "Which palette should we use for the cover?",
  legacy: "Approve the archival proof?",
  choice: "Check the literal HTML source?",
  clarify: "Clarify the print deadline?",
  response: "What should the caption say?",
  artifact: "What changed in the field notes?",
  permission: "Approve the eight takes?",
  subset: "Which estimates should we recheck?",
  rank: "Which variants do you prefer?",
  rate: "Rate each clip independently.",
  build_check: "Does the index open on the phone?",
};
const rows = {
  ...questions, permission: "Recording", subset: "At most 88.10 GiB", rank: "Blind review",
  rate: "Clips", unsupported: "署名",
  artifact: "Field notes from the north coast after the first survey of all seven observation " +
    "sites and the return trip through the harbor",
};
const sections = ["To answer", "Answered", "Reference"];
const coverChoices = ["Coastal Light · Recommended", "Coastal Light", "Orchard", "Night ferry"];
const primary: Record<string, string> = {
  choice: "Send", legacy: "Send", cover: "Send", clarify: "Send", response: "Send",
  question: "Send Question", permission: "Decline", subset: "Recheck selection",
  rank: "Send ranking", rate: "Send ratings", build_check: "Approve build",
};
const submissions = new Set([...Object.values(primary), "Review & authorize", "Update answer",
  "Request changes", "Reject build", "Submit as later", "Stop early with feedback"]);
const finished = new Set<string>();
let selecting = false;
let inspected = false;
let reviewed = false;
let sampleA = false;
let played = false;
const hoverWaitLimit = 4;
const hoverAttemptLimit = 2;
const handoffWaitLimit = 4;
let hover: "park" | "close" | "settle" | "enter" | "wait" | "step" | "done" |
  "missed" = "park";
let hoverWaits = 0;
let hoverAttempts = 0;
let raising = false;
let closing = false;
let talkTriggered = false;
let handoffWaits = 0;
let exploring = false;

function observe(state: MacAppState) {
  const isTarget = state.foregroundApp?.isTarget ?? null;
  const windows = visibleWindows(state);
  const all = windows.flatMap(tree);
  const { root, modal } = activeWindow(state);
  const nodes = root ? tree(root) : [];
  const texts = nodes.flatMap(nodeTexts);
  const buttons = nodes.filter((n) => n.role === "AXButton");
  const button = (name: string) => buttons.find((n) => label(n) === name);
  const enabled = (n?: AxNode) => !!n && n.enabled !== false;
  const headings = nodes.filter((n) => n.role === "AXHeading").flatMap(nodeTexts);
  const reader = Object.keys(questions).find((k) => headings.includes(questions[k]));
  const menu = nodes.find((n) => n.role === "AXMenu" && n.onScreen !== false);
  const header = nodes.some((n) => ["AXStaticText", "AXHeading"].includes(n.role ?? "") &&
    nodeTexts(n).includes("Meatbox"));
  let card = reader ?? "unknown";
  if (modal) {
    if (texts.includes("Couldn’t open the conversation") ||
        state.alert?.title === "Couldn’t open the conversation") {
      card = "conversation_unavailable";
    } else if (texts.includes("Upgrade to support schema version 2.")) card = "unsupported";
    else if (button("Send Question")) card = "question";
    else if (button("Cancel") && buttons.some((n) => label(n).startsWith("Authorize"))) {
      card = "confirm";
      reviewed = true;
    } else if (button("Done") && nodes.some((n) =>
      n.role === "AXImage" && nodeTexts(n).includes("Coastal Light"))) {
      card = "inspect";
      inspected = true;
    } else card = "unknown";
  } else if (menu) card = "menu";
  else if (!reader && header && !button("Inbox")) card = "inbox";

  const receipt = headings.includes("Your answer") && texts.includes("Agent received");
  const section = texts.slice(texts.indexOf("Your answer")).filter((t) => t !== "Your answer");
  const end = section.findIndex((t) => headings.includes(t));
  const facts = receipt ? section.slice(0, end < 0 ? undefined : end) : [];
  const answer = facts[0] ?? "";
  const corrected = answer === "Sunrise";
  const asked = headings.includes("Your question") && texts.includes("When is print due?");
  const correcting = !!button("Update answer");
  const submit = button(correcting ? "Update answer" : primary[card]);
  const field = nodes.find((n) => n.role === "AXTextField" && (
    n.placeholder === "Observed build" || n.placeholder === "Question" || matches(n, "Note")
  ));
  const value = typeof field?.value === "string" ? field.value.trim() : "";
  const picker = nodes.find((n) => n.role === "AXPopUpButton");
  const selected = !!button("Approve")?.selected || !!button("Reject")?.selected;
  const checked = nodes.find((n) => n.role === "AXCheckBox");
  const chosen = checked?.checked === true || Number(checked?.value) === 1;
  const ranked = texts.includes("1. Blind Study · Sample A");
  const rated = !!button("Clear")?.selected;
  const passed = picker?.value === "Pass";
  const feedback = nodes.some((n) => n.role === "AXTextField" && matches(n, "Feedback") &&
    typeof n.value === "string" && n.value.trim() !== "");
  const incomplete = !receipt && (
    (["choice", "legacy", "clarify"].includes(card) && !asked && !selected && !value) ||
    (card === "cover" && !value && !buttons.some((n) => n.value === "Your choice" ||
      (n.value == null && n.selected === true && coverChoices.includes(label(n))))) ||
    (card === "response" && (!value || (correcting && value === "Dawn"))) ||
    (card === "question" && !value) ||
    (card === "build_check" && (value !== "12.4" || !passed)) ||
    (card === "rank" && texts.includes("Favorite")) ||
    (card === "rate" && texts.includes("Unrated"))
  );
  const alternatives: Record<string, string[]> = {
    build_check: value ? ["Request changes", "Reject build", "Submit as later"] : [],
    rank: feedback ? ["Stop early with feedback"] : [],
  };
  const anySubmitEnabled = buttons.some((n) => enabled(n) && submissions.has(label(n)) &&
    !(alternatives[card] ?? []).includes(label(n)));
  const web = nodes.filter((n) => n.role === "AXWebArea");
  const table = web.some((n) => tree(n).some((c) => c.role === "AXTable")) &&
    texts.includes("250 gsm") && texts.includes("110 gsm");
  const literal = texts.some((t) => t.includes("<!-- BMB-LITERAL-HTML -->"));
  const image = nodes.some((n) => n.role === "AXImage" && nodeTexts(n).includes("Sample map"));
  const detached = root?.title === "Meatbox" && !!button("Reattach");
  const raised = detached && (root.main === true || root.focused === true);
  const peek = buttons.find((n) => label(n).startsWith("Open Inbox, ") && available(n));
  const hasMark = buttons.some((n) => n.help === "Open Meatbox");
  const pill = card === "unknown" && !modal && !peek && buttons.find((n) =>
    n.help === "Open Meatbox" && available(n));
  if (closing && !(state.windows ?? []).some((w) => w.title === "Meatbox")) {
    finished.add("artifact");
  }
  const raise = card === "artifact" && detached && !raising;
  raising ||= raise;
  closing ||= card === "artifact" && raised && !raise;
  const attached = !!button("Detach") && !windows.some((w) => w.title === "Meatbox");
  const sample = texts.includes("Proof A") ? "A" : texts.includes("Proof B") ? "B" : "";
  const playing = !!button("Pause");
  sampleA ||= card === "rank" && sample === "A";
  played ||= card === "rate" && playing;
  if ((receipt && card !== "legacy" && (card !== "response" || corrected))
      || (card === "clarify" && asked && attached)
      || (card === "cover" && inspected) || card === "unsupported") finished.add(card);

  const { paths, offscreen, add } = targets(root);
  if (pill) add("pill", pill);
  add("peek", peek);
  const prev = peek && button("Previous request");
  const next = peek && button("Next request");
  add("prev", prev);
  add("next", next);
  const position = typeof peek?.value === "string" ? peek.value.trim() : "";
  const prevEnabled = prev?.enabled === true;
  const nextEnabled = next?.enabled === true;
  const area = card === "inbox"
    ? nodes.find((n) => n.role === "AXScrollArea" && available(n) && n.frame) : undefined;
  if (card === "artifact" && detached) add("window", root);
  const settled: string[] = [];
  const unanswered: string[] = [];
  let listed = false;
  if (card === "inbox") {
    add("Close", button("Close"));
    for (const [key, title] of Object.entries(rows)) {
      add(key, buttons.find((n) => matches(n, title)));
    }
    let section = "";
    for (const n of nodes) {
      if (n.role === "AXHeading") {
        const next = sections.find((s) => matches(n, s));
        listed ||= !!next && section === "To answer";
        section = next ?? section;
      }
      const key = Object.keys(rows).find((k) => n.role === "AXButton" && matches(n, rows[k]));
      if (key && section === "Answered") settled.push(key);
      if (key && section === "To answer" && !nodeTexts(n).some((text) =>
        ["Update required", "Snoozed", "Muted"].some((token) => text.includes(token)))) {
        unanswered.push(key);
      }
    }
  } else if (menu) {
    for (const item of tree(menu)) {
      if (item.role === "AXMenuItem" && available(item)) add(label(item), item);
    }
  } else {
    for (const name of ["Inbox", "Detach", "Reattach", "Done", "Cancel", "Inspect", "Approve",
      "Review & authorize", "Play", "Clear", "Change answer", "Blind Study · Sample A",
      "Blind Study · Sample B", "Pick Blind Study · Sample A"]) add(name, button(name));
    add("More", nodes.find((n) => n.role === "AXMenuButton" && label(n) === "More"));
    add("field", field);
    add("submit", submit);
    add("result", picker);
    add("check", checked);
  }
  const rendered = all.filter((n) => n.role === "AXWebArea").flatMap(tree).flatMap(nodeTexts);
  const content = all.flatMap(nodeTexts);
  const closingMenu = !!menu && selecting;
  selecting = !!menu && !closingMenu;
  const moving = closingMenu || (card !== "unknown" && hasMark);
  const hoverOpened = !!peek && !hasMark;
  if (hover === "wait" && hoverOpened) hover = nextEnabled ? "step" : "done";
  else if (hover === "step" && (!peek || (prevEnabled && /^2 of \d+$/.test(position)))) {
    hover = "done";
  }
  if (!moving && paths.pill && hover === "close") hover = "settle";
  const hoverStep = hover;
  if (hoverStep === "wait") {
    hoverWaits -= 1;
    if (hoverWaits <= 0) hover = hoverAttempts < hoverAttemptLimit ? "park" : "missed";
  }
  if (isTarget && !moving && card === "inbox" && paths.Close && area?.path && hover === "park") {
    hover = "close";
  }
  if (!moving && paths.pill) {
    if (hover === "settle") hover = "enter";
    else if (hover === "enter") {
      hover = "wait";
      hoverWaits = hoverWaitLimit;
      hoverAttempts += 1;
    }
  }
  const hovering = ["close", "settle", "enter", "wait", "step"].includes(hoverStep);
  const unexpectedFocusLoss = needsActivation(state, hovering);
  const dismissed = !modal && !moving && (!!pill || !!peek || state.windows?.length === 0);
  const usable = !modal && !moving && (card === "inbox" || (!!reader && (!!paths.Inbox || raised)));
  if (talkTriggered && (isTarget === false || dismissed || card === "conversation_unavailable")) {
    finished.add("legacy");
  }
  const onLegacy = isTarget === true && !moving && card === "legacy";
  if (talkTriggered && onLegacy && !finished.has("legacy")) {
    handoffWaits -= 1;
    talkTriggered = handoffWaits > 0;
  }
  if (table && onLegacy && !talkTriggered) {
    add("Talk it through", buttons.find((n) =>
      [n.title, n.description, n.help].includes("Talk it through")));
    talkTriggered = !!paths["Talk it through"];
    handoffWaits = handoffWaitLimit;
  }
  const allDone = hover === "done" && talkTriggered &&
    Object.keys(rows).every((key) => finished.has(key));
  exploring ||= allDone && isTarget === true && !moving && card === "inbox";
  const chaosControls = exploring && !moving ? discoverChaosControls(state) : [];
  const semantic = {
    isTarget, foregroundBundleId: state.foregroundApp?.bundleId ?? "", unexpectedFocusLoss,
    talkTriggered, dismissed, usable, exploring, allDone,
    card, receipt, corrected, asked, correcting, selected, chosen, passed, ranked, rated,
    incomplete, disabled: submit?.enabled === false, canSubmit: enabled(submit), anySubmitEnabled,
    unsafe: ["artifact", "unsupported"].includes(card) && buttons.some((n) =>
      enabled(n) && (submissions.has(label(n)) || label(n).startsWith("Authorize"))),
    script: rendered.some((t) => t.includes("Script ran")), table, literal, image,
    htmlRenderer: card === "choice" && web.length > 0,
    loadError: content.some((t) => /couldn['’]t load inbox|server update required/i.test(t)),
    evidenceError: content.some((t) =>
      /(?:evidence|sample|image|brief|full resolution|preview) unavailable/i.test(t) ||
      /missing evidence|not an image|couldn['’]t load this clip/i.test(t)),
    sample, playing, played, sampleA, reviewed, inspected, attached, detached,
    answer, raised, peek: !!peek, position, prevEnabled, nextEnabled,
    approved: ["Observed build 12.4", "Approved", "Open the index · Pass"]
      .every((t) => facts.includes(t)),
    rechecked: facts.includes("/srv/synthetic/cache"),
    value, finished: [...finished].sort(),
  };
  return {
    moving, exploring, chaosControls,
    paths, offscreen, semantic, modal, raise, hoverStep, settled,
    queue: listed ? unanswered : null,
    list: area?.path && area.frame
      ? { path: area.path, height: area.frame.height, up: false } : null,
    title: root?.title ?? "", role: root?.role ?? "",
    root: root?.path ?? "", windows: windows.map((w) => w.title ?? ""),
    recover: recoverFocus(state, unexpectedFocusLoss),
    open: !modal && card === "unknown" ? openInbox(state, nodes) : [],
  };
}

const controls = extract((raw: JSON) => observe(raw as MacAppState))
  .named("fixtureControls").setStateKeyBehavior("excluded");
const fixture = controls.map((view) => view.semantic).named("fixture");

export const focusRecovers = checkFocus(() => fixture.current.unexpectedFocusLoss);
export const noInboxLoadError = always(() => !fixture.current.loadError);
export const readOnlyNeverSubmits = always(() => !fixture.current.unsafe);
export const incompleteCannotSubmit = always(() =>
  !fixture.current.incomplete || !fixture.current.anySubmitEnabled);
export const legacyScriptInactive = always(() => !fixture.current.script);
export const htmlSourceIsLiteral = always(() => !fixture.current.htmlRenderer);
export const fixtureEvidenceLoads = always(() => !fixture.current.evidenceError);

export const fixtureActions = actions((): ActionTemplate[] => {
  const { paths: p, offscreen, semantic: v, open, raise, list, hoverStep, settled } =
    controls.current;
  const wait = [{ Wait: {} }];
  const choose = (name: string) => p[name] ? [press(p[name])] :
    offscreen[name] ? [scroll(offscreen[name])] : wait;
  const type = (text: string) => p.field
    ? [{ TypeText: { path: p.field, text } }] : choose("field");
  if (v.unexpectedFocusLoss) return controls.current.recover;
  if (controls.current.moving) return wait;
  if (v.exploring) {
    const out: ActionTemplate[] = controls.current.chaosControls.map((c) => press(c.path));
    if (controls.current.modal || v.card === "menu") out.push("Escape");
    if (controls.current.title === "Settings") out.push(command("w"));
    if (out.length) return out;
    return open.length ? open : ["Escape"];
  }
  if (hoverStep === "wait") return [{ Wait: { ms: 500 } }];
  if (v.card === "inbox" && p.Close) {
    if (hoverStep === "park" && list) return [{ Hover: { path: list.path } }];
    if (hoverStep === "close") return [press(p.Close)];
  }
  if (p.peek) {
    const stepping = hoverStep === "step" && v.position.startsWith("1 of ");
    return choose(stepping ? "next" : "peek");
  }
  if (p.pill) {
    if (hoverStep === "settle") return [{ Wait: { ms: 500 } }];
    if (hoverStep === "enter") return [{ Hover: { path: p.pill } }];
  }
  if (v.card === "conversation_unavailable") return choose("Cancel");
  if (v.card === "inbox") {
    const unfinished = Object.keys(rows).filter((k) => !v.finished.includes(k));
    const reopen = unfinished.filter((k) => settled.includes(k) && (p[k] || offscreen[k]));
    const todo = reopen.length ? reopen : unfinished;
    const cards = todo.filter((k) => p[k]);
    if (cards.length) return cards.map((k) => press(p[k]));
    const next = todo.find((k) => offscreen[k]);
    if (next) return choose(next);
    if (list && todo.length) return [scroll(list)];
    return wait;
  }
  if (v.card === "unsupported" || v.card === "inspect") return choose("Done");
  if (v.card === "confirm") return choose("Cancel");
  if (v.card === "menu") return choose(p.Pass ? "Pass" : "Ask back");
  if (v.card === "question") {
    if (v.value) return choose("submit");
    return p.field ? [set(p.field, "When is print due?")] : choose("field");
  }
  if (v.finished.includes(v.card)) return choose("Inbox");
  switch (v.card) {
    case "cover": return choose("Inspect");
    case "legacy": return v.table ? choose("Talk it through") : wait;
    case "artifact":
      if (p.window) {
        if (raise) return [{ RaiseWindow: { path: p.window } }];
        return v.raised ? [{ CloseWindow: { path: p.window } }] : wait;
      }
      return v.image && v.attached ? choose("Detach") : wait;
    case "clarify":
      if (v.asked) return choose("Reattach");
      return choose(v.detached ? "More" : "Detach");
    case "choice": return v.literal ? choose(v.selected ? "submit" : "Approve") : wait;
    case "response":
      if (v.receipt) return choose("Change answer");
      if (!v.value || (v.correcting && v.value === "Dawn")) {
        return type(v.correcting ? "Sunrise" : "Dawn");
      }
      return choose("submit");
    case "permission": return choose(v.reviewed ? "submit" : "Review & authorize");
    case "subset": return choose(v.chosen ? "submit" : "check");
    case "rank":
      if (!v.sampleA) return choose("Blind Study · Sample A");
      if (v.sample !== "B") return choose("Blind Study · Sample B");
      return choose(v.ranked ? "submit" : "Pick Blind Study · Sample A");
    case "rate":
      if (!v.played) return choose("Play");
      return choose(v.rated ? "submit" : "Clear");
    case "build_check":
      if (!v.value) return type("12.4");
      return choose(v.passed ? "submit" : "result");
    default: return open.length ? open : wait;
  }
});
