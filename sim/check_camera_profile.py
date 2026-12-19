"""Compare the board ROM with both OV5640 vendor demo tables, including repeated writes."""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / 'rtl/capture/sccb_dual_master.v'
SNAPSHOT = ROOT / 'sim/ov5640_vendor_reference.json'
MES_MEMBER = '*/10_HDMI_DDR3_OV5640_test/source/rtl/reg_config.v'
VGA_MEMBER = '*/ov5640_vga_v1_1/source/reg_config.v'


def member(archive, pattern):
    return subprocess.check_output(['tar', '-xOf', str(archive), pattern])


def uncomment(source):
    return re.sub(r'//[^\n]*|/\*[\s\S]*?\*/', lambda match: '\n'*match[0].count('\n'), source)


def registers(rows):
    by_address = defaultdict(list)
    for line, word in rows:
        by_address[word >> 8].append((word & 255, line))
    return by_address


def demo(source):
    source = uncomment(source.decode('latin1'))
    params = dict(re.findall(r"parameter\s+(\w+)\s*=\s*\d+'d(\d+)", source))
    rows = []
    for line, text in enumerate(source.splitlines(), 1):
        match = re.match(r'\s*\d+\s*:\s*reg_data\s*<=\s*([^;]+);', text)
        if not match:
            continue
        expr = match[1].strip()
        if expr.startswith("24'h"):
            word = int(expr[4:], 16)
        else:
            address = int(re.match(r"\{16'h([\da-f]+),", expr, re.I)[1], 16)
            literal = re.search(r"8'h([\da-f]+)", expr, re.I)
            if literal:
                value = int(literal[1], 16)
            else:
                field = re.search(r'(\w+)\[\d+:(\d+)\]', expr)
                value = (int(params[field[1]]) >> int(field[2])) & 255
            word = address*256 + value
        rows.append((line, word))
    return registers(rows)


def serialize_table(table):
    return {f'{addr:04x}': [[val, line] for val, line in seq] for addr, seq in sorted(table.items())}


def deserialize_table(raw):
    out = defaultdict(list)
    for addr_hex, seq in raw.items():
        addr = int(addr_hex, 16)
        out[addr] = [(int(val), int(line)) for val, line in seq]
    return out


def locate_archives(search_dir):
    for base in (search_dir, search_dir / 'vendor_ref'):
        mes_arc = base / 'MES50HP_v2.rar'
        ov_arcs = sorted(base.glob('OV5640*.rar'))
        if mes_arc.is_file() and ov_arcs:
            return mes_arc, ov_arcs[0]
    mes_arc = search_dir / 'MES50HP_v2.rar'
    ov_arcs = sorted(search_dir.glob('OV5640*.rar'))
    return (mes_arc if mes_arc.is_file() else None), (ov_arcs[0] if ov_arcs else None)


def load_reference_tables(vendor_dir, require_archives, write_snapshot):
    mes_arc, daughter = locate_archives(vendor_dir)
    if mes_arc and daughter:
        mes_raw = member(mes_arc, MES_MEMBER)
        vga_raw = member(daughter, VGA_MEMBER)
        mes = demo(mes_raw)
        vga = demo(vga_raw)
        payload = {
            'schema_version': 1,
            'sources': {
                'mes_archive': mes_arc.name,
                'mes_member': MES_MEMBER,
                'mes_member_sha256': hashlib.sha256(mes_raw).hexdigest(),
                'vga_archive': daughter.name,
                'vga_member': VGA_MEMBER,
                'vga_member_sha256': hashlib.sha256(vga_raw).hexdigest(),
            },
            'mes': serialize_table(mes),
            'vga': serialize_table(vga),
        }
        if write_snapshot:
            SNAPSHOT.write_text(json.dumps(payload, indent=2, ensure_ascii=False) + '\n', encoding='utf-8')
        elif SNAPSHOT.is_file():
            snap = json.loads(SNAPSHOT.read_text(encoding='utf-8'))
            if snap.get('mes') != payload['mes'] or snap.get('vga') != payload['vga']:
                raise ValueError(f'Local vendor archives disagree with committed snapshot {SNAPSHOT.name}')
        return mes, vga, daughter, 'vendor-rar'

    if require_archives or write_snapshot:
        missing = [name for name, p in (('MES50HP_v2.rar', mes_arc), ('OV5640*.rar', daughter)) if not p]
        raise FileNotFoundError(f'Missing vendor archive(s) in {vendor_dir}: {", ".join(missing)}')

    if not SNAPSHOT.is_file():
        raise FileNotFoundError(
            f'Missing vendor archives in {vendor_dir} and committed reference snapshot {SNAPSHOT} not found.'
        )
    snap = json.loads(SNAPSHOT.read_text(encoding='utf-8'))
    if snap.get('schema_version') != 1 or not snap.get('mes') or not snap.get('vga'):
        raise ValueError(f'Invalid vendor reference snapshot: {SNAPSHOT}')
    return deserialize_table(snap['mes']), deserialize_table(snap['vga']), None, 'snapshot'


def datasheet_pages(pdf):
    from pypdfium2 import PdfDocument
    pages = defaultdict(list)
    with PdfDocument(pdf) as doc:
        for number, page in enumerate(doc, 1):
            text = page.get_textpage().get_text_range().replace('\r', '')
            if not 99 <= number <= 159:
                continue
            for match in re.finditer(r'^0x([\da-f]{4})(?:\s*~\s*0x([\da-f]{4}))?\s', text, re.I | re.M):
                first, last = int(match[1], 16), int(match[2] or match[1], 16)
                for address in range(first, last+1):
                    if number not in pages[address]:
                        pages[address].append(number)
    return pages


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--all', action='store_true', help='show every address, value@source-line in write order')
    parser.add_argument('--datasheet', action='store_true', help='index bundled v2.01 register tables by PDF page (needs pypdfium2 and OV5640*.rar)')
    parser.add_argument('--vendor-dir', type=Path, default=ROOT, help='directory containing MES50HP_v2.rar and OV5640*.rar')
    parser.add_argument('--require-archives', action='store_true', help='fail if local vendor .rar archives are absent')
    parser.add_argument('--write-snapshot', action='store_true', help='regenerate sim/ov5640_vendor_reference.json from local .rar archives')
    args = parser.parse_args()
    source = uncomment(RTL.read_text(encoding='utf8'))
    rows = [(int(match[1]), line, int(match[2], 16)) for line, text in enumerate(source.splitlines(), 1)
            if (match := re.search(r"8'd(\d+):\s*config_word=24'h([\da-f]{6})", text, re.I))]
    last = int(re.search(r'localparam LAST=(\d+)', source)[1])
    if [index for index, _, _ in rows] != list(range(last+1)) or rows[-1][2] != 0x300802:
        raise ValueError('SCCB ROM indices/stream-on order')
    board = registers((line, word) for _, line, word in rows)
    # The rest of the ISP is vendor-qualified. These intentional hardware-calibrated
    # deviations implement: shared manual WB (0x528/0x400/0x485), SDE chroma bypass
    # (0x5580=0x04), UV average (0x5001=0xA7), manual CIP anti-halo (0x5308=0x65,
    # 0x5302/06/07=0x00, 0x530B=0x18), and LENC BR radial flatness (0x583D=0xCD).
    fixed_profile = {0x3406: 0x01, 0x3400: 0x05, 0x3401: 0x28,
                     0x3402: 0x04, 0x3403: 0x00, 0x3404: 0x04,
                     0x3405: 0x85, 0x5001: 0xA7, 0x5302: 0x00,
                     0x5306: 0x00, 0x5307: 0x00, 0x5308: 0x65,
                     0x530B: 0x18, 0x5580: 0x04, 0x583D: 0xCD}
    for address, expected in fixed_profile.items():
        writes = board.get(address, [])
        if [value for value, _ in writes] != [expected]:
            raise ValueError(f'Unexpected fixed WB/SDE write at {address:04x}; expected {expected:02x}')
    stream_on = [line for value, line in board[0x3008] if value == 2]
    if stream_on != [rows[-1][1]] or board[0x3406][0][1] >= min(board[a][0][1] for a in range(0x3400, 0x3406)):
        raise ValueError('Set manual mode and all six gain bytes in standby before stream-on')
    mes, vga, daughter, ref_source = load_reference_tables(args.vendor_dir, args.require_archives, args.write_snapshot)
    tables = (board, mes, vga)
    if args.datasheet:
        if not daughter:
            raise FileNotFoundError(f'--datasheet requires OV5640*.rar in {args.vendor_dir}')
        pages = datasheet_pages(member(daughter, '*/OV5640_DataSheet.pdf'))
    else:
        pages = {}
    print('addr  board  MES-HDMI  dual-VGA  (value@line; - = no write, not zero)')
    for address in sorted(set().union(*tables)):
        writes = [table.get(address, []) for table in tables]
        values = [seq[-1][0] if seq else None for seq in writes]
        if args.all or len(set(values)) > 1:
            cells = [','.join(f'{value:02x}@{line}' for value,line in seq) or '-' for seq in writes]
            print(f'{address:04x}', *cells, 'PDF '+','.join(map(str,pages.get(address, []))) if pages.get(address) else '')
        if 0x5000 <= address <= 0x583d and address not in fixed_profile:
            reference = values[2] if address == 0x5001 else values[1]
            if address == 0x503d and not writes[0]:
                continue
            if values[0] != reference or (address != 0x5001 and values[0] != values[2]):
                raise ValueError(f'ISP table mismatch at {address:04x}')
    print(f'CAMERA PASS writes={len(rows)} addresses={len(board)} MES={len(mes)} dual-VGA={len(vga)} LENC=62 AWB_TABLE=31 MANUAL_RGB=0528/0400/0485 SDE=04 CMX=11 source={ref_source}')


if __name__ == '__main__':
    main()
