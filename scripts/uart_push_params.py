"""Encode and send the frame-atomic AA55 register update at 115200 8N1."""
import argparse
import functools
import json
import operator
import struct
from pathlib import Path


def packet(reg, value):
    prefix = struct.pack(">HB I", 0xaa55, reg, value & 0xffffffff)
    return prefix + bytes([functools.reduce(operator.xor, prefix)])


def encode(params):
    commands = []
    for key, base in (("h_l", 0), ("h_r", 16)):
        words = params[key]
        if len(words) != 9 or any(type(v) is not int or not -(1<<27) <= v < (1<<27) for v in words):
            raise ValueError(f"{key} must contain nine signed 28-bit coefficients")
        commands.extend(packet(base+i, v) for i, v in enumerate(words))
    start, end = params["ov_x_start"], params["ov_x_end"]
    if type(start) is not int or type(end) is not int or not 0 <= start <= end < 2048:
        raise ValueError("Invalid overlap bounds")
    return b"".join(commands + [packet(32, start), packet(33, end), packet(255, 0)])


def push(path, port=None):
    payload = encode(json.loads(Path(path).read_text(encoding="utf-8")))
    if port:
        import serial
        with serial.Serial(port, 115200, bytesize=8, parity="N", stopbits=1, write_timeout=1) as link:
            if link.write(payload) != len(payload):
                raise OSError("Short serial write")
            link.flush()
    return payload


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("params", nargs="?", default="calibration.json")
    p.add_argument("--port")
    p.add_argument("--out", type=Path)
    p.add_argument("--self-test", action="store_true")
    args = p.parse_args()
    if not (args.port or args.out or args.self_test):
        p.error("Specify --port COMx or --out FILE")
    payload = push(args.params, args.port)
    if args.out:
        args.out.write_bytes(payload)
    if args.self_test:
        frames = [payload[i:i+8] for i in range(0, len(payload), 8)]
        assert [f[2] for f in frames] == [*range(9), *range(16,25), 32, 33, 255]
        assert all(f[:2] == b"\xaa\x55" and functools.reduce(operator.xor,f)==0 for f in frames)
        assert packet(0x12,-25165824).hex()=="aa5512fe80000093"
    print(f"UART {len(payload)//8} packets, {len(payload)} bytes, wire_time_ms={len(payload)*10000/115200:.3f}")


if __name__ == "__main__":
    main()
