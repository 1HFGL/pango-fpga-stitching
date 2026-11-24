"""Integer Q12.16 inverse warp, Q12.4 coordinates and RGB565 filtering oracle."""
import argparse
import json
from pathlib import Path

import numpy as np
from PIL import Image


def rgb565(rgb):
    p = np.asarray(rgb, dtype=np.uint16)
    return ((p[..., 0] >> 3) << 11) | ((p[..., 1] >> 2) << 5) | (p[..., 2] >> 3)


def expand565(p):
    p = np.asarray(p, dtype=np.int64)
    r, g, b = p >> 11, (p >> 5) & 63, p & 31
    return np.stack(((r<<3)|(r>>2), (g<<2)|(g>>4), (b<<3)|(b>>2)), axis=-1)


def luma8(pixels):
    """FPGA Y8. R and B have equal weights, so RGB and BGR are equivalent."""
    p = np.asarray(pixels, dtype=np.uint16)
    return ((p[..., 0] + 2*p[..., 1] + p[..., 2]) >> 2).astype(np.uint8)


def homography_coords(matrix, x, y, w, h):
    """Quantized Q12.4 projection and the in-bounds region for all four taps."""
    a, b, c, d, e, f, g, i, j = matrix
    den = g*x + i*y + j
    safe = np.where(den == 0, 1, den)
    u = ((a*x + b*y + c)*16) // safe
    v = ((d*x + e*y + f)*16) // safe
    valid = (den != 0) & (u >= 0) & (v >= 0) & (u < (w-1)*16) & (v < (h-1)*16)
    return valid, u, v


def project(src, matrix, x, y, width, view, eye):
    h, w = src.shape
    if view in (1, 2):
        u, v = (x-(width-w)//2)*16, y*16
        ok = (view == eye+1) & (u>=0) & (v>=0) & (u<w*16) & (v<h*16)
    else:
        ok, u, v = homography_coords(matrix, x, y, w, h)
    u, v = np.where(ok,u,0), np.where(ok,v,0)
    xi, yi = u>>4, v>>4
    xj, yj = np.minimum(xi+1,w-1), np.minimum(yi+1,h-1)
    fx, fy = (u&15)[...,None], (v&15)[...,None]
    top = expand565(src[yi,xi])*(16-fx) + expand565(src[yi,xj])*fx
    bottom = expand565(src[yj,xi])*(16-fx) + expand565(src[yj,xj])*fx
    rgb = np.where(ok[...,None], (top*(16-fy)+bottom*fy+128)>>8, 0)
    return ok,u,v,rgb


def gain_step(left, right, mask, gains):
    clean = mask & np.all((left>=10)&(left<=245)&(right>=10)&(right<=245), axis=-1)
    if not np.any(clean):
        return gains
    sums = np.stack([im[clean].sum(0,dtype=np.int64) for im in (left,right)])
    target = np.clip(sums.sum(0)*256//sums,128,2048)
    delta = target-gains
    return gains+np.sign(delta)*((np.abs(delta)+7)//8)


def apply_gain(rgb, gain):
    return np.clip((rgb * gain + 256) >> 9, 0, 255)


def combine(pair, x, start, end, gains, mode=1, seam=None):
    (lv,_,_,l), (rv,_,_,r) = pair
    l = apply_gain(l, gains[0])
    r = apply_gain(r, gains[1])
    if mode == 0:
        alpha = np.where(x<(start+end)//2,0,256)
    elif mode == 2 and seam is not None:
        alpha = np.clip((x-seam+16)*8,0,256)
    else:
        alpha = np.clip((x-start)*256//max(1,end-start),0,256)
    mixed = (l*(256-alpha[...,None])+r*alpha[...,None]+128)>>8
    return np.where((lv&rv)[...,None],mixed,np.where(lv[...,None],l,np.where(rv[...,None],r,[24,32,40]))).astype(np.uint8)


def seam_metrics(image, pair, gains, mid):
    previous=max(0,mid-1)
    columns=[previous,mid]
    y8=luma8(image[:,columns]).astype(np.int16)
    jumps=np.abs(y8[:,1]-y8[:,0])
    flat=np.full(image.shape[0],mid>0,dtype=bool)
    for (valid,_,_,rgb),gain in zip(pair,gains):
        eye=luma8(apply_gain(rgb[:,columns],gain))
        flat &= valid[:,columns].all(axis=1) & (eye[:,0]==eye[:,1])
    return dict(seam_x=mid, max_gray_step=int(jumps.max()), mean_gray_step=float(jumps.mean()),
                flat_overlap_rows=int(flat.sum()), flat_max_gray_step=int(jumps[flat].max()) if flat.any() else None)


def vectors(directory):
    w, h, width = 48, 48, 72
    y, x = np.indices((h,w))
    src = [(((x*7+y*3+k*11)&31)<<11) | (((x*5+y*9+k*13)&63)<<5) |
           ((x*13+y*7+k*3)&31) for k in (0,1)]
    matrices = [[64321,831,19531,-415,64920,32639,7,-13,65536],
                [65670,-632,-1203317,371,64605,16037,-11,9,65536]]
    for name,im in zip(("left","right"),src):
        np.savetxt(directory/f"{name}.hex",im.ravel(),fmt="%04x")
    y,x = np.indices((h,width),dtype=np.int64)
    total = valid = 0
    with (directory/"warp.hex").open("w",encoding="ascii") as out, (directory/"matrices.hex").open("w",encoding="ascii") as coeff:
        for scene,view in enumerate((0,1,2,3,0,0,0)):
            m = np.array(matrices)
            if scene==3:
                m = -m
            if scene==4:
                m[0,6:] = 0
            if scene==5:
                m[1,6:] = [2048,0,-65536]
            if scene==6:
                m[0]=[65536,0,0,-37100,65536,26*65536,4,-2,65536]
                m[1]=[65536,0,0,37100,65536,0,4,-2,65536]
            for val in m.ravel():
                print(f"{int(val)&0xfffffff:07x}",file=coeff)
            pair=[project(src[k],m[k],x,y,width,view,k) for k in (0,1)]
            for l,r in zip(zip(*(p.reshape(-1,3) if p.ndim==3 else p.ravel() for p in pair[0])),
                           zip(*(p.reshape(-1,3) if p.ndim==3 else p.ravel() for p in pair[1]))):
                flags = int(l[0])*2+int(r[0])
                coords = "".join(f"{int(v):04x}" for v in (l[1],l[2],r[1],r[2]))
                colors = "".join(f"{int(v):02x}" for v in (*l[3],*r[3]))
                out.write(f"{flags:x}{coords}{colors}\n")
                total += 1
                valid += int(l[0])+int(r[0])
    print(f"oracle pixels={total} valid_eye_samples={valid} scenes=7")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--vectors",type=Path)
    parser.add_argument("--frames",type=Path)
    parser.add_argument("--out",type=Path,default=Path("panorama.png"))
    parser.add_argument("--params",type=Path)
    parser.add_argument("--left")
    parser.add_argument("--right")
    args=parser.parse_args()
    if args.vectors:
        vectors(args.vectors)
    elif args.frames:
        args.out.mkdir(parents=True,exist_ok=True)
        for name in ("view0", "view1", "view2", "view3", "view0_osd"):
            p=args.frames/f"{name}.ppm"
            with Image.open(p) as im:
                im.load()
                im.save(args.out/f"{name}.png")
                print(f"HDMI frame {name} {im.width}x{im.height}")
    elif args.params and args.left and args.right:
        cfg=json.loads(args.params.read_text(encoding="utf-8"))
        width,h=cfg["panorama"]
        y,x=np.indices((h,width),dtype=np.int64)
        sources = []
        for path in (args.left, args.right):
            with Image.open(path) as image:
                if 'camera' in cfg and tuple(cfg['camera']) != image.size:
                    parser.error(f"{path}: expected calibrated image size {cfg['camera']}, got {image.size}")
                sources.append(rgb565(image.convert('RGB')))
        if sources[0].shape != sources[1].shape:
            parser.error('Left and right images must have the same dimensions')
        start,end=cfg["ov_x_start"],cfg["ov_x_end"]
        if not 0 <= start <= end < width:
            parser.error('Overlap must lie within the calibrated panorama')
        pair=[project(src,cfg[key],x,y,width,0,k) for k,(src,key) in enumerate(zip(sources,('h_l','h_r')))]
        coord_errors = []
        rgb_errors = []
        for k, key in enumerate(("float_h_l","float_h_r")):
            if key not in cfg:
                continue
            a,b,c,d,e,f,g,i,j=cfg[key]
            valid,u,v,filtered=pair[k]
            den=g*x+i*y+j
            fu=(a*x+b*y+c)/np.where(den!=0,den,1)
            fv=(d*x+e*y+f)/np.where(den!=0,den,1)
            source=expand565(sources[k])
            common=valid & (den!=0) & (fu>=0) & (fv>=0) & (fu<source.shape[1]-1) & (fv<source.shape[0]-1)
            if not common.any():
                raise ValueError("No common valid fixed/float samples")
            fu,fv=fu[common],fv[common]
            ix,iy=np.floor(fu).astype(int),np.floor(fv).astype(int)
            dx,dy=(fu-ix)[:,None],(fv-iy)[:,None]
            top=source[iy,ix]*(1-dx)+source[iy,ix+1]*dx
            bottom=source[iy+1,ix]*(1-dx)+source[iy+1,ix+1]*dx
            reference=top*(1-dy)+bottom*dy
            rgb_errors.append(float(np.abs(filtered[common]-reference).max()))
            coord_errors.append(float(np.abs(fv-v[common]/16).max()))
        gains=np.full((2,3),512)
        for _ in range(64):
            gains=gain_step(pair[0][3],pair[1][3],pair[0][0]&pair[1][0],gains)
        im=combine(pair,x,start,end,gains)
        Image.fromarray(im).save(args.out)
        mid=(start+end)//2
        print(json.dumps(dict(float_vs_fixed_max_channel=rgb_errors, vertical_quantization_px=coord_errors,
                              **seam_metrics(im,pair,gains,mid),
                              measured_calibration_row_error_px=cfg.get("row_error_max_px"),gains=gains.tolist())))
    else:
        parser.error("Use --vectors DIR, --frames DIR, or --params JSON --left IMG --right IMG")


if __name__=="__main__":
    main()
