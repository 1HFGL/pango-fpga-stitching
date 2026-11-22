"""Read detailed path corners in 2021.4 and 2022.2 native PDS reports."""
import codecs
import re


def read_pds_text(path):
    raw = path.read_bytes()
    encoding = "utf-16" if raw.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)) else "utf-8-sig"
    return raw.decode(encoding, errors="replace").replace("\r\n", "\n")


def timing_paths(text):
    sections = re.split(r"(?m)^[ \t]*(Slow|Fast) Corner[ \t]*\r?$", text)
    for section_corner, section in [(None, sections[0]), *zip(sections[1::2], sections[2::2])]:
        for block in section.split("Startpoint  : ")[1:]:
            header = re.search(r"(?m)^Path Type\s+: (min|max)(?: \((fast|slow) corner\))?[ \t]*\r?$", block)
            if not header:
                raise ValueError("Missing native path type")
            corner = section_corner.lower() if section_corner else header[2]
            if not corner or (header[2] and header[2] != corner):
                raise ValueError("Missing or inconsistent native timing corner")
            yield header[1], corner, block
