"""Replay physical x16 DDR3 reads against the last write to each chip/bank/row/column."""
import argparse
import re
import zipfile
from collections import Counter
from pathlib import Path


TRANSFER = re.compile(r"chips\[([01])\]\.mem_core\.data_task: at time \d+(?:\.0+)? ps INFO: "
                      r"(WRITE|READ) @ DQS= bank = ([\da-f]+) row = ([\da-f]+) col = ([\da-f]+) data = ([\da-fxz]+)", re.I)


def audit_rows(log, *, flip_first_read=False):
    fault = 'FH_SWEEP rows=480 columns=16 line_clocks=96 alias=1' in log
    traffic = log.partition('FH_READY ps=')[2]
    published = re.findall(r'FH_PUBLISH tag=(\d+) bank=(\d+)', traffic)
    memory, location = {}, {}
    reads, writes = Counter(), Counter()
    counts = Counter()
    collision = None
    for m in TRANSFER.finditer(traffic):
        chip = int(m[1]); op = m[2]
        addr = (chip, *(int(m[i], 16) for i in (3, 4, 5)))
        if not re.fullmatch(r'[\da-fA-F]{4}', m[6]):
            raise ValueError(f'Unknown row-sweep DQ at {addr}: {m[6]}')
        value = int(m[6], 16)
        if op == 'READ' and flip_first_read:
            value ^= 1
            flip_first_read = False
        counts[chip, op] += 1
        stamp = value ^ 0x96a5
        cell = (stamp >> 15, (stamp >> 13) & 3, (stamp >> 4) & 511, stamp & 15)
        eye, tag, row, col = cell
        if tag not in (1,2,3) or row >= 480 or col % 2 != chip:
            raise ValueError(f'Unexpected row-sweep DQ tag or chip at {addr}: {cell}')
        if op == 'WRITE':
            if cell in location and location[cell] != addr:
                raise ValueError(f'DQ word moved between physical addresses: {cell}')
            if addr in memory and memory[addr] != value:
                if not fault or memory[addr] ^ value != 0x1000 or row < 256:
                    raise ValueError(f'Unexpected physical write alias at {addr}: {cell}')
                if collision is None:
                    collision = (addr, eye, tag, row-256, row, col)
            location[cell] = addr
            memory[addr] = value
            writes[cell] += 1
        else:
            if memory.get(addr) != value or location.get(cell) != addr:
                raise ValueError(f'DQ read differs from latest physical write at {addr}: {cell}')
            reads[cell] += 1
    if fault:
        if collision is None or not reads or 'FH_FAIL pixel' not in traffic or 'FH_PASS ' in traffic:
            raise ValueError('Missing physical overwrite and subsequent pixel failure')
        addr, eye, tag, old, new, col = collision
        return f'FH_DQ_ALIAS chip_bank_row_col={addr} eye={eye} tag={tag} row={old}->{new} col={col}'
    if (published != [('1','1'),('2','2'),('3','0')] or len(memory) != 46080 or
            len(writes) != 46080 or writes != reads or any(n != 1 for n in writes.values())):
        raise ValueError('Incomplete 6-slot, 480-row physical write/read coverage')
    pins = re.search(r'FH_PINS per_chip_write=(\d+) per_chip_read=(\d+) per_chip_ref=(\d+)', traffic)
    if not pins or 'FH_PASS ' not in traffic or int(pins[3]) == 0 or any(
            counts[chip, op] != 8*int(pins[n]) for chip in (0,1) for op,n in [('WRITE',1),('READ',2)]):
        raise ValueError('Row-sweep physical samples differ from BL8 pin command counts')
    return (f'FH_DQ_ROWS slots=6 rows_per_slot=480 columns_per_row=16 cells={len(memory)} '
            f'chip0_w={counts[0,"WRITE"]} chip1_w={counts[1,"WRITE"]} '
            f'chip0_r={counts[0,"READ"]} chip1_r={counts[1,"READ"]}')


def audit(log, *, flip_first_read=False):
    if 'FH_SWEEP rows=' in log:
        return audit_rows(log, flip_first_read=flip_first_read)
    if "FH_READY ps=" not in log:
        raise ValueError("No calibrated frame traffic")
    log = log.split("FH_READY ps=", 1)[1]
    published = {int(tag): int(bank) for tag, bank in re.findall(r"FH_PUBLISH tag=(\d+) bank=(\d+)", log)}
    memory, physical, logical = {}, {}, {}
    unknown_writes, image_samples = set(), set()
    counts = Counter()
    flipped = False
    for match in TRANSFER.finditer(log):
        chip = int(match[1])
        op = match[2]
        addr = (chip, *(int(match[n], 16) for n in (3, 4, 5)))
        data = match[6].lower()
        counts[chip, op] += 1
        if op == "WRITE":
            # The vendor prints the memory value after applying the two DM lanes.
            memory[addr] = data
            if "x" in data or "z" in data:
                unknown_writes.add(addr)
            continue
        if not re.fullmatch(r"[\da-f]{4}", data):
            raise ValueError(f"Unknown DQ read at {addr}: {data}")
        if flip_first_read and not flipped:
            data = f"{int(data, 16) ^ 1:04x}"
            flipped = True
        if memory.get(addr) != data:
            raise ValueError(f"DQ read at {addr}: last write {memory.get(addr)}, read {data}")
        stamp = int(data, 16) ^ 0x96a5
        eye, tag, row, col = stamp >> 15, (stamp >> 12) & 7, (stamp >> 10) & 3, stamp & 1023
        if tag not in published or col >= 640 or col % 2 != chip:
            raise ValueError(f"Incorrect eye/frame/pixel on physical chip {chip}: {data}")
        cell = (eye * 3 + published[tag], row, col)
        if physical.setdefault(cell, addr) != addr or logical.setdefault(addr, cell) != cell:
            raise ValueError(f"Frame cell {cell} aliases or moves at physical address {addr}")
        image_samples.add((tag, eye, row, col))

    if not all(counts[chip, "READ"] and counts[chip, "WRITE"] for chip in (0, 1)):
        raise ValueError("Missing physical read/write samples on one or both x16 chips")
    if "FH_PASS " in log:
        pins = re.search(r"FH_PINS per_chip_write=(\d+) per_chip_read=(\d+)", log)
        if not pins or any(counts[chip, op] != 8 * int(pins[n]) for chip in (0, 1)
                           for op, n in (("WRITE", 1), ("READ", 2))):
            raise ValueError("Physical data count differs from commands times BL8")
        if set(published) != {1,2,4,5} or len(physical) != 6*4*640 or len(image_samples) != 4*2*4*640:
            raise ValueError("Incomplete frame, physical address or slot coverage")
        masked = {logical.get(addr) for addr in unknown_writes}
        if None in masked or len(masked) != 4 or {(slot//3,y,x) for slot,y,x in masked} != {
                (1,3,x) for x in range(636,640)}:
            raise ValueError(f"Unexpected uninitialized masked locations: {masked}")
    elif "FH_FAIL pixel" not in log or "FH_INJECT native_read_bit=0" not in log:
        raise ValueError("Physical trace has no completed test or injected pixel failure")
    return (f"FH_DQ chip0_w={counts[0,'WRITE']} chip1_w={counts[1,'WRITE']} "
            f"chip0_r={counts[0,'READ']} chip1_r={counts[1,'READ']} physical_cells={len(physical)} "
            f"distinct_frame_pixels={len(image_samples)} masked_unknown={len(unknown_writes)}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--flip-first-read", action="store_true", help="Change one logged DQ bit in memory to test the checker")
    args = parser.parse_args()
    try:
        with zipfile.ZipFile(args.archive) as evidence:
            print(audit(evidence.read("run.log").decode("utf-8", errors="replace"), flip_first_read=args.flip_first_read))
    except (ValueError, KeyError, OSError, zipfile.BadZipFile) as exc:
        parser.exit(1, f"FAIL {exc}\n")
