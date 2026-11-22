"""Check native address/data transactions and x16 package commands across a KEY4 reset."""
import argparse
from collections import deque
from pathlib import Path
import re


def check(requirement, detail):
    if not requirement:
        raise ValueError(detail)


def check_bus(rows):
    memory = {}
    returned = {}
    writes, reads = deque(), deque()
    for operation, data, extra in rows:
        if operation in ("AW", "AR"):
            address = int(data, 16)
            queue = writes if operation == "AW" else reads
            beats = int(extra, 16) + 1
            queue.extend((address + 8 * beat, beat == beats - 1) for beat in range(beats))
        elif operation == "W":
            check(writes, "Native write data without an accepted address")
            address, _ = writes.popleft()
            strobe = int(extra, 16)
            previous = memory.get(address, [None] * 32)
            # HMIC native addresses count 32-bit words. Each accepted beat is 32 bytes.
            for lane in range(32):
                if strobe & (1 << lane):
                    end = 64 - 2 * lane
                    previous[lane] = int(data[end-2:end], 16)
            memory[address] = previous
        else:
            check(reads, "Native read data without an accepted address")
            address, last = reads.popleft()
            check(int(extra) == last, f"Incorrect RLAST at native address {address:x}")
            check(address in memory and None not in memory[address], f"Read before fresh write at {address:x}")
            expected = bytes(memory[address])
            actual = bytes.fromhex(data)[::-1]
            check(actual == expected, f"Returned data mismatch at native address {address:x}")
            returned[address] = actual
    check(len(returned) >= 32, f"Only {len(returned)} unique readback addresses")
    return returned


def check_chip(events, ref_min, ref_max, txpr):
    low = high = cke = zq = previous = None
    modes = set()
    widths, refs = [], []
    for t, command, argument in events:
        if command == "RESET_LOW":
            low = t
            high = cke = zq = previous = None
            modes.clear()
            refs = []
        elif command == "RESET_HIGH":
            check(low is not None, "RESET release without assertion")
            widths.append(t-low)
            high = t
        elif command == "CKE_HIGH":
            check(high is not None and t-high >= 500_000_000, "CKE before 500 us reset-release wait")
            cke = t
        else:
            check(cke is not None and t-cke >= txpr, f"{command} before tXPR")
            if command == "MRS":
                modes.add(int(argument))
            elif command == "ZQ" and zq is None:
                check(modes == {0,1,2,3}, "Calibration before all four mode registers")
                zq = t
            elif command == "REF":
                check(zq is not None, "Refresh before mode initialization/calibration")
                if previous is not None:
                    check(ref_min <= t-previous <= ref_max, f"Refresh interval {t-previous} ps")
                else:
                    check(t-zq <= ref_max, f"First refresh delay {t-zq} ps after ZQ")
                refs.append(t)
                previous = t
    check(len(refs) >= 2 and widths, "Incomplete warm pin coverage")
    check(min(widths) >= 200_000_000, "Fixture RESET shorter than the 200 us controller budget")
    return {"reset_low_ps": widths, "release_to_cke_ps": cke-high, "zq_to_first_ref_ps": refs[0]-zq,
            "refresh_count": len(refs), "max_refresh_interval_ps": max(b-a for a,b in zip(refs,refs[1:]))}


def audit(log, phase):
    check(re.search(r"INTERRUPT "+phase.upper()+r" ps=\d+", log), "Missing requested interrupt")
    limits = re.search(r"PIN_LIMITS ref_min_ps=(\d+) ref_max_ps=(\d+) txpr_ps=(\d+)", log)
    check(limits, "Missing selected component timing parameters")
    limits = tuple(map(int, limits.groups()))
    pins = [[], []]
    for chip, t, command, arg in re.findall(r"PIN ([01]) (\d+) (RESET_LOW|RESET_HIGH|CKE_HIGH|MRS|ZQ|REF)(?: (\d+))?", log):
        pins[int(chip)].append((int(t), command, arg))
    bus = [[], []]
    for epoch, operation, word, tail in re.findall(r"BUS ([01]) (AW|AR|W|R) ([\da-fA-FxXzZ]+) ([\da-fA-FxXzZ]+)", log):
        bus[int(epoch)].append((operation, word, tail))
    before, after = map(check_bus, bus)
    overlap = before.keys() & after.keys()
    changed = sum(before[a] != after[a] for a in overlap)
    check(changed >= 32, "No coverage of fresh, different data at the same native addresses")
    return {"phase": phase, "readback_addresses": [len(before),len(after)], "changed_addresses": changed,
            "chips": [check_chip(events, *limits) for events in pins]}


def inject(log, fault):
    if fault == "readback":
        match = re.search(r"BUS 1 R ([0-9a-fA-F]{64})", log)
        check(match, "Missing warm data for injection")
        return log[:match.start(1)] + f"{int(match[1],16)^1:064x}" + log[match.end(1):]
    matches = list(re.finditer(r"PIN 0 (\d+) REF\b", log))
    limit = re.search(r"ref_max_ps=(\d+)", log)
    check(matches and limit, "Missing refresh trace for injection")
    match = matches[-1]
    return log[:match.start(1)] + str(int(match[1])+int(limit[1])+1) + log[match.end(1):]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("log", type=Path)
    parser.add_argument("phase", choices=("read","write"))
    parser.add_argument("--fault", choices=("readback","refresh-gap"), help="Mutate the trace in memory")
    args = parser.parse_args()
    log = args.log.read_text(encoding="utf-8",errors="replace")
    if args.fault:
        log = inject(log, args.fault)
    try:
        print(audit(log, args.phase))
    except ValueError as exc:
        raise SystemExit(f"FAIL {exc}")
