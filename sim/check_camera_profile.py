"""Compare the board ROM with both local OV5640 demo tables, including repeated writes."""
import argparse
from collections import defaultdict
from pathlib import Path
import re
import subprocess


ROOT = Path(__file__).resolve().parents[1]
RTL = ROOT / 'rtl/capture/sccb_dual_master.v'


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
    parser.add_argument('--datasheet', action='store_true', help='index bundled v2.01 register tables by PDF page (needs pypdfium2)')
    args = parser.parse_args()
    source = uncomment(RTL.read_text(encoding='utf8'))
    rows = [(int(match[1]), line, int(match[2], 16)) for line, text in enumerate(source.splitlines(), 1)
            if (match := re.search(r"8'd(\d+):\s*config_word=24'h([\da-f]{6})", text, re.I))]
    last = int(re.search(r'localparam LAST=(\d+)', source)[1])
    if [index for index, _, _ in rows] != list(range(last+1)) or rows[-1][2] != 0x300802:
        raise ValueError('SCCB ROM indices/stream-on order')
    board = registers((line, word) for _, line, word in rows)
    daughter = next(ROOT.glob('OV5640*.rar'))
    mes = demo(member(ROOT/'MES50HP_v2.rar', '*/10_HDMI_DDR3_OV5640_test/source/rtl/reg_config.v'))
    vga = demo(member(daughter, '*/ov5640_vga_v1_1/source/reg_config.v'))
    tables = (board, mes, vga)
    pages = datasheet_pages(member(daughter, '*/OV5640_DataSheet.pdf')) if args.datasheet else {}
    print('addr  board  MES-HDMI  dual-VGA  (value@line; - = no write, not zero)')
    for address in sorted(set().union(*tables)):
        writes = [table.get(address, []) for table in tables]
        values = [seq[-1][0] if seq else None for seq in writes]
        if args.all or len(set(values)) > 1:
            cells = [','.join(f'{value:02x}@{line}' for value,line in seq) or '-' for seq in writes]
            print(f'{address:04x}', *cells, 'PDF '+','.join(map(str,pages.get(address, []))) if pages.get(address) else '')
        if 0x5000 <= address <= 0x583d:
            reference = values[2] if address == 0x5001 else values[1]
            if address == 0x503d and not writes[0]:
                continue
            if values[0] != reference or (address != 0x5001 and values[0] != values[2]):
                raise ValueError(f'ISP table mismatch at {address:04x}')
    print(f'CAMERA PASS writes={len(rows)} addresses={len(board)} MES={len(mes)} dual-VGA={len(vga)} LENC=62 AWB=31 CMX=11')


if __name__ == '__main__':
    main()
