"""Summarize an offline or flutter drive chat benchmark JSON trace."""
import argparse
import json
from collections import Counter
from math import ceil
from statistics import median


def summarize(sample, rounds):
    result = Counter()
    result["totalMs"] = sample["us"] / 1000
    for at, event, duration, size, *extra in sample["events"]:
        result[event] += 1
        result[event + "Ms"] += duration / 1000
        result[event + "B"] += size
        if event in ("row", "visible") and extra[0] < 2 * rounds:
            result["old_" + event] += 1
        if event == "chunk" and result["chunk"] == 1:
            result["firstMs"] = at / 1000
    return result


def display(values):
    mid, slow = median(values), max(values)

    def format_number(x):
        return f"{x:.3f}".rstrip("0").rstrip(".")

    return format_number(mid) if mid == slow else f"{format_number(mid)}/{format_number(slow)}"


def frame_stats(samples, hz):
    frames = [f for sample in samples for f in sample["frames"]]
    if not frames:
        return "frames=0"
    fields = [f"frames={len(frames)}"]
    for column, durations in zip(["build", "raster", "span"], zip(*frames)):
        times = sorted(durations)
        percentiles = (times[ceil(len(times) * q) - 1] / 1000 for q in (0.50, 0.95, 0.99, 1))
        fields.append(f"{column}Ms=" + "/".join(f"{p:.2f}" for p in percentiles))
        fields.append(f"{column}Over={sum(t > 1e6/hz for t in times)}")
    return " ".join(fields)


def validate(data, mode):
    if data["mode"] != mode:
        raise ValueError(f"Expected {mode} measurements")
    if mode == "profile" and not data["refreshHz"] > 0:
        raise ValueError("Missing refresh rate")
    for story in ("text", "pictures", "sources"):
        for rounds in (10, 200):
            case = f"{story}-{rounds}"
            rows = data[case]
            expected = [("cold", 0)] + [
                (op, trial)
                for trial in (1, 2, 3)
                for op in ("open", "switch", "idle", "stream", "reopen")
            ]
            if [(r["operation"], r["trial"]) for r in rows] != expected:
                raise ValueError(f"Incomplete measurements for {case}")
            for row in rows:
                op = row["operation"]
                if op != "idle" and mode == "profile" and not row["frames"]:
                    raise ValueError(f"No frames for {case} {op}")
                if op == "stream" and not summarize(row, rounds)["visible"]:
                    raise ValueError(f"No visible message events for {case}")


def report(data, show_events=False):
    mode = data["mode"]
    print(mode, data["os"], data["dart"])
    if mode == "profile":
        print(f"Hz={data['refreshHz']} frame percentiles=p50/p95/p99/max")
    print("Other columns show median/max per operation, equal values shown once")
    for case, rows in data.items():
        if not isinstance(rows, list):
            continue
        rounds = int(case.split("-")[-1])
        for operation in dict.fromkeys(s["operation"] for s in rows):
            samples = [s for s in rows if s["operation"] == operation]
            summaries = [summarize(s, rounds) for s in samples]
            keys = sorted(set().union(*summaries))
            fields = [
                f"{k}=" + display([s[k] for s in summaries])
                for k in keys
                if any(s[k] for s in summaries)
            ]
            if mode == "profile":
                fields.append(frame_stats(samples, data["refreshHz"]))
            print(case, operation, f"n={len(samples)}", *fields)
            if show_events and operation == "stream":
                for sample in samples:
                    events = (f"{e[0] / 1000:.1f} {e[1]}" for e in sample["events"]
                              if e[1] in {"chunk", "draft", "first", "interval",
                                          "manual", "final", "write", "shell"})
                    print(f"  trial {sample['trial']} ms", ", ".join(events))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("trace")
    parser.add_argument("--require-mode", choices=["debug", "profile"],
                        help="require all six three-trial cases in this mode")
    parser.add_argument("--events", action="store_true", help="print the per-stream timeline")
    args = parser.parse_args()
    with open(args.trace, encoding="utf-8") as file:
        trace = json.load(file)
    if args.require_mode:
        validate(trace, args.require_mode)
    report(trace, args.events)
