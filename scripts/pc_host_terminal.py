"""Receive UDP 6102 half-lines. Space freezes, Z inspects the seam, U sends calibration."""
import argparse
import binascii
import socket
import struct
import time
from pathlib import Path

import cv2
import numpy as np

from fixed_golden_model import expand565
from uart_push_params import push


class FrameReceiver:
    def __init__(self, height=480, half=512):
        self.height = height
        self.half = half
        self.frames = {}
        self.newest = None
        self.completed = set()
        self.dropped = 0

    def feed(self, packet):
        if len(packet) != 8+2*self.half:
            return None
        magic, frame, tag, count = struct.unpack_from(">4H", packet)
        row, side = tag & 0x7fff, tag >> 15
        if magic != 0xaa55 or count != self.half or row >= self.height:
            return None
        if self.newest is None or 0 < (frame-self.newest)&65535 < 32768:
            self.newest = frame
            for old in list(self.frames):
                if (frame-old)&65535 > 2:
                    del self.frames[old]
                    self.dropped += 1
            self.completed = {f for f in self.completed if (frame-f)&65535 <= 2}
        if (self.newest-frame)&65535 > 2 or frame in self.completed:
            return None
        if frame not in self.frames:
            self.frames[frame] = (np.empty((self.height,self.half*2),np.uint16), set())
        image, seen = self.frames[frame]
        if tag not in seen:
            image[row,side*self.half:(side+1)*self.half] = np.frombuffer(packet, dtype=">u2",offset=8)
            seen.add(tag)
        if len(seen) == self.height*2:
            del self.frames[frame]
            self.completed.add(frame)
            return frame, image
        return None


def wire_check(path):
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
    from unittest.mock import patch
    with patch(__name__ + ".push", side_effect=OSError("simulated unplugged serial adapter")):
        assert not push_from_ui("calibration.json", "offline")

    rx=FrameReceiver(height=3)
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


def seam_panel(frame, pos):
    h,w=frame.shape[:2]
    start,end=max(0,pos-48),min(w,pos+48)
    crop=cv2.resize(frame[max(0,h//2-30):min(h,h//2+30),start:end],(480,240),interpolation=cv2.INTER_NEAREST)
    plot=np.zeros((160,480,3),np.uint8)
    profile=frame[h//2,start:end]
    colors=((240,90,50),(70,230,75),(40,70,245))
    for i,color in enumerate(colors):
        points=np.column_stack((np.linspace(0,479,len(profile)),148-profile[:,i].astype(float)*0.48)).astype(np.int32)
        cv2.polylines(plot,[points],False,color,1)
    line=cv2.cvtColor(frame[h//2:h//2+1],cv2.COLOR_BGR2GRAY)[0].astype(int)
    cv2.putText(plot,f"x={pos}  gray jump={abs(line[pos]-line[max(0,pos-1)])}",(10,20),0,.55,(230,230,230),1)
    return np.vstack((crop,plot))


def preview(args):
    rx=FrameReceiver()
    last=current=previous=None
    frozen=zoom=False
    next_ui=0.0
    with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,4<<20)
        sock.bind((args.bind,6102))
        sock.settimeout(0.03)
        print("Listening on UDP 6102. Esc exits, Space freezes, Z zooms, U pushes parameters.")
        while True:
            result=None
            try:
                result=rx.feed(sock.recv(2048))
            except socket.timeout:
                pass
            if result is not None:
                fid,image=result
                if last is not None and not 0<(fid-last)&65535<32768:
                    continue
                last=fid
                bgr=expand565(image).astype(np.uint8)[:,:,::-1].copy()
                gray=cv2.cvtColor(bgr,cv2.COLOR_BGR2GRAY)
                if not frozen:
                    current=bgr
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
                if key==32: frozen=not frozen
                if key==ord("z") and current is not None:
                    zoom=not zoom
                    if zoom: cv2.imshow("Seam",seam_panel(current,args.seam))
                    else: cv2.destroyWindow("Seam")
                if key in (ord("u"), ord("U")) and args.params and args.port:
                    push_from_ui(args.params, args.port)
    cv2.destroyAllWindows()


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--bind",default="0.0.0.0")
    p.add_argument("--port",help="Serial port for calibration update")
    p.add_argument("--params")
    p.add_argument("--seam",type=int,default=512)
    p.add_argument("--self-test",action="store_true")
    p.add_argument("--check-wire",type=Path)
    a=p.parse_args()
    if a.self_test: self_test()
    elif a.check_wire: wire_check(a.check_wire)
    elif 0<=a.seam<1024: preview(a)
    else: p.error("--seam must be 0..1023")


if __name__=="__main__":
    main()
