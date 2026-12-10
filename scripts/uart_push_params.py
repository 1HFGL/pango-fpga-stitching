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


def matrix_words(params, key, legacy_key):
    if not isinstance(params, dict):
        raise ValueError("Calibration must be a JSON object")
    words = params.get(key, params.get(legacy_key))
    if (not isinstance(words, (list, tuple)) or len(words) != 9 or
            any(type(v) is not int or not -(1 << 27) <= v < (1 << 27) for v in words)):
        raise ValueError(f"{key} must contain nine signed 28-bit coefficients")
    return words


def frame_size(params, key, defaults):
    fallback = (params.get(key + "_width", defaults[0]), params.get(key + "_height", defaults[1]))
    size = params.get(key, fallback)
    if (not isinstance(size, (list, tuple)) or len(size) != 2 or
            any(type(v) is not int or not 2 <= v <= 2048 for v in size)):
        raise ValueError(f"Invalid {key} dimensions")
    return size


def overlap_bounds(params, width):
    start, end = params.get("ov_x_start"), params.get("ov_x_end")
    if type(start) is not int or type(end) is not int or not 0 <= start <= end < width:
        raise ValueError("Invalid overlap bounds")
    return start, end


def mapping_safety(params):
    # The network statistics and offline encoder also run on bare Python.
    from fixed_golden_model import calibration_quality, mapping_metrics, video_window_safety

    left = matrix_words(params, "h_l", "h_left")
    right = matrix_words(params, "h_r", "h_right")
    width, height = frame_size(params, "camera", (640, 480))
    pano_width, pano_height = frame_size(params, "panorama", (1024, height))
    if (width, height, pano_width, pano_height) != (640, 480, 1024, 480):
        raise ValueError("UART blocked: the video board uses 640x480 cameras and a 1024x480 panorama")
    start, end = overlap_bounds(params, pano_width)
    metrics = mapping_metrics(left, right, width, height, pano_width)
    metrics.update(calibration_quality(params, left, right, width, height))
    metrics.update(video_window_safety(params, left, right, width, height, pano_width, start, end))
    metrics["safe_for_uart"] = metrics["safe_for_uart"] and metrics["quality_safe"] and metrics["video_window_safe"]
    return metrics


def encode(params):
    commands = []
    for key, alias, base in (("h_l", "h_left", 0), ("h_r", "h_right", 16)):
        words = matrix_words(params, key, alias)
        commands.extend(packet(base+i, v) for i, v in enumerate(words))
    width = 2048
    if 'panorama' in params:
        size = params['panorama']
        if (not isinstance(size,(list,tuple)) or len(size)!=2 or any(type(v) is not int or v<=0 for v in size)
                or size[0]>2048):
            raise ValueError('Invalid panorama dimensions')
        width = size[0]
    start, end = overlap_bounds(params, width)
    return b"".join(commands + [packet(32, start), packet(33, end), packet(255, 0)])


def send_payload(link, payload):
    if link.write(payload) != len(payload):
        raise OSError('Short serial write')
    link.flush()


def push(path, port=None):
    params = json.loads(Path(path).read_text(encoding="utf-8"))
    payload = encode(params)
    if port:
        metrics = mapping_safety(params)
        if metrics["required_source_rows"] > 32 or not metrics["cache_safe"]:
            deadlines = [f"{eye}: output row {late['output_row']} needs {late['required_row']}, "
                         f"delivered through {late['delivered_through']}" for eye, window in metrics["row_window"].items()
                         if (late := window["worst_delivery"])]
            message = (f"UART blocked: {metrics['required_source_rows']} source rows, "
                       f"{metrics['cache_miss_pixels']} cache-miss pixels")
            raise ValueError("; ".join([message, *deadlines]))
        if not metrics["coverage_safe"]:
            raise ValueError(f"UART blocked: check both camera views, midline coverage "
                             f"{metrics['covered_mid_columns']}/{metrics['panorama_width']}")
        if not metrics["quality_safe"]:
            raise ValueError(f"UART blocked: {metrics['quality_reason']}")
        if not metrics["video_window_safe"]:
            raise ValueError(f"UART blocked: {metrics['video_window_reason']}")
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
