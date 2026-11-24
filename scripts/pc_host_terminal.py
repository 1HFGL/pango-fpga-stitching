"""Receive UDP 6102 half-lines. Space freezes, Z inspects the seam, S saves a centered calibration PNG, U sends calibration."""
import argparse
import binascii
import socket
import struct
import time
from pathlib import Path

from uart_push_params import push


class FrameReceiver:
    def __init__(self, height=480, half=512, frame_step=2, assemble=True):
        if frame_step not in (1, 2):
            raise ValueError("frame_step must be 1 or 2")
        self.height = height
        self.half = half
        self.frame_step = frame_step
        self.assemble = assemble
        if assemble:
            import numpy
            self._np = numpy
        self.frames = {}
        self.newest = None
        self.oldest = None
        self.first_observed = None
        self.completed = set()
        self.dropped = 0  # Partially received frames, retained for existing callers.
        self.missing_frames = 0
        self.missing_halves = 0
        self.edge_missing_halves = 0
        self.duplicates = 0
        self.late_halves = 0
        self.unique_halves = 0
        self.complete_frames = 0
        self.discontinuities = 0

    def _retire_before(self, limit, closing=False):
        while self.oldest < limit:
            index = self.oldest
            if index in self.completed:
                self.completed.remove(index)
            elif index in self.frames:
                _, seen = self.frames.pop(index)
                self.dropped += 1
                missing = 2 * self.height - len(seen)
                self.missing_halves += missing
                if index == self.first_observed or (closing and index == self.newest):
                    self.edge_missing_halves += missing
            else:
                self.missing_frames += 1
                self.missing_halves += 2 * self.height
            self.oldest += self.frame_step

    def finish(self):
        """Close the observed interval without inferring losses after the last ID."""
        if self.newest is not None:
            self._retire_before(self.newest + 1, closing=True)
            self.newest = self.oldest = self.first_observed = None

    def summary(self):
        return (f"complete_frames={self.complete_frames} missing_frames={self.missing_frames} "
                f"partial_frames={self.dropped} unique_halves={self.unique_halves} "
                f"missing_halves={self.missing_halves} duplicates={self.duplicates} "
                f"late_halves={self.late_halves} discontinuities={self.discontinuities} "
                f"edge_missing_halves={self.edge_missing_halves} "
                f"interior_missing_halves={self.missing_halves-self.edge_missing_halves}")

    def feed(self, packet):
        if len(packet) != 8+2*self.half:
            return None
        magic, frame, tag, count = struct.unpack_from(">4H", packet)
        row, side = tag & 0x7fff, tag >> 15
        if magic != 0xaa55 or count != self.half or row >= self.height:
            return None
        index = frame
        if self.newest is not None:
            delta = ((frame - self.newest + 32768) & 65535) - 32768
            if delta < -2 or (delta < 0 and delta % self.frame_step):
                self.late_halves += 1
                return None
            if delta % self.frame_step:
                self.finish()
                self.discontinuities += 1
            else:
                index = self.newest + delta
        if self.newest is None:
            self.newest = self.oldest = self.first_observed = index
        elif index > self.newest:
            self.newest = index
            self._retire_before(index - 2)
        elif index < self.oldest:
            self.oldest = index  # An earlier ID arrived inside the initial reorder window.
            self.first_observed = min(self.first_observed, index)
        if index in self.completed:
            self.duplicates += 1
            return None
        if index not in self.frames:
            image = self._np.empty((self.height,self.half*2),self._np.uint16) if self.assemble else None
            self.frames[index] = image, set()
        image, seen = self.frames[index]
        if tag in seen:
            self.duplicates += 1
            return None
        if image is not None:
            image[row,side*self.half:(side+1)*self.half] = self._np.frombuffer(packet, dtype=">u2",offset=8)
        seen.add(tag)
        self.unique_halves += 1
        if len(seen) == self.height*2:
            del self.frames[index]
            self.completed.add(index)
            self.complete_frames += 1
            return frame, image
        return None


def wire_check(path):
    import numpy as np
    # Independent FCS oracle also validates the datagrams through the real receiver.
    rx = FrameReceiver(height=1)
    lines = path.read_text(encoding="ascii").splitlines()
    packet_count = 0
    for line in lines:
        raw = bytes.fromhex(line)
        assert raw[:8]==b"\x55"*7+b"\xd5"
        mac, fcs = raw[8:-4], int.from_bytes(raw[-4:],"little")
        assert binascii.crc32(mac)==fcs and mac[12:14]==b"\x08\x00"
        ip = mac[14:34]
        checksum = sum(struct.unpack(">10H",ip))
        while checksum>>16:
            checksum=(checksum&65535)+(checksum>>16)
        assert checksum==65535 and ip[9]==17 and int.from_bytes(ip[2:4],"big")==1060
        assert struct.unpack_from(">HHH",mac,34)==(6102,6102,1040)
        result = rx.feed(mac[42:])
        packet_count+=1
        if result is not None:
            expected=np.arange(1024,dtype=np.uint16)
            assert np.array_equal(result[1][0],expected)
    assert packet_count==2 and result is not None
    print("host wire oracle: 2 IPv4 checksums, 2 Ethernet FCS, 1024 ordered RGB565 pixels")


def push_from_ui(params, port):
    try:
        push(params, port)
    except (OSError, ValueError, KeyError, ImportError) as exc:
        print(f"UART update on {port} failed ({exc}). UDP preview continues.")
        return False
    print(f"UART parameters sent to {port}")
    return True


def self_test():
    import cv2
    import numpy as np
    from unittest.mock import patch
    with patch(__name__ + ".push", side_effect=OSError("simulated unplugged serial adapter")):
        assert not push_from_ui("calibration.json", "offline")
    sample = np.zeros((2, 8, 3), np.uint8)
    sample[:, 4:, 0] = 24
    with patch.object(cv2, 'putText', wraps=cv2.putText) as put_text:
        seam_panel(sample, 4)
        assert put_text.call_args.args[1].endswith('gray jump=6')

    rx=FrameReceiver(height=3, frame_step=1)
    data=np.arange(3072,dtype=np.uint16).reshape(3,1024)
    def fragment(frame,row,side):
        return struct.pack(">4H",0xaa55,frame,row|(side<<15),512)+data[row,side*512:(side+1)*512].astype(">u2").tobytes()
    rx.feed(fragment(65532,1,0))
    assert rx.feed(b"broken") is None
    for frame in (65535,0,1):
        assert rx.feed(fragment(frame,2,1)) is None
        for row in (2,0,1):
            for side in (1,0):
                result=rx.feed(fragment(frame,row,side))
        assert result[0]==frame and np.array_equal(result[1],data)
        assert rx.feed(fragment(frame,0,0)) is None
    assert rx.dropped==1
    print("host reassembly: reordered halves, duplicates, missing row, wrap 65535->0")
    loss = FrameReceiver()
    def send_frame(frame):
        for row in range(480):
            for side in (0, 1):
                loss.feed(struct.pack(">4H", 0xaa55, frame, row | side << 15, 512) + bytes(1024))
    send_frame(100)
    send_frame(104)
    loss.feed(fragment(106, 0, 0))
    loss.feed(fragment(106, 0, 0))
    send_frame(108)
    loss.feed(fragment(108, 0, 0))
    send_frame(110)
    assert loss.missing_frames == 1, "fully absent frame 102"
    assert loss.dropped == 1 and loss.missing_halves == 960 + 959
    assert loss.duplicates == 2 and loss.complete_frames == 4
    loss.finish()
    loss.finish()
    assert loss.missing_halves == 1919, "closing a run must be idempotent"
    print("host injected loss:", loss.summary())
    rx = FrameReceiver(height=1)
    for frame, side in ((65534, 0), (2, 0), (0, 1), (2, 1), (0, 0)):
        rx.feed(fragment(frame, 0, side))
    rx.feed(fragment(65534, 0, 1))
    rx.finish()
    assert (rx.complete_frames, rx.dropped, rx.missing_halves, rx.missing_frames, rx.late_halves) == (2,1,1,0,1)
    rx = FrameReceiver(height=1)
    for frame in (4, 2, 8, 6):
        for side in (0,1):
            rx.feed(fragment(frame, 0, side))
    rx.finish()
    assert rx.complete_frames == 4 and rx.missing_halves == 0
    rx = FrameReceiver(height=1, assemble=False)
    for frame, side in ((100,1), (102,0), (102,1), (104,0)):
        rx.feed(fragment(frame,0,side))
    rx.finish()
    assert rx.missing_halves == rx.edge_missing_halves == 2


def seam_panel(frame, pos):
    import cv2
    import numpy as np
    from fixed_golden_model import luma8
    h,w=frame.shape[:2]
    start,end=max(0,pos-48),min(w,pos+48)
    crop=cv2.resize(frame[max(0,h//2-30):min(h,h//2+30),start:end],(480,240),interpolation=cv2.INTER_NEAREST)
    plot=np.zeros((160,480,3),np.uint8)
    profile=frame[h//2,start:end]
    colors=((240,90,50),(70,230,75),(40,70,245))
    for i,color in enumerate(colors):
        points=np.column_stack((np.linspace(0,479,len(profile)),148-profile[:,i].astype(float)*0.48)).astype(np.int32)
        cv2.polylines(plot,[points],False,color,1)
    line=luma8(frame[h//2]).astype(np.int16)
    cv2.putText(plot,f"x={pos}  gray jump={abs(line[pos]-line[max(0,pos-1)])}",(10,20),0,.55,(230,230,230),1)
    return np.vstack((crop,plot))


def save_capture(frame, frame_id, directory):
    """Save the unmarked center crop of the displayed complete or frozen frame."""
    import cv2
    height, width = frame.shape[:2]
    if height != 480 or width < 640:
        raise ValueError(f"Cannot extract a 640x480 camera view from {width}x{height}")
    first = (width - 640) // 2
    ok, encoded = cv2.imencode(".png", frame[:, first:first+640])
    if not ok:
        raise OSError("PNG encoder failed")
    directory = Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / f"frame-{frame_id:05d}-{time.time_ns()}.png"
    with path.open("xb") as output:
        output.write(encoded.tobytes())
    return path


def preview(args):
    if not args.stats_only:
        import cv2
        import numpy as np
        from fixed_golden_model import expand565
        if hasattr(cv2,'currentUIFramework') and not cv2.currentUIFramework():
            raise SystemExit('OpenCV has no window backend. Install scripts/requirements.txt in a desktop environment, or use --stats-only.')
        # One BGR triplet per RGB565 code, shared across the whole capture.
        palette = expand565(np.arange(65536, dtype=np.uint16)).astype(np.uint8)[:, ::-1].copy()
    rx=FrameReceiver(frame_step=args.frame_step,assemble=not args.stats_only)
    last=current=current_id=previous=None
    frozen=zoom=False
    next_ui=0.0
    start=time.monotonic()
    next_report=start+1
    try:
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
            sock.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,4<<20)
            sock.bind((args.bind,6102))
            sock.settimeout(0.03)
            print("Listening on UDP 6102. Ctrl+C exits. Esc exits. S saves the 640x480 center, Z toggles seam zoom, R restarts statistics.",flush=True)
            while not args.seconds or time.monotonic()-start < args.seconds:
                result=None
                try:
                    result=rx.feed(sock.recv(2048))
                except socket.timeout:
                    pass
                now=time.monotonic()
                if now>=next_report:
                    print(rx.summary(),flush=True)
                    next_report=now+1
                if args.stats_only:
                    continue
                if result is not None:
                    fid,image=result
                    if last is not None and not 0<(fid-last)&65535<32768:
                        continue
                    last=fid
                    bgr=palette[image]
                    gray=cv2.cvtColor(bgr,cv2.COLOR_BGR2GRAY)
                    if not frozen:
                        current, current_id=bgr, fid
                        marked=current.copy()
                        if previous is not None:
                            change=cv2.threshold(cv2.absdiff(gray,previous),25,255,cv2.THRESH_BINARY)[1]
                            contours=cv2.findContours(change,cv2.RETR_EXTERNAL,cv2.CHAIN_APPROX_SIMPLE)[0]
                            for contour in contours:
                                x,y,w,h=cv2.boundingRect(contour)
                                if w*h>=180 and (x<192 or x+w>832):
                                    cv2.rectangle(marked,(x,y),(x+w,y+h),(0,170,255),2)
                        cv2.imshow("Panorama | blind-zone motion",marked)
                        if zoom:
                            cv2.imshow("Seam",seam_panel(current,args.seam))
                    previous=gray
                # Keep socket processing independent of display refresh.
                now=time.monotonic()
                if result is not None or now>=next_ui:
                    next_ui=now+0.03
                    key=cv2.waitKey(1)&255
                    if key in (27,ord("q")): break
                    if key in (ord("r"), ord("R")):
                        rx.finish()
                        print("Previous interval:",rx.summary(),flush=True)
                        rx=FrameReceiver(frame_step=args.frame_step)
                        last=current=current_id=previous=None
                    if key==32: frozen=not frozen
                    if key in (ord("s"), ord("S")) and current is not None:
                        try:
                            path = save_capture(current, current_id, getattr(args, "capture_dir", "."))
                            print(f"Saved {path}", flush=True)
                        except (OSError, ValueError, cv2.error) as exc:
                            print(f"Could not save frame {current_id}: {exc}", flush=True)
                    if key in (ord("z"), ord("Z")) and current is not None:
                        zoom=not zoom
                        if zoom: cv2.imshow("Seam",seam_panel(current,args.seam))
                        else: cv2.destroyWindow("Seam")
                    if key in (ord("u"), ord("U")) and args.params and args.port:
                        push_from_ui(args.params, args.port)
    except KeyboardInterrupt:
        pass
    finally:
        rx.finish()
        print("Final",rx.summary(),flush=True)
        if not args.stats_only:
            cv2.destroyAllWindows()
    if args.stats_only and args.seconds and not rx.unique_halves:
        raise SystemExit("No valid UDP 6102 datagrams in the measurement interval")


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--bind",default="0.0.0.0")
    p.add_argument("--port",help="Serial port for calibration update")
    p.add_argument("--params")
    p.add_argument("--seam",type=int,default=512)
    p.add_argument("--capture-dir", type=Path, default=Path("."), help="Directory for S-key lossless camera crops")
    p.add_argument("--stats-only", action="store_true", help="Count received half-lines without opening a window")
    p.add_argument("--seconds", type=float, default=0, help="Measurement duration; 0 runs until stopped")
    p.add_argument("--frame-step", type=int, choices=(1,2), default=2, help="FPGA frame divider (production: 2)")
    p.add_argument("--self-test",action="store_true")
    p.add_argument("--check-wire",type=Path)
    a=p.parse_args()
    if a.self_test: self_test()
    elif a.check_wire: wire_check(a.check_wire)
    elif a.seconds < 0: p.error("--seconds must be nonnegative")
    elif 0<=a.seam<1024: preview(a)
    else: p.error("--seam must be 0..1023")


if __name__=="__main__":
    main()
