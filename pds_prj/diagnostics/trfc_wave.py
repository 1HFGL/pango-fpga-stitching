"""Retain a 1 ps ModelSim VCD window around the vendor's first tRFC message."""
import re
from pathlib import Path


ERROR = re.compile(r"(?P<instance>[\w.\[\]]+)\.cmd_task: at time (?P<ps>\d+)(?:\.0+)? ps"
                   r" ERROR:\s+tRFC maximum violation during No Op\b")
RADIUS_PS = 25_000


def save_first_window(raw, target, log, chip_count):
    errors = [(m["instance"], int(m["ps"])) for m in ERROR.finditer(log)]
    if len(errors) != chip_count or len({e[0] for e in errors}) != chip_count:
        raise ValueError(f"Expected one tRFC maximum / No Op per chip, got {errors}")
    center = errors[0][1]
    start, end = center - RADIUS_PS, center + RADIUS_PS
    header, names, state, body = [], {}, {}, []
    edge_times = [[] for _ in errors]
    clock_edges = [[] for _ in errors]
    releases = []
    snapshots = []
    error_times = {t for _, t in errors}
    captured = False
    now = -1
    with Path(raw).open(encoding="ascii") as source:
        for line in source:
            header.append(line)
            words = line.split()
            if words[:1] == ["$var"]:
                index = re.fullmatch(r"\[(\d+)\]", words[5])
                names.setdefault(words[4], []).append((int(index[1]) if index else 0, words[3]))
            if words[:1] == ["$enddefinitions"]:
                break
        if not re.search(r"\$timescale\s+1\s*ps\s+\$end", "".join(header)):
            raise ValueError("Trace must use 1 ps timestamps")
        # ModelSim 10.6e writes some nets as individual indexed scalar declarations.
        names = {n: [key for _, key in sorted(parts, reverse=True)] for n, parts in names.items()}
        ids = {key for parts in names.values() for key in parts}
        required = {"rst_n", "cke", "cmd_pins", "self_refresh", "check_disabled", "strict_timing", "limit_ps"}
        for i in range(chip_count):
            required.update(f"{name}{i}" for name in ("ck", "latched", "last_ref"))
        if required - names.keys():
            raise ValueError(f"Missing VCD signals: {sorted(required - names.keys())}")
        for line in source:
            s = line.strip()
            if s.startswith("#"):
                now = int(s[1:])
                if not captured and now >= start:
                    if ids - state.keys():
                        raise ValueError("Missing value before wave window")
                    body = [f"#{start}\n$dumpvars\n", *state.values(), "$end\n"]
                    before = state.copy()
                    captured = True
                if now > end:
                    break
                if captured and now != start:
                    body.append(line)
            elif s and s[0] in "01xXzZbB":
                key = s.split()[-1] if s[0] in "bB" else s[1:]
                if captured:
                    body.append(line)
                    if key == names["rst_n"][0] and s[0] == "1":
                        releases.append(now)
                    for i in range(chip_count):
                        if key == names[f"ck{i}"][0]:
                            clock_edges[i].append((now, s[0]))
                        if key == names[f"latched{i}"][0] and s[0] == "1":
                            edge_times[i].append(now)
                state[key] = line
            if captured and now in error_times:
                if not snapshots or snapshots[-1][0] != now:
                    snapshots.append((now, state.copy()))
                else:
                    snapshots[-1] = (now, state.copy())
    if not captured or now < end or len(snapshots) != chip_count:
        raise ValueError("VCD does not span both sides of every reported error")

    def value(values, name):
        words = [values[key].strip() for key in names[name]]
        return "".join(s[1:].split()[0] if s[0] in "bB" else s[0] for s in words)

    for i, (_, t) in enumerate(errors):
        edges = clock_edges[i]
        if (len(releases) != 1 or edge_times[i] != [t]
                or not any(v < t for v, _ in edges) or not any(v > t for v, _ in edges)
                or next((v for v, level in edges if v >= releases[0] and level == "1"), None) != t):
            raise ValueError(f"Chip {i} log/latch/clock mismatch at {t} ps")
        at = dict(snapshots)[t]
        ref_bits = value(at, f"last_ref{i}")
        if (value(before, "rst_n") != "0" or value(before, f"latched{i}") != "0"
                or value(at, "rst_n") != "1" or value(at, "cke") != "0" or value(at, f"ck{i}") != "1"
                or value(at, "strict_timing") != "1" or value(at, "check_disabled") != "0"
                or value(at, "self_refresh") != "0" or int(value(at, "cmd_pins"), 2) not in range(7, 16)
                or ref_bits != value(before, f"last_ref{i}")
                or t - int(ref_bits, 2) <= int(value(at, "limit_ps"), 2)):
            observed = {name: (value(before, name), value(at, name)) for name in sorted(required)}
            raise ValueError(f"Chip {i} unexpected state around {t} ps: {observed}")
    body.append(f"#{end}\n")
    Path(target).write_text("".join(header + body), encoding="ascii", newline="\n")
    return errors
