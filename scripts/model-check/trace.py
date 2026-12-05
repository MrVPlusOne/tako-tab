#!/usr/bin/env python3
"""Prints a TLC counterexample (written with -dumpTrace json <file>) as a compact event list.

Each line is the action, then the state after it: the field as the user sees it, what the
host has published, the ghost (drawn after its anchor), the session, and pending work.
Spaces show as "_" so word boundaries stay visible.
"""
import json
import sys


def text(seq):
    if not isinstance(seq, list):
        return str(seq)
    return "".join(x if isinstance(x, str) else text(x) for x in seq).replace(" ", "_")


def session(s):
    if not s.get("on"):
        return "-"
    full = text(s["full"])
    consumed, shown = s["consumed"], s["shown"]
    marks = full[:consumed] + "|" + full[consumed:]
    extra = []
    if shown >= 0:
        extra.append(f"floor={shown}")
    if s["initVis"] >= 0:
        extra.append(f"first={s['initVis']}")
    extra.append("open" if s["open"] else "closed")
    return f"{text(s['base'])}+[{marks}] " + " ".join(extra)


def pending(c):
    out = []
    if c["deb"]:
        out.append("debounce")
    if c["dec"].get("on"):
        d = c["dec"]
        out.append(f"decode({text(d['anchor'])}:{'/'.join(text(t) for t in d['out'])}{' done' if d['done'] else ''}{'' if d['genOK'] else ' stale'})")
    if c["drainSched"]:
        out.append("drain" + (f"({'/'.join(text(t) for t in c['pq']['out'])})" if c["pq"].get("on") else ""))
    if c["rf"].get("on"):
        out.append("refill")
    if c["poll"].get("on"):
        out.append(f"poll({text(c['poll']['base'])})")
    if c["pir"]:
        out.append("postInsertRefresh")
    if c.get("hold"):
        out.append("HOLD")
    if c["armed"]:
        out.append("tabWindow" + ("+queued" if c["queued"] else ""))
    if c.get("bet", {}).get("k", "idle") != "idle":
        out.append(f"bet={c['bet']['k']}({text(c['bet']['exp'])})")
    if c.get("replay"):
        out.append("replay")
    if c.get("typ", {}).get("on"):
        t = c["typ"]
        out.append(f"typ({text(t['ctx'])}+{text(t['typed'])}{' final' if t['final'] else ''}{' deliver' if t['deliver'] else ''}{' behind' if t['behind'] else ''})")
    if c["swid"] != "none":
        out.append(f"stream={c['swid']}")
    if c["rsrc"] != ["#"]:
        out.append(f"refillSrc={text(c['rsrc'])}")
    return " ".join(out)


def describe(st):
    c = st["c"]
    ov = c["ov"]
    ghost = f"{text(ov['anchor'])}[{text(ov['text'])}]" if ov["vis"] else "hidden"
    lag = c["lag"]
    lag_s = "" if lag["k"] == "settled" else f" lag={lag['k']}({lag['lo']}..{lag['hi']})"
    line = (f"field={text(st['field'])} ax={text(st['ax'])} ghost={ghost} "
            f"sess={session(c['sess'])}{lag_s} phase={c['phase']}")
    p = pending(c)
    if p:
        line += f" | {p}"
    h = st["hist"]
    if h["viol"] != "none":
        line += f" | VIOLATION {h['viol']}"
    if c.get("dropped"):
        line += f" | DROPPED {text(c['dropped'][0])} at ax={text(c['dropped'][1])}"
    if c["shrunk"]:
        line += f" | SHRUNK {text(c['shrunk'][0])} -> {text(c['shrunk'][1])}"
    return line


def main(path):
    with open(path) as f:
        data = json.load(f)["counterexample"]
    steps = data["action"]
    print("0 Init:", describe(steps[0][0][1]))
    for i, (_, act, (_, after)) in enumerate(steps, 1):
        ctx = act.get("context") or {}
        args = ",".join(f"{v}" for v in ctx.values())
        print(f"{i} {act['name']}{'(' + args + ')' if args else ''}: {describe(after)}")


if __name__ == "__main__":
    main(sys.argv[1])
