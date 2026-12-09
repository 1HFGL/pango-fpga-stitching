"""Estimate panorama-to-camera homographies from a planar checkerboard or textured stereo pair."""
import argparse
import os
import time
import json
import sys
from pathlib import Path

# These CLI images are host arrays. Avoid Windows OpenCL device initialization
# for the first checkerboard search; an explicit runtime selection takes priority.
if __name__ == "__main__" and sys.platform == "win32":
    os.environ.setdefault("OPENCV_OPENCL_RUNTIME","disabled")
import cv2
import numpy as np
from fixed_golden_model import (calibration_quality, mapping_metrics, nominal_overlap, panorama_points,
                                relative_fit, row_window, video_window_safety)


COMMON_CHESSBOARD_GRIDS = ((11, 8), (9, 6), (8, 6), (7, 5))
ORB_ROW_RMS_LIMIT = 0.6


def read_image(path):
    image = cv2.imdecode(np.fromfile(path, np.uint8), cv2.IMREAD_COLOR)
    if image is None:
        raise ValueError(f"Unreadable image {path}")
    return image


def corners(image, grid):
    gray = cv2.cvtColor(image, cv2.COLOR_BGR2GRAY)
    found, pts = cv2.findChessboardCornersSB(gray, grid, cv2.CALIB_CB_NORMALIZE_IMAGE)
    if not found:
        raise ValueError(f"Could not locate {grid} inner corners in both views")
    return pts.reshape(-1, 2)


def find_chessboard_pair(left, right, grid=None):
    """Locate stereo chessboard inner corners, auto-trying official Q12-50-3 (11x8) and common sizes."""
    gray_l = cv2.cvtColor(left, cv2.COLOR_BGR2GRAY)
    gray_r = cv2.cvtColor(right, cv2.COLOR_BGR2GRAY)
    candidates = [tuple(grid)] if grid is not None else list(COMMON_CHESSBOARD_GRIDS)
    flags = cv2.CALIB_CB_NORMALIZE_IMAGE
    for cand in candidates:
        found_l, pts_l = cv2.findChessboardCornersSB(gray_l, cand, flags)
        if not found_l:
            continue
        found_r, pts_r = cv2.findChessboardCornersSB(gray_r, cand, flags)
        if found_r:
            return pts_l.reshape(-1, 2), pts_r.reshape(-1, 2), cand
    raise ValueError(f"Could not locate chessboard inner corners ({candidates}) in both views")


def orb_matches(left, right):
    gray_l = cv2.cvtColor(left, cv2.COLOR_BGR2GRAY)
    gray_r = cv2.cvtColor(right, cv2.COLOR_BGR2GRAY)
    orb = cv2.ORB_create(nfeatures=2000, nlevels=4, scaleFactor=1.2)
    kp_l, des_l = orb.detectAndCompute(gray_l, None)
    kp_r, des_r = orb.detectAndCompute(gray_r, None)
    if des_l is None or des_r is None or len(kp_l) < 12 or len(kp_r) < 12:
        raise ValueError("Insufficient ORB features in both views")
    matcher = cv2.BFMatcher(cv2.NORM_HAMMING)
    knn = matcher.knnMatch(des_l, des_r, k=2)
    reverse = matcher.knnMatch(des_r, des_l, k=2)
    reciprocal = {p[0].queryIdx: p[0].trainIdx for p in reverse
                  if len(p) == 2 and p[0].distance < .75*p[1].distance}
    best_by_train = {}
    for pair in knn:
        if len(pair) == 2 and pair[0].distance < 0.75 * pair[1].distance:
            match = pair[0]
            if reciprocal.get(match.trainIdx) != match.queryIdx:
                continue
            prev = best_by_train.get(match.trainIdx)
            if prev is None or match.distance < prev.distance:
                best_by_train[match.trainIdx] = match
    good = sorted(best_by_train.values(), key=lambda m: m.distance)
    if len(good) < 12:
        raise ValueError(f"Insufficient ORB matches ({len(good)} < 12)")
    lp = np.array([kp_l[m.queryIdx].pt for m in good], dtype=np.float64)
    rp = np.array([kp_r[m.trainIdx].pt for m in good], dtype=np.float64)
    # Validate the descriptor correspondence against its local image patches,
    # independently of any fitted camera model. Refine the right coordinate.
    src = lp.astype(np.float32).reshape(-1, 1, 2)
    initial = rp.astype(np.float32).reshape(-1, 1, 2)
    opts = dict(winSize=(15,15), maxLevel=1, flags=cv2.OPTFLOW_USE_INITIAL_FLOW,
                criteria=(cv2.TERM_CRITERIA_COUNT | cv2.TERM_CRITERIA_EPS, 20, .015))
    dst, ok, err = cv2.calcOpticalFlowPyrLK(gray_l, gray_r, src, initial.copy(), **opts)
    back, back_ok, _ = cv2.calcOpticalFlowPyrLK(gray_r, gray_l, dst, src.copy(), **opts)
    keep = (ok.ravel().astype(bool) & back_ok.ravel().astype(bool) & (err.ravel() < 12) &
            (np.linalg.norm((back-src)[:,0],axis=1) < .35) &
            (np.linalg.norm((dst-initial)[:,0],axis=1) < 3.0))
    return lp[keep], dst[keep,0].astype(float), len(good)


def coefficients(matrix):
    matrix = np.asarray(matrix, dtype=np.float64)
    if matrix.shape != (3,3) or not np.isfinite(matrix).all() or matrix[2,2] == 0:
        raise ValueError('Expected a finite 3x3 homography normalizable at the panorama origin')
    scaled = np.rint(matrix / matrix[2, 2] * 65536)
    if not np.isfinite(scaled).all() or np.any((scaled < -(1 << 27)) | (scaled >= 1 << 27)):
        raise ValueError("Coefficient outside signed Q12.16")
    return scaled.astype(np.int64).ravel().tolist()


def signed_row_error(matrix, left_points, right_points):
    back = cv2.perspectiveTransform(right_points[:, None, :], np.linalg.inv(matrix))[:, 0]
    return back[:, 1] - left_points[:, 1]


def split_matches(left, width, height):
    """Reserve spatially distributed observations before RANSAC or fitting."""
    cells = (np.clip((left[:, 1]*6/height).astype(int), 0, 5)*4 +
             np.clip((left[:, 0]*4/width).astype(int), 0, 3))
    held = np.zeros(len(left), dtype=bool)
    for cell in np.unique(cells):
        idx = np.flatnonzero(cells == cell)
        idx = idx[np.lexsort((left[idx, 0], left[idx, 1]))]
        if len(idx) >= 3:
            held[idx[1::5]] = True
    if held.sum() < 4 and len(left) >= 10:
        order = np.lexsort((left[:, 0], left[:, 1]))
        held[:] = False
        held[order[np.linspace(0, len(order)-1, 4, dtype=int)]] = True
    return held


def row_scores(matrix, left, right, held_left, held_right):
    errors = [signed_row_error(matrix, a, b) for a, b in
              ((left, right), (held_left, held_right))]
    return np.array([v for err in errors for v in (np.max(np.abs(err)), np.sqrt(np.mean(err**2)))])


def fit_quantized(raw, train, check, width, height, pano_width):
    # Fix both denominator slopes at their deployed Q12.16 values.
    left, right = train[:, :2], train[:, 2:]
    words = coefficients(raw)
    design = np.column_stack((left, np.ones(len(left))))
    den = design @ words[6:]
    numerators = np.rint(np.linalg.lstsq(design, right*den[:, None], rcond=None)[0].T)
    if not np.all((numerators >= -(1 << 27)) & (numerators < (1 << 27))):
        raise ValueError("Fitted numerator exceeds signed Q12.16")
    words[:6] = numerators.astype(np.int64).ravel().tolist()
    eye = coefficients(np.eye(3))
    metrics = mapping_metrics(eye, words, width, height, pano_width)
    base = np.asarray(words, dtype=float).reshape(3,3) / 65536
    if not len(check) or not metrics["safe_for_uart"]:
        return words, metrics
    validation = (left, right, check[:, :2], check[:, 2:])
    baseline = row_scores(base, *validation)
    proposals = {}
    metrics["baseline_joint_errors"] = baseline.tolist()
    metrics["selected_joint_errors"] = baseline.tolist()
    metrics["baseline_vertical_words"] = words[3:6]
    # Inverse projection Jacobian for d(row)/d(c10,c11,c12). Solve on
    # training points only. Test integer neighbours and damped updates.
    projected = panorama_points(base, right)
    residual = projected[:, 1] - left[:, 1]
    a = base[0,0] - right[:,0]*base[2,0]
    b = base[0,1] - right[:,0]*base[2,1]
    d = base[1,0] - right[:,1]*base[2,0]
    e = base[1,1] - right[:,1]*base[2,1]
    det = a*e-b*d
    if np.any(np.abs(det) < 1e-9):
        return words, metrics
    jac = (-a/det)[:,None] * np.column_stack((projected, np.ones(len(left))))
    initial = np.asarray(words[3:6])
    updates = []
    relative_error = np.abs(residual)/max(np.max(np.abs(residual)),1e-8)
    for power in (0, 2, 4):
        weight = 1 + power * relative_error**power
        updates.append(np.linalg.lstsq(jac*weight[:,None], -residual*weight, rcond=None)[0])
    # Include the previous rigid bias (it can be optimal on a well-aligned rig).
    centered = (residual.max()+residual.min())/2
    updates.append(np.array([0., 0., np.clip(centered*base[1,1],-1/16,1/16)]))
    for update in updates:
        for amount in (.25, .5, .75, 1.):
            central = np.rint(initial + amount*65536*update).astype(np.int64)
            for dx,dy in ((0,0),(-1,0),(1,0),(0,-1),(0,1)):
                trial = central + [dx, dy, 0]
                if np.any(trial < -(1 << 27)) or np.any(trial >= (1 << 27)):
                    continue
                key = tuple(trial)
                if key in proposals:
                    continue
                mat = base.copy()
                mat[1] = trial/65536
                if abs(np.linalg.det(mat)) < 1e-9:
                    continue
                scores = row_scores(mat, *validation)
                ratios = (scores + 1e-6)/(baseline + 1e-6)
                if np.all(ratios <= 1. + 1e-9) and ratios.mean() < 1.:
                    proposals[key] = ratios.mean()
    for row in sorted(proposals, key=proposals.get):
        candidate = words.copy()
        candidate[3:6] = [int(v) for v in row]
        trial_metrics = mapping_metrics(eye, candidate, width, height, pano_width)
        if trial_metrics["safe_for_uart"]:
            trial_metrics["baseline_joint_errors"] = baseline.tolist()
            trial_metrics["selected_joint_errors"] = row_scores(np.reshape(candidate,(3,3))/65536, *validation).tolist()
            trial_metrics["baseline_vertical_words"] = words[3:6]
            return candidate, trial_metrics
    return words, metrics


def calibrate(left, right, grid=None, pano_width=1024, clamp_dp_window=False, method="chessboard"):
    started = time.perf_counter()
    if not 1 <= pano_width <= 2048:
        raise ValueError("Panorama width must fit the 11-bit horizontal coordinate")
    if left.shape != right.shape:
        raise ValueError("Camera dimensions differ")
    if method not in ("auto", "chessboard", "orb"):
        raise ValueError(f"Unsupported calibration method: {method}")
    h, w = left.shape[:2]
    if pano_width > w and np.array_equal(left, right):
        raise ValueError("Identical left and right captures: acquire one frame from each camera")
    used_method = method
    matched_grid = None
    descriptor_candidates = None
    if method in ("chessboard", "auto"):
        try:
            lp, rp, g = find_chessboard_pair(left, right, grid)
            # Resolve the 180 degree chessboard ordering ambiguity for upright stereo cameras.
            if np.dot(lp[-1] - lp[0], rp[-1] - rp[0]) < 0:
                rp = rp[::-1].copy()
            used_method = "chessboard"
            matched_grid = list(g)
            ransac_thresh, min_inliers = 1.25, 6
        except ValueError:
            if method == "chessboard":
                raise
            lp, rp, descriptor_candidates = orb_matches(left, right)
            used_method = "orb"
            ransac_thresh, min_inliers = 1.5, 12
    else:
        lp, rp, descriptor_candidates = orb_matches(left, right)
        ransac_thresh, min_inliers = 1.5, 12
    # Train and held observations must not share a feature coordinate.
    _, il = np.unique(lp, axis=0, return_index=True)
    _, ir = np.unique(rp, axis=0, return_index=True)
    unique = np.intersect1d(il, ir)
    lp, rp = np.asarray(lp[unique], dtype=float), np.asarray(rp[unique], dtype=float)
    held = split_matches(lp, w, h)
    if int((~held).sum()) < min_inliers:
        raise ValueError("Insufficient matches after withholding independent observations")
    train_l, train_r = lp[~held], rp[~held]
    hom, mask = cv2.findHomography(train_l, train_r, cv2.RANSAC, ransac_thresh,
                                   maxIters=2000, confidence=0.995)
    if hom is None or mask is None or int(mask.sum()) < min_inliers:
        aff, mask = cv2.estimateAffine2D(train_l,train_r,method=cv2.RANSAC,
                                          ransacReprojThreshold=ransac_thresh)
        if aff is None or mask is None or int(mask.sum()) < min_inliers:
            raise ValueError("Insufficient homography or affine inliers")
        hom = None
    used = mask.ravel() != 0
    train = np.column_stack((train_l[used], train_r[used]))
    check = np.column_stack((lp[held], rp[held]))
    # Development grid controls integer search and model selection. The outer
    # hold-out is used only after selection and is never filtered by residual.
    dev_mask = split_matches(train[:, :2], w, h)
    development = train[dev_mask]
    fit = train[~dev_mask]
    observations = dict(train=fit.tolist(), development=development.tolist(), holdout=check.tolist())
    qleft = coefficients(np.eye(3))
    choice = None
    models = ("homography","yaw_homography","affine") if hom is not None else ("affine",)
    for model in models:
        try:
            raw = hom if model=="homography" else relative_fit(fit,w,h,model)
            qright, metrics = fit_quantized(raw, fit, development, w, h, pano_width)
            quality = calibration_quality(dict(method=used_method, model=model, observations=observations),
                                          qleft, qright, w, h, selecting=True)
        except (ValueError, np.linalg.LinAlgError):
            continue
        metrics.update(quality)
        metrics["safe_for_uart"] = (metrics["safe_for_uart"] and quality["quality_safe"])
        if choice is None or metrics["safe_for_uart"] or quality["quality_safe"] and not choice[-1]["quality_safe"]:
            choice = (model,raw,qright,metrics)
        if metrics["safe_for_uart"]: break
    if choice is None:
        raise ValueError("No representable calibration model")
    model, raw, qright, metrics = choice
    final_quality = calibration_quality(dict(method=used_method, model=model, observations=observations),
                                        qleft,qright,w,h)
    metrics.update(final_quality)
    metrics["safe_for_uart"] = bool(metrics["safe_for_uart"] and final_quality["quality_safe"])
    fixed_right = np.asarray(qright, dtype=float).reshape(3,3)/65536
    start, end = nominal_overlap(qleft, qright, w, h, pano_width)
    if start > end: raise ValueError("Camera footprints do not overlap")
    footprint_bounds = [start,end]
    if clamp_dp_window and end-start+1 > 256:
        start += (end-start+1-256)//2
        end = start+255
    metrics.update(video_window_safety(dict(observations=observations), qleft, qright, w, h,
                                           pano_width, start, end))
    metrics["safe_for_uart"] = metrics["safe_for_uart"] and metrics["video_window_safe"]
    # Keep legacy fields over the whole accepted consensus.
    all_pairs = np.vstack((train, check))
    residual = signed_row_error(fixed_right, all_pairs[:, :2], all_pairs[:, 2:])
    return dict(method=used_method, chessboard_grid=matched_grid, model=model,
                observations=observations, holdout_raw_count=len(check), descriptor_candidates=descriptor_candidates,
                verified_features=len(lp), ransac_rejected=int((~used).sum()), **metrics,
                h_l=qleft,h_r=qright,float_h_l=np.eye(3).ravel().tolist(),float_h_r=raw.ravel().tolist(),
                ov_x_start=start,ov_x_end=end,footprint_overlap=footprint_bounds,
                camera=[w,h],panorama=[pano_width,h],inliers=len(all_pairs),
                row_error_max_px=float(np.abs(residual).max()),row_error_rms_px=float(np.sqrt(np.mean(residual**2))),
                calibration_ms=round((time.perf_counter()-started)*1000,2))


def export(data, path):
    header = path.with_suffix('.vh')
    if header == path:
        raise ValueError('The JSON output and the generated .vh header need distinct filenames')
    path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    with header.open("w", encoding="ascii") as out:
        for eye in ("l", "r"):
            for i, v in enumerate(data[f"h_{eye}"]):
                print(f"localparam signed [27:0] CAL_{eye.upper()}_{i//3}{i%3} = 28'sh{v & 0xfffffff:07x};", file=out)


def test_chart(width, board_x, square, cols=8, rows=6):
    panorama = np.full((480, width, 3), 110, np.uint8)
    y0 = max(16, (480 - rows * square) // 2)
    for row in range(rows):
        for col in range(cols):
            x, y = board_x + col*square, y0 + row*square
            if 0 <= x and x + square <= width and 0 <= y and y + square <= 480:
                panorama[y:y+square, x:x+square] = 245 if (col+row)%2 else 12
    return panorama


def textured_scene(width=1024, height=480, seed=2026):
    rng = np.random.default_rng(seed)
    canvas = np.full((height, width, 3), (38, 42, 48), np.uint8)
    for _ in range(180):
        cx = int(rng.integers(24, width - 24))
        cy = int(rng.integers(24, height - 24))
        color = tuple(int(c) for c in rng.integers(80, 250, size=3))
        shape = int(rng.integers(0, 3))
        if shape == 0:
            w = int(rng.integers(14, 44))
            h = int(rng.integers(14, 44))
            cv2.rectangle(canvas, (cx - w // 2, cy - h // 2), (cx + w // 2, cy + h // 2), color, -1)
            cv2.rectangle(canvas, (cx - w // 2, cy - h // 2), (cx + w // 2, cy + h // 2), (20, 20, 20), 2)
        elif shape == 1:
            r = int(rng.integers(8, 26))
            cv2.circle(canvas, (cx, cy), r, color, -1)
            cv2.circle(canvas, (cx, cy), max(3, r // 2), (15, 15, 15), 2)
        else:
            pts = rng.integers(-28, 29, size=(3, 2)) + np.array([cx, cy])
            cv2.fillConvexPoly(canvas, pts.astype(np.int32), color)
            cv2.polylines(canvas, [pts.astype(np.int32)], True, (240, 240, 240), 1)
    return canvas


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("left", nargs="?")
    parser.add_argument("right", nargs="?")
    parser.add_argument("--grid", type=int, nargs=2, default=None, metavar=("COLS", "ROWS"),
                        help="Inner corners (cols rows); omit to auto-detect Q12-50-3 11x8, 9x6, 8x6, 7x5")
    parser.add_argument("--width", type=int, default=1024)
    parser.add_argument("--out", type=Path, default=Path("calibration.json"))
    parser.add_argument("--method", choices=("auto", "chessboard", "orb"), default="auto",
                        help="Feature source: chessboard, ORB natural features, or auto fallback")
    parser.add_argument("--clamp-dp-window", action="store_true",
                        help="Use the center 256 pixels of a wider overlap for DP")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    grid_arg = tuple(args.grid) if args.grid is not None else None
    if args.self_test:
        pano = test_chart(1024, 410, 24)
        left, right = pano[:, :640], pano[:, 384:]
        cv2.imencode('.png', left)[1].tofile('checker_left.png')
        cv2.imencode('.png', right)[1].tofile('checker_right.png')
    elif args.left and args.right:
        try:
            left, right = read_image(args.left), read_image(args.right)
        except (OSError, ValueError, cv2.error) as exc:
            parser.error(str(exc))
    else:
        parser.error("Supply left and right images")
    try:
        data = calibrate(left, right, grid_arg, args.width, args.clamp_dp_window, method=args.method)
    except (ValueError, np.linalg.LinAlgError, cv2.error) as exc:
        parser.error(str(exc))
    for eye, window in data["row_window"].items():
        if window["required_source_rows"] > 32 or not window["cache_safe"]:
            print(f"WARNING: {eye} exceeds the 32-row cache on {window['exceeding_output_rows']} span rows / "
                  f"{window['cache_miss_rows']} miss rows ({window['cache_miss_pixels']} px, first y={window['first_miss_row']}); "
                  f"row {window['peak_output_row']} needs {window['required_source_rows']} source rows "
                  f"(max_row_v_span={window['max_row_v_span']}).", file=sys.stderr)
    low, high = data["footprint_overlap"]
    if high - low + 1 > 256:
        if args.clamp_dp_window:
            print(f"Centered DP window {data['ov_x_start']}..{data['ov_x_end']} within {low}..{high}")
        else:
            print(f"Overlap {low}..{high} uses wide feathering. Select --clamp-dp-window for a centered 256-pixel DP window.")
    if args.self_test:
        # Span nearly the full 320-pixel overlap so a corner residual is
        # measured near each boundary. Both physical image crops are known.
        chart = test_chart(960, 330, 38)
        wide_left, wide_right = chart[:, :640], chart[:, 320:]
        wide = calibrate(wide_left, wide_right, grid_arg, 960)
        centered = calibrate(wide_left, wide_right, grid_arg, 960, True)
        assert wide["method"] == "chessboard" and wide["row_error_max_px"] < 0.25
        assert wide["chessboard_grid"] == [7, 5]
        assert centered["footprint_overlap"] == wide["footprint_overlap"]
        assert [wide['ov_x_start'], wide['ov_x_end']] == [320, 639]
        assert [centered['ov_x_start'], centered['ov_x_end']] == [352, 607]
        print("calibration wide=320..639 (320 px) centered=352..607 (256 px)")
        # Verify official Q12-50-3 (12x9 squares -> 11x8 inner corners = 88 points) auto-detection.
        q12_pano = test_chart(1024, 392, 20, cols=12, rows=9)
        q12_res = calibrate(q12_pano[:, :640], q12_pano[:, 384:], grid=None, pano_width=1024, method="auto")
        assert q12_res["method"] == "chessboard" and q12_res["chessboard_grid"] == [11, 8]
        assert q12_res["inliers"] == 88 and q12_res["row_error_max_px"] < 0.25 and q12_res["cache_safe"]
        print(f"calibration Q12-50-3 grid=11x8 corners={q12_res['inliers']} max_row_error={q12_res['row_error_max_px']:.4f}px")
        # Verify natural-feature ORB and auto fallback on a non-chessboard stereo scene.
        scene = textured_scene(1024, 480)
        orb_left = scene[:, :640]
        warp = np.array([[1.005, 0.004, -384.0], [-0.002, 0.998, 1.5], [1.5e-5, -1.0e-5, 1.0]])
        orb_right = cv2.warpPerspective(scene, warp, (640, 480), borderValue=(38, 42, 48))
        orb_res = calibrate(orb_left, orb_right, grid_arg, 1024, method="orb")
        auto_res = calibrate(orb_left, orb_right, grid_arg, 1024, method="auto")
        assert orb_res["method"] == "orb" and auto_res["method"] == "orb"
        assert orb_res["inliers"] >= 50 and orb_res["row_error_max_px"] < 1.6 and orb_res["row_error_rms_px"] < ORB_ROW_RMS_LIMIT
        assert auto_res["inliers"] >= 50 and auto_res["row_error_max_px"] < 1.6 and auto_res["row_error_rms_px"] < ORB_ROW_RMS_LIMIT
        assert abs(auto_res["ov_x_start"] - 381) <= 2 and auto_res["required_source_rows"] <= 32 and auto_res["cache_safe"]
        # Verify exact strip_cache_4b miss detection catches tilt=31<=32 and vertical shift +35 (INV-STR-02).
        ce_tilt = row_window([65536, 0, -384 * 65536, 3072, 65536, -384 * 3072, 0, 0, 65536], 640, 480, 1024)
        assert ce_tilt["required_source_rows"] == 31 and not ce_tilt["cache_safe"] and ce_tilt["cache_miss_pixels"] > 0
        ce_shift = row_window([65536, 0, -384 * 65536, 0, 65536, 35 * 65536, 0, 0, 65536], 640, 480, 1024)
        assert ce_shift["required_source_rows"] == 2 and not ce_shift["cache_safe"] and ce_shift["first_miss_row"] == 0
        print(f"calibration orb_fallback inliers={auto_res['inliers']} max_row_error={auto_res['row_error_max_px']:.4f}px "
              f"orb_ms={orb_res['calibration_ms']:.2f} auto_ms={auto_res['calibration_ms']:.2f} "
              f"overlap={auto_res['ov_x_start']}..{auto_res['ov_x_end']} rows={auto_res['required_source_rows']}")
    if args.self_test and (data["row_error_max_px"] > 0.25 or abs(data["ov_x_start"]-384) > 1):
        raise AssertionError(data)
    try:
        export(data, args.out)
    except (OSError,ValueError) as exc:
        parser.error(str(exc))
    print(f"calibration method={data['method']} model={data['model']} corners={data['inliers']} "
          f"max_row_error={data['row_error_max_px']:.4f}px overlap={data['ov_x_start']}..{data['ov_x_end']} "
          f"holdout_peak={data['holdout_row_max_px']} holdout_rms={data['holdout_row_rms_px']} "
          f"quality={data['quality_reason']} calibration_ms={data['calibration_ms']:.2f}")


if __name__ == "__main__":
    main()
