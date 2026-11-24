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
    if not isinstance(params, dict):
        raise ValueError('Calibration must be a JSON object')
    commands = []
    for key, base in (("h_l", 0), ("h_r", 16)):
        words = params.get(key)
        if not isinstance(words,(list,tuple)) or len(words) != 9 or any(type(v) is not int or not -(1<<27) <= v < (1<<27) for v in words):
            raise ValueError(f"{key} must contain nine signed 28-bit coefficients")
        commands.extend(packet(base+i, v) for i, v in enumerate(words))
    width = 2048
    if 'panorama' in params:
        size = params['panorama']
        if (not isinstance(size,(list,tuple)) or len(size)!=2 or any(type(v) is not int or v<=0 for v in size)
                or size[0]>2048):
            raise ValueError('Invalid panorama dimensions')
        width = size[0]
    start, end = params.get("ov_x_start"), params.get("ov_x_end")
    if type(start) is not int or type(end) is not int or not 0 <= start <= end < width:
        raise ValueError("Invalid overlap bounds")
    return b"".join(commands + [packet(32, start), packet(33, end), packet(255, 0)])


def send_payload(link, payload):
    if link.write(payload) != len(payload):
        raise OSError('Short serial write')
    link.flush()


def push(path, port=None):
    payload = encode(json.loads(Path(path).read_text(encoding="utf-8")))
    if port:
        import serial
        with serial.Serial(port, 115200, bytesize=8, parity="N", stopbits=1, write_timeout=1) as link:
            send_payload(link,payload)
    return payload


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("params", nargs="?")
    p.add_argument("--port")
    p.add_argument("--out", type=Path)
    p.add_argument("--self-test", action="store_true")
    args = p.parse_args()
    if not (args.port or args.out or args.self_test):
        p.error("Specify --port COMx or --out FILE")
    if args.self_test and not (args.params or args.port or args.out):
        identity = [65536,0,0,0,65536,0,0,0,65536]
        payload = encode(dict(h_l=identity, h_r=[65536,0,-25165824,*identity[3:]], ov_x_start=384, ov_x_end=639))
    else:
        try:
            payload = push(args.params or 'calibration.json', args.port)
        except (OSError, ValueError, ImportError) as exc:
            p.error(str(exc))
    if args.out:
        args.out.write_bytes(payload)
    if args.self_test:
        frames = [payload[i:i+8] for i in range(0, len(payload), 8)]
        assert [f[2] for f in frames] == [*range(9), *range(16,25), 32, 33, 255]
        assert all(f[:2] == b"\xaa\x55" and functools.reduce(operator.xor,f)==0 for f in frames)
        assert packet(0x12,-25165824).hex()=="aa5512fe80000093"
        try:
            import serial
        except ImportError:
            serial = None
        if serial is not None:
            with serial.serial_for_url('loop://',baudrate=115200,timeout=1,write_timeout=1) as loop:
                send_payload(loop,payload)
                if loop.read(len(payload)) != payload:
                    raise OSError('UART loopback returned different bytes')
            print(f'pySerial loopback verified {len(payload)} bytes')
    print(f"UART {len(payload)//8} packets, {len(payload)} bytes, wire_time_ms={len(payload)*10000/115200:.3f}")


if __name__ == "__main__":
    main()
