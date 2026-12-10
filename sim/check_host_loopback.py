"""Inject known frame/fragment loss through the production CLI on IPv4 loopback."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import socket
import struct
import subprocess
import sys
import time


def main():
    host = Path(__file__).resolve().parents[1] / "scripts/pc_host_terminal.py"
    # Packet counters are also usable on a bare Python installation at the board.
    cli = [sys.executable, "-B", "-S", str(host), "--stats-only", "--bind", "127.0.0.1", "--udp-port", "0", "--seconds"]
    expected = {"complete_frames": 4, "missing_frames": 1, "partial_frames": 1,
                "unique_halves": 3841, "missing_halves": 1919, "duplicates": 2,
                "late_halves": 0, "discontinuities": 0, "edge_missing_halves": 0,
                "interior_missing_halves": 1919}
    with subprocess.Popen(cli + ["3"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as proc:
        with ThreadPoolExecutor(max_workers=1) as reader:
            try:
                startup = reader.submit(proc.stdout.readline).result(timeout=10)
                endpoint = re.match(r"Listening on UDP ([1-9][0-9]*)\.", startup)
                if not endpoint:
                    raise RuntimeError("Could not start loopback receiver: " + startup)
                port = int(endpoint.group(1))
                print(f"Stats-only subprocess listening on 127.0.0.1:{port}")
                with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sender:
                    for frame, count in ((100,960),(104,960),(106,1),(106,1),(108,960),(108,1),(110,960)):
                        for half in range(count):
                            tag = (half // 2) | ((half % 2) << 15)
                            sender.sendto(struct.pack(">4H",0xaa55,frame,tag,512) + bytes(1024), ("127.0.0.1",port))
                            if half % 16 == 0:
                                time.sleep(0.001)
                output, _ = proc.communicate(timeout=10)
            finally:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()
    final = next((line for line in output.splitlines() if line.startswith("Final ")), "")
    counts = {k: int(v) for k,v in (field.split("=") for field in final.split()[1:])}
    if proc.returncode or counts != expected:
        raise RuntimeError(f"Loopback counters differ: {output}")
    print(final)
    empty = subprocess.run(cli + ["0.2"], capture_output=True, text=True, timeout=10)
    if empty.returncode == 0 or not re.search(r"No valid UDP [1-9][0-9]* datagrams", empty.stderr):
        raise RuntimeError("Timer with no valid input did not reject the empty capture")
    print("PASS real UDP CLI loopback and bounded empty-capture negative control")


if __name__ == "__main__":
    main()
