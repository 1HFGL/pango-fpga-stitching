"""Decode HDMI and RGMII pad samples independently of the FPGA hierarchy."""
import argparse
import json
import struct
import zlib
from pathlib import Path
import numpy as np

CW,CH,PW,TOP,BOTTOM=272,40,416,48,88
CENTER=(PW-CW)//2


def decode_capture(raw):
    frames={}
    halves=0
    for line in raw.splitlines():
        packet=bytes.fromhex(line)
        assert len(packet)==58+PW+4
        assert packet[:8]==b'\x55'*7+b'\xd5' and packet[20:22]==b'\x08\x00'
        assert packet[31]==17 and int.from_bytes(packet[44:46],'big')==6102
        assert int.from_bytes(packet[46:48],'big')==16+PW
        assert zlib.crc32(packet[8:-4])==int.from_bytes(packet[-4:],'little')
        magic,frame,rowfield,count=struct.unpack('>4H',packet[50:58])
        row,half=rowfield&0x7fff,rowfield>>15
        assert magic==0xaa55 and count==PW//2 and row<CH
        image=frames.setdefault(frame,{})
        assert (row,half) not in image
        image[row,half]=np.frombuffer(packet[58:-4],'>u2').copy()
        halves+=1
    result={}
    for fid,image in frames.items():
        assert len(image)==2*CH,(fid,len(image))
        result[fid]=np.vstack([np.concatenate([image[row,side] for side in (0,1)]) for row in range(CH)])
    assert len(result)>=1
    return result,halves


def rgb565(rgb):
    return ((rgb>>8)&0xf800)|((rgb>>5)&0x07e0)|((rgb>>3)&0x001f)


def from_565(words):
    r,g,b=words>>11,(words>>5)&63,words&31
    return (((r<<3)|(r>>2))<<16)|(((g<<2)|(g>>4))<<8)|((b<<3)|(b>>2))


def expected_eye(stamp,eye):
    y,x=np.indices((CH,CW))
    g=(x+3*y+7*eye)&63
    b=(x//8+y+11*eye)&31
    if eye: g,b=g>>1,b>>1
    return (stamp<<11)|(g<<5)|b


def verify(raw, case):
    src=bytes.fromhex((raw/'bringup_screen.hex').read_text())
    channels=np.frombuffer(src,np.uint8).reshape(120,PW,3).astype(np.int32)
    screen=(channels[:,:,0]<<16)|(channels[:,:,1]<<8)|channels[:,:,2]
    # 8x14 visible glyph body for the DP state, bottom-bar cell 37.
    patch=screen[BOTTOM+16:BOTTOM+30,37*8:38*8]
    assert np.all(np.isin(patch,[0xffffff,0x203948]))
    white=patch==0xffffff
    for char,bits in [('1',0x11842108e),('0',0x3a33ae62e)]:
        expected=np.array([[bool((bits>>((6-y//2)*5+5-x))&1) if 1<=x<=5 else False for x in range(8)] for y in range(14)])
        if char==('1' if case==10 else '0'):assert np.array_equal(white,expected)
        else:assert not np.array_equal(white,expected)
    data,n=decode_capture((raw/'bringup_wire.hex').read_text())
    finding=dict(DP_glyph='1' if case==10 else '0',glyph_white=int(white.sum()),UDP_frames=len(data),FCS_verified=n)
    if case<9:
        eye=int(case>=7)
        roi=screen[TOP:TOP+CH,CENTER:CENTER+CW]
        stamp=int(roi[0,1])>>19
        assert stamp>0 and np.array_equal(roi,from_565(expected_eye(stamp,eye)))
        finding['hdmi_clean_pixels']=int(roi.size)
        per_frame=[]
        for fid,img in data.items():
            roi=img[:,CENTER:CENTER+CW]
            stamp=int(roi[0,1])>>11
            assert stamp>0
            clean=expected_eye(stamp,eye)
            assert np.array_equal(roi,clean),(case,fid,int((roi!=clean).sum()))
            changed=roi!=clean
            per_frame.append(dict(frame_id=fid,stamp=stamp,pixels=int(roi.size),changed=int(changed.sum())))
        assert len(data)==2 and n==160 and all(r['changed']==0 for r in per_frame)
        finding.update(UDP=per_frame)
    return finding

if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("case", type=int, choices=(*range(5, 11), 14))
    case = parser.parse_args().case
    print("PINS case", case, json.dumps(verify(Path.cwd(), case)))
