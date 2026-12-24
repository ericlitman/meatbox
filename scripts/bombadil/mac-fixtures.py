import argparse
import collections
import copy
import hashlib
import io
import json
import math
import re
import struct
import subprocess
import sys
import wave
from pathlib import Path


def digest(data):
    return "sha256:" + hashlib.sha256(data).hexdigest()


def content_digest(request):
    content = {k: request["identity"][k] for k in ("workspaceId", "projectId", "conversationId")}
    content["authority"] = request["authority"]
    content["interaction"] = request["interaction"]
    content["presentation"] = {
        k: v for k, v in request["presentation"].items()
        if k not in ("projectDisplay", "provenance", "threadUrl")
    }
    content["evidence"] = [
        {k: v for k, v in item.items()
         if k in ("id", "availability", "webBrief", "transcriptAttachmentId")}
        for item in request["evidence"]["attachments"]
    ]
    canonical = json.dumps(content, sort_keys=True, ensure_ascii=False, separators=(",", ":"))
    return digest(canonical.encode())


def tone():
    data = io.BytesIO()
    with wave.open(data, "wb") as audio:
        audio.setparams((1, 2, 8000, 0, "NONE", ""))
        audio.writeframes(b"".join(struct.pack("<h", round(1000 * math.sin(i * math.tau / 20)))
                                   for i in range(24000)))
    return data.getvalue()


def assemble(repo, out):
    source = repo / "fixtures/synthetic"
    cards = source / "decision-cards"
    blobs = out / "blobs"
    blobs.mkdir(parents=True, exist_ok=True)

    def load(path):
        return {r["identity"]["requestId"]: r
                for r in (row["request"] for row in json.loads(path.read_bytes()))}

    def contract(name):
        return [row["request"] for row in json.loads(
            (source / "contract/v1" / (name + ".json")).read_bytes())]

    def supply(item, data):
        key = digest(data)
        item["availability"] = dict(kind="present", digest=key, byteSize=len(data))
        (blobs / key[7:]).write_bytes(data)
        return key

    originals = load(cards / "inbox.json")
    cover, legacy, response, permission, build = [
        originals[k] for k in ("cover", "legacy", "response", "record", "build")
    ]
    literal, ask = copy.deepcopy(legacy), copy.deepcopy(legacy)
    legacy["presentation"]["threadUrl"] = "https://example.invalid/bombadil/legacy"
    for request, name, question in (
        (literal, "literal", "Check the literal HTML source?"),
        (ask, "clarify", "Clarify the print deadline?"),
    ):
        request["identity"].update(requestId=name, conversationId=name)
        request["presentation"]["question"] = question
    ask["evidence"]["attachments"] = []
    html = literal["evidence"]["attachments"][0]
    html.update(id="source", mediaType="text/plain", accessibleDescription="Source")
    html.pop("webBrief", None)
    supply(html, b"<!-- BMB-LITERAL-HTML -->\n<h1>Proof</h1>")

    artifact = load(source / "contract/v1/mixed-inbox.json")["notes"]
    swatch = cover["evidence"]["attachments"][0]
    image = artifact["evidence"]["attachments"][0]
    for key in ("availability", "widthPx", "heightPx"):
        image[key] = swatch[key]

    subset, = contract("subset-bounded-recheck")
    rank, = contract("rank-blind-study")
    rank["interaction"]["sets"] = rank["interaction"]["sets"][:1]
    rank["evidence"]["declaredItemCount"] = 1
    samples = rank["evidence"]["attachments"] = rank["evidence"]["attachments"][:2]
    for item, attachment in zip(rank["interaction"]["sets"][0]["variants"], samples):
        item["attachmentDigest"] = supply(attachment, ("Proof " + item["id"]).encode())

    rate, = contract("rate-independent-clips")
    rate["interaction"]["completion"] = "all"
    rate["interaction"]["items"] = rate["interaction"]["items"][:1]
    rate["evidence"]["attachments"] = rate["evidence"]["attachments"][:1]
    clip = rate["evidence"]["attachments"][0]
    clip["durationMs"] = 3000
    rate["interaction"]["items"][0]["attachmentDigest"] = supply(clip, tone())

    future = contract("compatibility-future")[0]
    future["identity"]["requestId"] = "release"
    requests = [cover, legacy, literal, ask, response, artifact, permission, subset, rank, rate,
                build]
    if (len({r["identity"]["requestId"] for r in [*requests, future]}) != len(requests) + 1
            or len({r["presentation"]["question"] for r in requests}) != len(requests)):
        sys.exit("Duplicate fixture request ID or question")
    for request in requests:
        if request["authority"]["recipientId"] != "reviewer":
            sys.exit("Unexpected fixture recipient")
        request["revision"]["contentDigest"] = content_digest(request)
        for item in request["evidence"]["attachments"]:
            media = item["availability"]
            key = media["digest"][7:]
            path = blobs / key
            if not path.exists():
                path.write_bytes((cards / "blobs" / key).read_bytes())
            data = path.read_bytes()
            if len(data) != media["byteSize"] or digest(data) != media["digest"]:
                sys.exit(f"Invalid fixture blob: {path}")
    rows = [{"request": r} for r in [*requests, future]]
    (out / "inbox.json").write_text(json.dumps(rows, ensure_ascii=False, indent=2) + "\n")


def expected_next(queue, answered):
    at = queue.index(answered) + 1 if answered in queue else 0
    return next((key for key in queue[at:] + queue[:at] if key != answered), None)


def summarize(bombadil, out):
    writable = ("choice", "response", "permission", "subset", "rank", "rate", "build_check")
    incomplete = {"choice", "response", "build_check", "rank", "rate", "question", "cover"}
    disabled = set()
    coverage = dict.fromkeys((
        *writable, "artifact", "unsupported", "legacy_static", "html_source", "comparison",
        "media_playback", "blind_study", "ask_back", "correction", "detach", "reattach",
        "artifact_read_only", "unsupported_read_only", "incomplete_disabled",
        "hover", "peek_step", "window_raise", "window_close", "talk_it_through", "focus_recovered",
        "chaos_press",
        *(kind + "_receipt" for kind in writable),
    ), False)
    actions = collections.Counter()
    violations = collections.Counter()
    paths = sorted(out.glob("meatbox-mac-fixtures*.bin"))
    states = windows = 0
    errors = []
    chaos = set()
    bundles = set()
    unavailable = failed_recoveries = 0

    for path in paths:
        before = pending = None
        conversation = ""
        opened = detached = ""
        raised = False
        edited = set()
        ready = {}
        open_queue = []
        inspecting = reviewing = cancelled = editing = answered = False
        asking = question = first_sample = False
        with subprocess.Popen([bombadil, "trace", "--json", path],
                              stdout=subprocess.PIPE, text=True) as trace:
            for line in trace.stdout:
                record = json.loads(line)
                meta = record.get("metadata")
                if meta is None:
                    if (record.get("error") or {}).get("kind") != "time_limit":
                        errors.append(f"Unexpected record in {path}: {record.get('error')}")
                    continue
                violations.update(v["name"] for v in meta.get("violations") or [])
                state = meta["state"]
                snapshots = {s.get("name"): s.get("value") for s in meta["snapshots"]}
                after = snapshots.get("fixture")
                controls = snapshots.get("fixtureControls")
                if not after or not controls:
                    errors.append(f"Missing fixture snapshots in {path}")
                    conversation = ""
                    before = pending = None
                    continue
                states += 1
                visible = sum(not w.get("minimized") for w in state.get("windows") or [])
                windows = max(windows, visible)
                action = meta.get("action")
                tag = next(iter(action)) if isinstance(action, dict) else action
                if tag:
                    actions[tag] += 1
                applied = (before is not None and action is not None
                           and meta.get("not_applied") is None and not state.get("actionError"))
                args = action[tag] if applied and isinstance(action, dict) else {}
                target = args.get("path")
                card = after["card"]
                if applied and tag == "Press" and target and before.get("exploring") is True:
                    for control in before["chaosControls"]:
                        if target == control["path"]:
                            chaos.add(f'{control["role"]} {control["label"]}'.strip())
                            coverage["chaos_press"] = True
                if conversation:
                    paths_before = before["paths"]
                    offered = [a["Press"]["path"] for a in before["recover"] + before["open"]
                               if isinstance(a, dict) and "Press" in a]
                    reopen = (tag == "Press" and target and target in
                              (paths_before.get("pill"), paths_before.get("peek"), *offered)) or (
                        tag == "Key" and args.get("key") == "n"
                        and args.get("modifiers") == ["command"]
                    )
                    if (applied and conversation == "unavailable" and tag == "Press"
                            and target and target == paths_before.get("Cancel")):
                        conversation = "cancelled"
                    elif not applied or (tag not in ("Wait", "Activate") and not reopen):
                        failed_recoveries += 1
                        conversation = ""
                if (applied and tag == "Press" and target
                        and target == before["paths"].get("Talk it through")
                        and before["semantic"]["card"] == "legacy"
                        and before["semantic"]["table"] is True
                        and before["semantic"]["isTarget"] is True):
                    conversation = "pressed"
                if conversation in ("pressed", "handoff"):
                    if card == "conversation_unavailable":
                        unavailable += 1
                        conversation = "unavailable"
                    elif after["isTarget"] is False:
                        conversation = "handoff"
                        if after.get("foregroundBundleId"):
                            bundles.add(after["foregroundBundleId"])
                    elif after["dismissed"]:
                        conversation = "handoff"
                    if (conversation == "handoff" and after["isTarget"] is True
                            and after["usable"]):
                        coverage["talk_it_through"] = coverage["focus_recovered"] = True
                        conversation = ""
                elif conversation == "cancelled" and card == "legacy":
                    conversation = ""
                if not applied:
                    pending = None
                elif tag in ("Hover", "RaiseWindow", "CloseWindow"):
                    pending = None
                    source = before["semantic"]
                    if tag == "Hover":
                        if (target and target == before["paths"].get("pill")
                                and not source["peek"]):
                            pending = (source, tag, [], [])
                    elif (target and target == before["paths"].get("window")
                          and before["title"] == "Meatbox" and source["detached"]
                          and source["card"] == "artifact"):
                        pending = (source, tag, [], [])
                elif tag in ("Press", "TypeText", "SetValue"):
                    key = next((k for k, v in before["paths"].items() if v == args["path"]), None)
                    source = before["semantic"]
                    if tag != "Press":
                        value = args.get("text", args.get("value"))
                        if (key == "field" and source["card"] == after["card"]
                                and after["value"] == value and source["value"] != value):
                            edited.add((after["card"], value))
                        pending = None
                    else:
                        pending = ((source, key, list(open_queue), before["settled"])
                                   if key else None)
                elif tag != "Wait":
                    pending = None
                if before and before["semantic"]["card"] == "inbox":
                    opened = ""
                before = controls
                if card == "inbox" and controls.get("queue") is not None:
                    open_queue = controls["queue"]
                if not pending:
                    continue
                source, key, frozen_queue, frozen_settled = pending
                origin = source["card"]
                if key == "Hover":
                    coverage["hover"] |= after["peek"]
                if (key == "next" and re.fullmatch(r"1 of \d+", source["position"])
                        and source["prevEnabled"] is False and source["nextEnabled"] is True):
                    coverage["peek_step"] |= (
                        re.fullmatch(r"2 of \d+", after["position"]) is not None
                        and after["peek"] is True and after["prevEnabled"] is True
                        and card == "unknown")
                if key == "RaiseWindow" and card == "artifact" and after["raised"]:
                    raised = True
                    coverage["window_raise"] = True
                if key == "CloseWindow" and raised and all(
                        w.get("title") != "Meatbox" for w in state.get("windows") or []):
                    coverage["window_close"] = True
                    raised = False
                entered = origin == "inbox" and key == card
                successor = expected_next(
                    [k for k in frozen_queue if k == origin or k not in ready], origin)
                exhausted = successor is None and (
                    (source["detached"] and card == "inbox") or
                    (not source["detached"] and after["dismissed"] is True
                     and state.get("running") is True
                     and state.get("responsive") is True))
                if (key == "submit" and origin in writable and opened in (origin, card)
                        and source["canSubmit"] and not source["receipt"]
                        and not source["correcting"]
                        and ((card == origin and after["receipt"])
                             or card == successor
                             or exhausted)):
                    ready[origin] = {
                        "choice": source["selected"],
                        "response": (origin, "Dawn") in edited,
                        "permission": cancelled,
                        "subset": source["chosen"],
                        "rank": source["ranked"],
                        "rate": source["rated"],
                        "build_check": source["passed"] and (origin, "12.4") in edited,
                    }[origin]
                    entered = card == successor
                if entered:
                    opened = card
                    if card in writable:
                        coverage[card] = True
                    if card in ("artifact", "unsupported"):
                        coverage[card + "_read_only"] |= not after["unsafe"]
                    if card == "artifact":
                        coverage["artifact"] |= after["image"]
                    if card == "legacy":
                        coverage["legacy_static"] |= after["table"] and not after["script"]
                    if card == "choice":
                        coverage["html_source"] |= after["literal"] and not after["htmlRenderer"]
                if key == "Done" and opened == origin == "unsupported" and card == "inbox":
                    coverage["unsupported"] = True
                if key == "Inspect" and origin == "cover" and card == "inspect":
                    inspecting = True
                if key == "Done" and origin == "inspect" and card == "cover":
                    coverage["comparison"] |= inspecting
                if key == "Play" and origin == card == "rate":
                    coverage["media_playback"] |= after["playing"] and not source["playing"]
                if origin == card == "rank":
                    if key == "Blind Study · Sample A" and after["sample"] == "A":
                        first_sample = True
                    if key == "Blind Study · Sample B" and after["sample"] == "B":
                        coverage["blind_study"] |= first_sample
                if key == "Detach" and source["attached"] and card == origin and after["detached"]:
                    detached = card
                    coverage["detach"] = True
                if (key == "Reattach" and detached == card == origin and source["detached"]
                        and after["attached"]):
                    coverage["reattach"] = True
                    detached = ""
                if key == "More" and origin == "clarify" and card == "menu":
                    asking = True
                if key == "Ask back" and origin == "menu" and card == "question":
                    question = asking
                if (after["incomplete"] and after["disabled"]
                        and (card == opened or (card == "question" and question))):
                    disabled.add(card)
                if key == "submit" and origin == "question" and card == "clarify":
                    coverage["ask_back"] |= (question and source["canSubmit"] and after["asked"]
                                             and (origin, source["value"]) in edited)
                if key == "Review & authorize" and origin == "permission" and card == "confirm":
                    reviewing = True
                if key == "Cancel" and origin == "confirm" and card == "permission":
                    cancelled = reviewing
                if key == "Change answer" and origin == card == "response" and after["correcting"]:
                    editing = answered and source["receipt"]
                if (key == "submit" and opened == origin == card == "response"
                        and source["correcting"] and source["canSubmit"]
                        and not source["receipt"] and after["receipt"]):
                    coverage["correction"] |= (editing and after["corrected"]
                                               and (card, "Sunrise") in edited)
                if (ready.get(card) and after["receipt"]
                        and ((key == "submit" and origin == card and not source["correcting"])
                             or (origin == "inbox" and key == card
                                 and card in frozen_settled))):
                    answer = after["answer"]
                    matched = {
                        "choice": answer == "Approve",
                        "response": answer == "Dawn",
                        "permission": answer == "Declined",
                        "subset": after["rechecked"],
                        "rank": answer == ("Set 1 · Blind Study · Set 1 · Sample A"
                                           " → Blind Study · Set 1 · Sample B"),
                        "rate": answer == "Blind Study · Sample A · Clear",
                        "build_check": after["approved"],
                    }[card]
                    coverage[card + "_receipt"] |= matched
                    answered |= card == "response" and matched
            if conversation:
                failed_recoveries += 1
            if trace.wait() or before is None:
                errors.append(f"Missing or unreadable states in {path}")

    coverage["incomplete_disabled"] = incomplete <= disabled
    coverage["focus_recovered"] &= failed_recoveries == 0
    lines = [
        f"Trace output directory: {out}", f"Runs: {len(paths)}", f"States: {states}",
        f"Steps: {sum(actions.values())}", f"Max visible windows: {windows}",
        f"Violations: {sum(violations.values())}"
        + (f" ({dict(violations)})" if violations else ""),
        f"Actions: {dict(actions.most_common())}",
        "Chaos presses: " + (", ".join(sorted(chaos)) or "none"),
        "Handoff apps: " + (", ".join(sorted(bundles)) or "none")
        + f" (conversation unavailable: {unavailable}, failed recoveries: {failed_recoveries})",
        "Coverage: " + ", ".join(f"{k}={'yes' if v else 'no'}" for k, v in coverage.items()),
        *errors,
    ]
    summary = "\n".join(lines) + "\n"
    (out / "summary.txt").write_text(summary)
    print(summary, end="")
    if errors or violations or not all(coverage.values()):
        sys.exit(1)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(required=True)
    build = commands.add_parser("assemble")
    build.add_argument("--repo", type=Path, required=True)
    build.add_argument("--out", type=Path, required=True)
    build.set_defaults(run=assemble)
    report = commands.add_parser("summarize")
    report.add_argument("--bombadil", required=True)
    report.add_argument("--out", type=Path, required=True)
    report.set_defaults(run=summarize)
    args = vars(parser.parse_args())
    args.pop("run")(**args)
