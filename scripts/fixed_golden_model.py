"""Integer Q12.16 inverse warp, Q12.4 coordinates and RGB565 filtering oracle."""
import argparse
import json
from pathlib import Path

import numpy as np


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


def row_window(matrix, width, height, pano_width, win_rows=32, prefetch_ahead=12, valid_canvas=None):
    """At SOF preload during V_SYNC + V_BP + PANO_Y0; thereafter budget one completed row per line.

    Idle periods cannot be banked past the request horizon. A refill invalidates its old slot
    before row_done exposes the new tag, so neither tag is guaranteed during that line.
    """
    x = np.arange(pano_width, dtype=np.int64)
    required = exceeded = 0
    peak_row = None
    preload_periods = 7 + 14 + 48
    next_row = min(height, win_rows, preload_periods)
    horizon = win_rows - 1
    prev_line_min_y = 0
    have_previous = False
    cache_miss_pixels = 0
    cache_miss_rows = 0
    first_miss_row = None

    delivery_miss_rows = 0
    worst_delivery = None
    for y in range(height):
        valid, _, v = homography_coords(matrix, x, y, width, height)
        if valid_canvas is not None:
            valid_canvas[y] |= valid
        rows = v[valid] >> 4
        protect_limit = prev_line_min_y + win_rows - 1 if have_previous else win_rows
        if rows.size:
            min_r, max_r = int(rows.min()), int(rows.max())
            # Both floor(v) and floor(v)+1 are fetched by the four-bank sampler.
            count = (max_r - min_r) + 2
            exceeded += int(count > win_rows)
            if count > required:
                required, peak_row = count, y

            late = rows + 1 >= next_row
            horizon = max(horizon, max_r + prefetch_ahead)
            refilling = next_row < min(height, horizon + 1, protect_limit)
            row_misses = int(np.count_nonzero(late | (rows < next_row + refilling - win_rows)))
            if row_misses:
                cache_miss_pixels += row_misses
                cache_miss_rows += 1
                if first_miss_row is None:
                    first_miss_row = y
            if late.any():
                delivery_miss_rows += 1
                lag = max_r + 2 - next_row
                if worst_delivery is None or lag > worst_delivery["short_by"]:
                    worst_delivery = dict(output_row=y, required_row=max_r + 1,
                                          delivered_through=next_row - 1, short_by=lag)
        if next_row < min(height, horizon + 1, protect_limit):
            next_row += 1
        if rows.size:
            prev_line_min_y = min_r
            have_previous = True
    return dict(max_row_v_span=max(0, required - 2), required_source_rows=required,
                peak_output_row=peak_row, exceeding_output_rows=exceeded,
                cache_miss_pixels=cache_miss_pixels, cache_miss_rows=cache_miss_rows,
                first_miss_row=first_miss_row, delivery_miss_rows=delivery_miss_rows,
                worst_delivery=worst_delivery, cache_safe=(cache_miss_pixels == 0))


def mapping_metrics(h_l, h_r, width, height, pano_width):
    """Check fixed-point sampling in scan order and each eye's field of view."""
    canvas = np.zeros((height,pano_width),dtype=bool)
    windows = {eye: row_window(matrix, width, height, pano_width, valid_canvas=canvas)
               for eye, matrix in (("left", h_l), ("right", h_r))}
    x = np.arange(pano_width, dtype=np.int64)
    y = height // 2
    left = homography_coords(h_l, x, y, width, height)[0]
    right = homography_coords(h_r, x, y, width, height)[0]
    covered = int(np.count_nonzero(left | right))
    # Bilinear sampling loses the final neighbour at the source edge. A wider
    # panorama needs additional field of view unless its midline is already full.
    new_view = bool(np.any(left & ~right) and np.any(right & ~left))
    coverage_safe = bool(np.any(left & right)) and (
        pano_width <= width or covered >= pano_width - 1 or new_view)
    required = max(w["required_source_rows"] for w in windows.values())
    misses = sum(w["cache_miss_pixels"] for w in windows.values())
    return dict(row_window=windows, required_source_rows=required,
                max_row_v_span=max(w["max_row_v_span"] for w in windows.values()),
                cache_safe=misses == 0, cache_miss_pixels=misses,
                coverage_safe=coverage_safe, covered_mid_columns=covered,
                overlap_mid_columns=int(np.count_nonzero(left & right)),
                covered_canvas_pixels=int(canvas.sum()), canvas_pixels=int(canvas.size),
                covered_canvas_columns=int(np.count_nonzero(canvas.any(axis=0))),
                covered_canvas_rows=int(np.count_nonzero(canvas.any(axis=1))),
                panorama_width=pano_width,
                safe_for_uart=required <= 32 and misses == 0 and coverage_safe)


VERTICAL_BINS = 6
ROW_PEAK_LIMIT = 2.0
ROW_RMS_LIMIT = 0.6


def panorama_points(h, image_points):
    coords = np.column_stack((image_points, np.ones(len(image_points)))) @ np.linalg.inv(h).T
    if np.any(np.abs(coords[:, 2]) < 1e-9):
        raise ValueError("Feature crosses projective horizon")
    return coords[:, :2] / coords[:, 2:]


def distribution(points, height):
    if not len(points):
        return 0.0, 0
    y = points[:, 1]
    bins = np.clip((y * VERTICAL_BINS / height).astype(int), 0, VERTICAL_BINS - 1)
    return float(np.ptp(y) / height), int(np.unique(bins).size)


def nominal_overlap(left, right, width, height, pano_width):
    """Derive register limits from both camera footprints on the panorama."""
    corners = np.array([[0, 0], [width-1, 0], [0, height-1], [width-1, height-1]], dtype=float)
    edges = []
    for words in (left, right):
        matrix = np.asarray(words, dtype=float).reshape(3, 3) / 65536
        x = panorama_points(matrix, corners)[:, 0]
        edges.append([int(np.rint(x[[0, 2]].mean())), int(np.rint(x[[1, 3]].mean()))])
    return max(0, edges[0][0], edges[1][0]), min(pano_width-1, edges[0][1], edges[1][1])


def video_window_safety(params, left, right, width, height, pano_width, start, end):
    """Verify the window registers and optical evidence on the deployed raster."""
    result = dict(video_window_safe=False, video_window_reason="Unsupported video-board dimensions")
    if (width, height, pano_width) != (640, 480, 1024):
        return result
    try:
        lo, hi = nominal_overlap(left, right, width, height, pano_width)
    except (np.linalg.LinAlgError, ValueError, OverflowError):
        result["video_window_reason"] = "Undefined camera footprint"
        return result
    if not lo <= start < end <= hi:
        result["video_window_reason"] = f"Fusion window {start}..{end} outside usable camera overlap {lo}..{hi}"
        return result
    x = np.arange(pano_width, dtype=np.int64)
    counts = np.zeros(pano_width, dtype=np.int64)
    for first in range(0, height, 32):
        y = np.arange(first, min(height, first+32), dtype=np.int64)[:, None]
        valid_l = homography_coords(left, x, y, width, height)[0]
        valid_r = homography_coords(right, x, y, width, height)[0]
        counts += np.count_nonzero(valid_l & valid_r, axis=0)
    usable = int(counts[start:end+1].sum())
    area = pano_width * height
    # If the optics cannot supply 15%, preserve the nominal usable area and
    # report the shortfall separately from electrical/geometry safety.
    required = min((15 * area + 99) // 100, int(counts[lo:hi+1].sum()))
    result.update(fusion_valid_pixels=usable, fusion_fraction=usable/area,
                  optical_overlap_fraction=int(counts.sum())/area)
    if usable == 0 or usable < required:
        result["video_window_reason"] = f"Fusion window supplies {usable} shared pixels; need {required}"
        return result
    observations = params.get("observations")
    if not isinstance(observations, dict):
        result["video_window_reason"] = "Missing calibration evidence in the fusion window"
        return result
    matrices = [np.asarray(h, dtype=float).reshape(3, 3) / 65536 for h in (left, right)]
    counts_in_window = {}
    for group in ("train", "development", "holdout"):
        points = np.asarray(observations.get(group, []), dtype=float)
        if points.ndim != 2 or points.shape[1] != 4:
            result["video_window_reason"] = f"Missing {group} observations in the fusion window"
            return result
        pair = [panorama_points(h, points[:, off:off+2]) for h, off in zip(matrices, (0, 2))]
        keep = np.ones(len(points), dtype=bool)
        for positions in pair:
            keep &= (positions[:, 0] >= start) & (positions[:, 0] < end+1)
            keep &= (positions[:, 1] >= 0) & (positions[:, 1] < height)
        counts_in_window[group] = int(keep.sum())
        result["fusion_observations"] = counts_in_window
        if any(distribution(positions[keep], height)[1] < 2 for positions in pair):
            result["video_window_reason"] = f"Insufficient vertical {group} evidence inside the selected fusion window"
            return result
    result.update(video_window_safe=True, video_window_reason="OK")
    return result


def relative_fit(rows, width, height, model):
    """Fit the declared relative camera model in normalized camera coordinates."""
    scale = np.diag([1/width,1/height,1.])
    xy,uv = rows[:,:2]/[width,height],rows[:,2:]/[width,height]
    design = np.column_stack((xy,np.ones(len(xy))))
    if model=="affine":
        num,_,rank,_ = np.linalg.lstsq(design,uv,rcond=None)
        if rank < 3:
            raise ValueError("Degenerate affine support")
        h = np.vstack((num.T,[0,0,1]))
    else:
        den_xy = xy[:,:1] if model=="yaw_homography" else xy
        zero = np.zeros_like(design)
        system = np.vstack((np.column_stack((design,zero,-uv[:,0:1]*den_xy)),
                            np.column_stack((zero,design,-uv[:,1:2]*den_xy))))
        sol,_,rank,_ = np.linalg.lstsq(system,uv.T.ravel(),rcond=None)
        if rank < system.shape[1]:
            raise ValueError("Degenerate projective support")
        h = np.r_[sol, [0,1] if model=="yaw_homography" else [1]].reshape(3,3)
    return np.linalg.solve(scale,h @ scale)


def extrapolation_error(pairs, left, right, width, height, model):
    """Compare train-only fits with disjoint vertical thirds omitted over the common view."""
    def fit(rows):
        return relative_fit(rows,width,height,model)
    y,x = np.meshgrid(np.linspace(0,height-1,13),np.linspace(0,width-1,19),indexing="ij")
    grid = np.column_stack((x.ravel(),y.ravel()))
    pano = panorama_points(right,grid)
    other = panorama_points(np.linalg.inv(left),pano)
    grid = grid[((other >= 0) & (other < [width,height])).all(axis=1)]
    if len(grid) < 4:
        raise ValueError("Insufficient overlap grid")
    ref = panorama_points(fit(pairs),grid)[:,1]
    peak = 0.
    ordered = np.argsort(pairs[:,1])
    for band in np.array_split(ordered,3):
        keep = np.ones(len(pairs), dtype=bool)
        keep[band] = False
        est = panorama_points(fit(pairs[keep]),grid)[:,1]
        peak = max(peak,float(np.max(np.abs(est-ref))))
    return peak


def calibration_quality(params, left, right, width, height, *, selecting=False):
    """Replay evidence against the actual register words, including held-out observations."""
    result = dict(quality_safe=False, quality_reason="Missing calibration evidence; recalibrate",
                  train_count=0, holdout_count=0, vertical_span_fraction=0.,
                  vertical_bins_occupied=0, vertical_bins_total=VERTICAL_BINS,
                  holdout_row_max_px=None, holdout_row_rms_px=None)
    evidence = params.get("observations")
    if evidence is None:
        return result
    if not isinstance(evidence, dict):
        raise ValueError("Invalid calibration evidence")
    mats = [np.asarray(h, dtype=float).reshape(3, 3) / 65536 for h in (left, right)]
    model = params.get("model")
    if model not in ("homography", "yaw_homography", "affine"):
        raise ValueError("Missing calibration model type")
    if model == "affine" and any(np.any(h[2, :2] != 0) for h in mats):
        raise ValueError("Affine model has perspective coefficients")
    if model == "yaw_homography" and any(h[2,1] != 0 for h in mats):
        raise ValueError("Yaw homography requires c21=0")
    groups = []
    names = ["train","development"] if selecting else ["train","holdout","development"]
    for name in names:
        try:
            pairs = np.asarray(evidence.get(name, []), dtype=float)
        except (TypeError,ValueError) as exc:
            raise ValueError(f"Invalid {name} point pairs") from exc
        if pairs.size == 0:
            pairs = np.empty((0, 4))
        if pairs.ndim != 2 or pairs.shape[1] != 4 or not np.isfinite(pairs).all():
            raise ValueError(f"Invalid {name} point pairs")
        if np.any(pairs < 0) or np.any(pairs >= [width, height, width, height]):
            raise ValueError(f"{name} point outside the camera")
        groups.append(pairs)
    combined = np.vstack(groups)
    if any(len(np.unique(combined[:, side:side+2], axis=0)) != len(combined) for side in (0, 2)):
        result["quality_reason"] = "Repeated training or hold-out observations"
        return result
    for name,pairs in zip(names,groups):
        result[name+"_count"] = len(pairs)
    if len(groups[0]) < 6 or any(len(p)<4 for p in groups[1:]):
        result["quality_reason"] = "Too few independent training or hold-out observations"
        return result
    try:
        for name, pairs in zip(names, groups):
            lhs = panorama_points(mats[0], pairs[:, :2])
            rhs = panorama_points(mats[1], pairs[:, 2:])
            err = np.abs(rhs[:, 1] - lhs[:, 1])
            result[name+"_row_max_px"] = float(err.max())
            result[name+"_row_rms_px"] = float(np.sqrt(np.mean(err**2)))
            result[name+"_outliers"] = int(np.count_nonzero((err>ROW_PEAK_LIMIT) | (np.abs(rhs[:,0]-lhs[:,0])>4)))
            if not np.isfinite(err).all() or np.max(np.abs(rhs[:, 0]-lhs[:, 0])) > 4:
                result["quality_reason"] = "Correspondences do not agree in the overlap"
                return result
    except (np.linalg.LinAlgError, ValueError):
        result["quality_reason"] = "Degenerate calibration mapping"
        return result
    # Both projections observe the overlap. Use the less well covered eye;
    # a dense central cluster alone cannot constrain extrapolation to the image edges.
    spans = [distribution(groups[0][:, off:off+2], height) for off in (0, 2)]
    held_spans = [distribution(group[:,off:off+2],height) for group in groups[1:] for off in (0,2)]
    result["vertical_span_fraction"] = min(s for s, _ in spans)
    result["vertical_bins_occupied"] = min(b for _, b in spans)
    method = params.get("method")
    if method not in ("chessboard", "orb"):
        result["quality_reason"] = "Unknown calibration feature source"
        return result
    min_span, min_bins = (0.2, 2) if method=="chessboard" else (0.45, 4)
    if model == "affine":
        min_span, min_bins = 0.12, 2
    if (result["vertical_span_fraction"] < min_span or result["vertical_bins_occupied"] < min_bins or
            min(b for _, b in held_spans) < 2):
        result["quality_reason"] = "Insufficient vertical overlap span or occupied bins"
        return result
    for name in names:
        if result[name+"_row_max_px"] > ROW_PEAK_LIMIT or result[name+"_row_rms_px"] >= ROW_RMS_LIMIT:
            result["quality_reason"] = f"{name} row error exceeds limit"
            return result
    try:
        extrapolation = extrapolation_error(groups[0], *mats, width, height, model)
    except (ValueError, np.linalg.LinAlgError):
        result["quality_reason"] = "Unstable overlap extrapolation"
        return result
    result["extrapolation_peak_px"] = extrapolation
    if extrapolation > ROW_PEAK_LIMIT:
        result["quality_reason"] = "Unstable overlap extrapolation"
        return result
    result.update(quality_safe=True, quality_reason="OK")
    return result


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
    clean &= np.abs(luma8(left).astype(np.int16)-luma8(right).astype(np.int16)) <= 96
    if np.count_nonzero(clean) < 32:
        return gains
    sums = np.stack([im[clean].sum(0,dtype=np.int64) for im in (left,right)])
    target = np.clip(sums.sum(0)*256//sums,128,2048)
    delta = target-gains
    return gains+np.sign(delta)*np.minimum(8,(np.abs(delta)+15)//16)


def apply_gain(rgb, gain):
    return np.clip((rgb * gain + 256) >> 9, 0, 255)


def _low5_row(rgb, valid):
    """Bit-exact RTL 5-tap [1,2,2,2,1]/8 horizontal low-pass with validity clamping."""
    w = rgb.shape[-2]
    idx = np.arange(w)
    m1_ok = np.where(idx >= 1, np.take(valid, np.maximum(idx - 1, 0), axis=-1), False)
    m2_ok = m1_ok & np.where(idx >= 2, np.take(valid, np.maximum(idx - 2, 0), axis=-1), False)
    p1_ok = np.where(idx + 1 < w, np.take(valid, np.minimum(idx + 1, w - 1), axis=-1), False)
    p2_ok = p1_ok & np.where(idx + 2 < w, np.take(valid, np.minimum(idx + 2, w - 1), axis=-1), False)
    lm1 = np.where(m1_ok[..., None], np.take(rgb, np.maximum(idx - 1, 0), axis=-2), rgb)
    lm2 = np.where(m2_ok[..., None], np.take(rgb, np.maximum(idx - 2, 0), axis=-2), lm1)
    lp1 = np.where(p1_ok[..., None], np.take(rgb, np.minimum(idx + 1, w - 1), axis=-2), rgb)
    lp2 = np.where(p2_ok[..., None], np.take(rgb, np.minimum(idx + 2, w - 1), axis=-2), lp1)
    return (lm2 + 2 * lm1 + 2 * rgb + 2 * lp1 + lp2 + 4) >> 3


def combine(pair, x, start, end, gains, mode=1, seam=None, previous_seam=None):
    """Blend one seam position per output row; history is for the same enabled window."""
    (lv,_,_,l), (rv,_,_,r) = pair
    l = apply_gain(l, gains[0])
    r = apply_gain(r, gains[1])
    ready = (seam is not None or previous_seam is not None) and 33 <= end-start+1 <= 256
    path = None
    if ready:
        def row_positions(p):
            positions = np.asarray(p,dtype=np.int64)
            return positions[:,None] if positions.ndim == 1 and np.ndim(x) == 2 else positions

        path = row_positions(previous_seam if seam is None else seam)
        if seam is not None and previous_seam is not None:
            previous = row_positions(previous_seam)
            drift = path-previous
            path = previous+np.where(np.abs(drift)>2,2*np.sign(drift),0)
    if mode == 0:
        alpha = np.where(x<(start+end)//2,0,256)
    elif mode in (2, 3) and ready:
        alpha = np.clip((x-path+16)*8,0,256)
    else:
        alpha = np.clip((x-start)*256//max(1,end-start),0,256)
    if mode == 3:
        low_l = _low5_row(l, lv)
        low_r = _low5_row(r, rv)
        base_mix = (low_l*(256-alpha[...,None])+low_r*alpha[...,None]+128)>>8
        sharp_sel = x >= (path if ready else (start+end)//2)
        high_orig = np.where(sharp_sel[...,None], r, l)
        high_low = np.where(sharp_sel[...,None], low_r, low_l)
        mixed = np.clip(base_mix + (high_orig - high_low), np.minimum(l, r), np.maximum(l, r))
    else:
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
        raw16 = np.frombuffer(np.ascontiguousarray(im.ravel(), dtype=">u2").tobytes().hex().encode("ascii"), dtype=np.uint8)
        buf = np.empty((im.size, 5), dtype=np.uint8)
        buf[:, :4] = raw16.reshape(-1, 4)
        buf[:, 4] = 10
        (directory/f"{name}.hex").write_bytes(buf.tobytes())
    y,x = np.indices((h,width),dtype=np.int64)
    total = valid = 0
    coeff_lines = []
    warp_chunks = []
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
        coeff_lines.extend(f"{int(val)&0xfffffff:07x}\n" for val in m.ravel())
        pair=[project(src[k],m[k],x,y,width,view,k) for k in (0,1)]
        l_ok, l_u, l_v, l_rgb = pair[0]
        r_ok, r_u, r_v, r_rgb = pair[1]
        n = h * width
        flags = (l_ok.ravel().astype(np.uint8) * 2 + r_ok.ravel().astype(np.uint8))
        # Pack each row into 15 bytes -> 30 hex chars; drop leading nibble so width is 29 hex chars (114 bits).
        packed = np.empty((n, 15), dtype=np.uint8)
        packed[:, 0] = flags
        packed[:, 1:3] = np.ascontiguousarray(l_u.ravel(), dtype=">u2").view(np.uint8).reshape(n, 2)
        packed[:, 3:5] = np.ascontiguousarray(l_v.ravel(), dtype=">u2").view(np.uint8).reshape(n, 2)
        packed[:, 5:7] = np.ascontiguousarray(r_u.ravel(), dtype=">u2").view(np.uint8).reshape(n, 2)
        packed[:, 7:9] = np.ascontiguousarray(r_v.ravel(), dtype=">u2").view(np.uint8).reshape(n, 2)
        packed[:, 9:12] = l_rgb.reshape(n, 3).astype(np.uint8)
        packed[:, 12:15] = r_rgb.reshape(n, 3).astype(np.uint8)
        hex_mat = np.frombuffer(packed.tobytes().hex().encode("ascii"), dtype=np.uint8).reshape(n, 30)
        lines = np.empty((n, 30), dtype=np.uint8)
        lines[:, :29] = hex_mat[:, 1:30]
        lines[:, 29] = 10
        warp_chunks.append(lines.tobytes())
        total += n
        valid += int(l_ok.sum()) + int(r_ok.sum())
    (directory/"matrices.hex").write_text("".join(coeff_lines), encoding="ascii")
    (directory/"warp.hex").write_bytes(b"".join(warp_chunks))
    print(f"oracle pixels={total} valid_eye_samples={valid} scenes=7")


def main():
    from PIL import Image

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
        training=pair[0][0]&pair[1][0]&(x>=start)&(x<=end)
        for _ in range(64):
            gains=gain_step(pair[0][3],pair[1][3],training,gains)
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
