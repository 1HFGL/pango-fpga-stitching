"""Run from the source root. Python 3 + NumPy + Pillow + iverilog/vvp."""
import argparse, csv, io, subprocess, tempfile, zipfile
from pathlib import Path
import numpy as np
from PIL import Image

parser = argparse.ArgumentParser()
parser.add_argument("--photos", nargs=2, help="LIVE and P04 photos, original dimensions")
parser.add_argument("--scenes", help="test_scenes zip")
parser.add_argument("--csv", default="replay.csv")
args = parser.parse_args()
iy, ix = np.indices((112,112))
u, v = (ix+8.5)/128, (iy+8.5)/128
frames = {}

def synthetic():
    a = np.full((18,112,112),0x1808080,dtype=np.int32)
    a[0] = 0x1283128  # shaded green
    a[1] = 0x1323632  # slightly green grey
    a[2] = 0x18a684a  # brown
    a[3] = 0x1ffffff  # blown highlights
    a[4] = 0x120a020  # green
    a[5,82:] = 0x1000000  # dark band outside C
    a[12,:,:56] = 0x120a020
    a[12,82:] = 0x1000000  # partial 50% coverage
    a[13,56:] = 0x1000000  # too little visible
    a[14,82:] = 0  # invalid geometry, not an optical black
    a[15,:30] = 0x1000000  # top only
    a[16,82:] = 0x1ffffff
    a[17,68:] = 0x1000000  # just above 60%
    frames["control"] = a
    frames["reset"] = np.full_like(a,0x1808080)
    frames["reset"][12:,78:] = 0x1ffffff  # previous black counts must be cleared

def sample(image, grid=None):
    a = np.asarray(image.convert("RGB"),dtype=np.int32)
    h,w = a.shape[:2]
    cells = []
    for k in range(18):
        row,col = divmod(k,6)
        if grid:
            xx,yy = grid
            x = xx[col]+u*(xx[col+1]-xx[col])
            t = (x-xx[0])/(xx[-1]-xx[0])
            top,bottom = (left+(right-left)*t for left,right in yy[row:row+2])
            y = top + v*(bottom-top)
            # Ignore approximate OSD badge, including colored text.
            mask = ~((u<0.49)&(v<0.18))
        else:
            # Center crop to 1024:480. No camera, warp or screen simulation.
            scale = min(w/1024,h/480)
            x = (w-1024*scale)/2+(128+128*(col+u))*scale
            y = (h-480*scale)/2+(48+128*(row+v))*scale
            mask = np.ones_like(ix)
        r,g,b = a[y.astype(int),x.astype(int)].transpose(2,0,1)
        cells.append((mask.astype(np.int32)<<24)+(r<<16)+(g<<8)+b)
    return np.stack(cells)

def reference(cell):
    mask = (cell>>24)!=0
    r,g,b = [(cell>>s)&255 for s in (16,8,0)]
    y = (r+2*g+b)//4
    valid = mask & (y>=28) & (y<=235)
    black = mask & (iy>=56) & (y<20)
    exg = 2*g-r-b
    green = (g>r)&(g>b)
    shade = (y<96)&(g-b>=5)&(exg>=np.maximum(12,y//4))
    return valid.sum(), black.sum(), [(valid&green&pred).sum() for pred in (exg>=24,(exg>=24)|shade)]

synthetic()
if args.photos:
    grids = [([170,436,692,943,1178,1409,1630],[(229,280),(471,500),(716,715),(960,934)]),
             ([165,419,659,901,1130,1353,1570],[(403,419),(633,633),(863,844),(1090,1052)])]
    for name,path,grid in zip(["LIVE","P04"],args.photos,grids):
        image = Image.open(path)
        if image.width != 1920:
            raise ValueError("Use the original 1920px wide screen photos")
        frames[name] = sample(image,grid)
if args.scenes:
    with zipfile.ZipFile(args.scenes) as z:
        for path in sorted(p for p in z.namelist() if p.lower().endswith(".png")):
            name = Path(path).stem
            cells = sample(Image.open(io.BytesIO(z.read(path))))
            frames[name] = cells
            # Sensitivity to dimmer RGB inputs, not a camera model.
            frames[name+"_halfRGB"] = 0x1000000 | ((cells & 0xfefefe)>>1)

with tempfile.TemporaryDirectory(dir=".") as temp:
    top = "tb_veg_replay"
    subprocess.run(["iverilog","-g2005","-Irtl/include","-s",top,"-o",str(Path(temp)/"test.vvp"),
                    "rtl/common/stitch_primitives.v","rtl/stitch/veg_monitor.v","sim/"+top+".v"],check=True)
    with open(Path(temp)/"pixels.hex","w",encoding="ascii") as f:
        for cells in frames.values():
            raster = cells.reshape(3,6,112,112).transpose(0,2,1,3)
            np.savetxt(f,raster.reshape(-1),fmt="%07x")
    result = subprocess.check_output(["vvp","test.vvp","+frames="+str(len(frames))],cwd=temp,text=True,timeout=600)
    if "REPLAY DONE" not in result:
        raise RuntimeError(result[-500:])
rows = []
for line in result.splitlines():
    if not line.startswith("CELL "):
        continue
    fr,k,v0,c0,v1,c1 = map(int,line.split()[1:])
    assert fr*18+k == len(rows)
    name = list(frames)[fr]
    n,black,counts = reference(frames[name][k])
    got = [c0 if v0 else "--",c1 if v1 else "--"]
    for mode in (0,1):
        ok = n>=11290 or (mode and k>=12 and n>=7527 and n+black>=11290)
        want = (100*counts[mode]+n//2)//n if ok else "--"
        assert got[mode]==want,(name,k,mode,got[mode],want)
    rows.append([name,"ABC"[k//6]+str(1+k%6),n,black if k>=12 else 0,*got])
assert len(rows)==18*len(frames)
assert [r[-2:] for r in rows[:6]]==[[0,100],[0,0],[0,0],["--","--"],[100,100],["--","--"]]
assert [r[-2:] for r in rows[12:18]]==[["--",50]]+[["--","--"]]*4+[["--",0]]
assert all(r[-2:]==["--","--"] for r in rows[30:36])
with open(args.csv,"w",newline="",encoding="utf-8-sig") as f:
    csv.writer(f).writerows([["scene","cell","valid_pixels","lower_black_C","legacy_pct","field_pct"],*rows])
for fr,name in enumerate(frames):
    chunk = rows[18*fr:18*(fr+1)]
    print(name," ".join(f"{r[1]}={r[-2]}->{r[-1]}" for r in chunk))
print("PASS",len(rows)*2,"RTL coverage and validity checks")
