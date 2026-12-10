"""Exercise the legacy GUI receiver over real IPv4 loopback with no external NIC."""
from contextlib import closing
from pathlib import Path
import socket
import struct
import sys
import time

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from pc_host_gui import HostSession


def send_frame(port):
    # Big-endian RGB565 red/blue halves in reverse row order.
    red_blue = (b"\xf8\x00" * 512, b"\x00\x1f" * 512)
    with closing(socket.socket(socket.AF_INET, socket.SOCK_DGRAM)) as sender:
        for row in reversed(range(480)):
            for side in (1, 0):
                header = struct.pack(">4H", 0xaa55, 12, row | side << 15, 512)
                sender.sendto(header + red_blue[side], ("127.0.0.1", port))
            if row % 16 == 0:
                time.sleep(0.001)


def main():
    session = HostSession(bind="127.0.0.1", udp_port=0)
    session.blind_enabled = False
    other = HostSession(bind="127.0.0.1", udp_port=0)
    try:
        ok, detail = other.start_listening()
        assert ok, detail
        occupied = other.udp_port
        assert occupied > 0
        ok, detail = session.start_listening(udp_port=occupied)
        assert not ok and not session.telemetry()["listening"], detail
        print(f"PASS occupied port {occupied}: concurrent bind was refused ({detail})")
        for trial in range(1, 4):
            ok, detail = session.start_listening(udp_port=0)
            assert ok and session.udp_port not in (0, occupied), detail
            port = session.udp_port
            previous_seq = session.get_display_frame()[0]
            send_frame(port)
            deadline = time.monotonic() + 4.0
            while session.get_display_frame()[0] == previous_seq and time.monotonic() < deadline:
                time.sleep(0.01)
            counters = session.telemetry()
            assert counters["complete_frames"] == 1 and counters["unique_halves"] == 960, counters
            assert counters["partial_frames"] == 0 and counters["discontinuities"] == 0, counters
            seq, bgr, *_ = session.get_display_frame()
            assert seq > previous_seq
            assert bgr.shape == (480, 1024, 3)
            assert np.all(bgr[:, :512] == (0, 0, 255)) and np.all(bgr[:, 512:] == (255, 0, 0))
            worker = session._rx_thread
            start = time.monotonic()
            session.stop_listening()
            elapsed = time.monotonic() - start
            assert not worker.is_alive() and elapsed < 2.0 and not session.telemetry()["listening"]
            print(f"PASS round {trial}: 127.0.0.1:{port}, 960 real half-lines, "
                  f"491520 exact pixels, empty-queue stop {elapsed*1000:.1f} ms")
    finally:
        session.stop_listening()
        other.stop_listening()
    print("legacy UDP loopback PASS")


if __name__ == "__main__":
    main()
