"""Inject blocked UVC drivers and switch sources without accepting retired samples."""
import sys
import threading
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from pc_host_gui import HostSession


class Capture:
    def __init__(self, level, block_first=False):
        self.image = np.full((600, 1024, 3), level, np.uint8)
        self.block_first = block_first
        self.calls = 0
        self.blocked = threading.Event()
        self.resume = threading.Event()
        self.released = threading.Event()

    def read(self):
        self.calls += 1
        if self.block_first or self.calls > 1:
            self.blocked.set()
            self.resume.wait(15)
        time.sleep(0.01)
        return True, self.image

    def release(self):
        self.released.set()


def wait_until(condition):
    deadline = time.monotonic() + 4
    while not condition():
        assert time.monotonic() < deadline, "Timed out waiting for capture state"
        time.sleep(0.01)


def empty(session):
    assert not session.telemetry()["has_frame"], "A frame from the previous source is still current"
    assert not session.capture_calib_eye("left")[0], "An old frame could be saved as a new eye capture"
    try:
        session.export_acceptance()
    except ValueError:
        return
    raise AssertionError("Export should require a frame from the new source")


def check_blocked_read(session, next_source):
    old, new = Capture(11), Capture(123, block_first=True)
    try:
        assert session.start_capture(frame_source=old)[0]
        assert old.blocked.wait(4)
        assert session.get_display_frame()[1][0, 0, 0] == 11
        if next_source == "udp":
            assert session.start_listening(bind="127.0.0.1", udp_port=0)[0]
        else:
            assert session.start_capture(frame_source=new)[0]
            assert new.blocked.wait(4)
        empty(session)
        old.resume.set()   # A final successful read returns after the new session was published.
        assert old.released.wait(3), "Cancelled capture worker survived a source switch"
        empty(session)
        if next_source == "uvc":
            new.resume.set()
            wait_until(lambda: session.telemetry()["has_frame"])
            assert session.telemetry()["capturing"]
            assert session.get_display_frame()[1][0, 0, 0] == 123
        print(f"PASS blocked UVC read -> {next_source}: empty before first frame; late pixels and status ignored")
    finally:
        old.resume.set()
        new.resume.set()
        session.stop_all_sources()


def check_blocked_open(session):
    late = Capture(27)
    new = Capture(144)
    new.resume.set()
    opening, unblock = threading.Event(), threading.Event()
    result = []

    def open_late(*args, **kwargs):
        opening.set()
        unblock.wait(15)
        return late

    try:
        with patch("pc_host_gui.open_capture_device", open_late), patch("pc_host_gui.capture_device_info", return_value={}):
            first = threading.Thread(target=lambda: result.append(session.start_capture()), daemon=True)
            first.start()
            assert opening.wait(3)
            assert session.start_capture(frame_source=new)[0]
            wait_until(lambda: session.telemetry()["has_frame"])
            # The old startup timeout must retire only its own open operation.
            first.join(8)
            assert result and not result[0][0]
            assert session.telemetry()["capturing"]
            unblock.set()
            assert late.released.wait(3)
            assert late.calls == 0 and session.telemetry()["capturing"]
            assert session.get_display_frame()[1][0, 0, 0] == 144
        print("PASS blocked UVC open -> UVC: cancelled start exits; retired handle released with zero reads")
    finally:
        unblock.set()
        late.resume.set()
        session.stop_all_sources()


if __name__ == "__main__":
    with TemporaryDirectory() as folder:
        session = HostSession(capture_dir=folder)
        check_blocked_read(session, "uvc")
        check_blocked_read(session, "udp")
        check_blocked_open(session)
