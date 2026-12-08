"""Estimate panorama-to-camera homographies from a planar checkerboard or textured stereo pair."""
import argparse
import json
import sys
from pathlib import Path

import cv2
import numpy as np


COMMON_CHESSBOARD_GRIDS = ((11, 8), (9, 6), (8, 6), (7, 5))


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
    best_by_train = {}
    for pair in knn:
        if len(pair) == 2 and pair[0].distance < 0.75 * pair[1].distance:
            match = pair[0]
            prev = best_by_train.get(match.trainIdx)
            if prev is None or match.distance < prev.distance:
                best_by_train[match.trainIdx] = match
    good = sorted(best_by_train.values(), key=lambda m: m.distance)
    if len(good) < 12:
        raise ValueError(f"Insufficient ORB matches ({len(good)} < 12)")
    lp = np.array([kp_l[m.queryIdx].pt for m in good], dtype=np.float64)
    rp = np.array([kp_r[m.trainIdx].pt for m in good], dtype=np.float64)
    return lp, rp


def coefficients(matrix):
    matrix = np.asarray(matrix, dtype=np.float64)
    if matrix.shape != (3,3) or not np.isfinite(matrix).all() or matrix[2,2] == 0:
        raise ValueError('Expected a finite 3x3 homography normalizable at the panorama origin')
    scaled = np.rint(matrix / matrix[2, 2] * 65536)
    if not np.isfinite(scaled).all() or np.any((scaled < -(1 << 27)) | (scaled >= 1 << 27)):
        raise ValueError("Coefficient outside signed Q12.16")
    return scaled.astype(np.int64).ravel().tolist()


def row_window(matrix, width, height, pano_width, win_rows=32, prefetch_ahead=12):
    from fixed_golden_model import homography_coords
    x = np.arange(pano_width, dtype=np.int64)
    required = exceeded = 0
    peak_row = None
    # Exact strip_cache_4b.v row-level state machine (infinite-BW DDR3 lower bound).
    # Any miss observed here is guaranteed to drop nbr_valid=0 in hardware.
    next_row = 0
    horizon = win_rows - 1
    prev_line_min_y = 0
    have_previous = False
    present = [False] * win_rows
    tags = [-1] * win_rows
    cache_miss_pixels = 0
    cache_miss_rows = 0
    first_miss_row = None

    def flush_prefetch():
        nonlocal next_row
        protect_limit = (prev_line_min_y + win_rows - 1) if have_previous else win_rows
        target_end = min(height, horizon + 1, protect_limit)
        while next_row < target_end:
            slot = next_row % win_rows
            present[slot] = True
            tags[slot] = next_row
            next_row += 1

    flush_prefetch()
    for y in range(height):
        valid, _, v = homography_coords(matrix, x, y, width, height)
        rows = v[valid] >> 4
        if rows.size:
            min_r, max_r = int(rows.min()), int(rows.max())
            # Both floor(v) and floor(v)+1 are fetched by the four-bank sampler.
            count = (max_r - min_r) + 2
            exceeded += int(count > win_rows)
            if count > required:
                required, peak_row = count, y

            # Flush any rows unlocked by prev_line_min_y at start of scanline y.
            flush_prefetch()
            protect_limit = (prev_line_min_y + win_rows - 1) if have_previous else win_rows
            next_horizon = max(horizon, max_r + prefetch_ahead)
            next_end = max(next_row, min(height, next_horizon + 1, protect_limit))
            max_y1 = height - 1 if max_r == height - 1 else max_r + 1
            if max_y1 < next_row and min_r >= next_end - win_rows:
                horizon = next_horizon
                flush_prefetch()
            else:
                row_misses = 0
                for sy in rows.tolist():
                    y1 = sy if sy == height - 1 else sy + 1
                    s0, s1 = sy % win_rows, y1 % win_rows
                    if not (present[s0] and present[s1] and tags[s0] == sy and tags[s1] == y1):
                        row_misses += 1
                    if sy + prefetch_ahead > horizon:
                        horizon = sy + prefetch_ahead
                        flush_prefetch()
                if row_misses:
                    cache_miss_pixels += row_misses
                    cache_miss_rows += 1
                    if first_miss_row is None:
                        first_miss_row = y
            prev_line_min_y = min_r
            have_previous = True
    return dict(max_row_v_span=max(0, required - 2), required_source_rows=required,
                peak_output_row=peak_row, exceeding_output_rows=exceeded,
                cache_miss_pixels=cache_miss_pixels, cache_miss_rows=cache_miss_rows,
                first_miss_row=first_miss_row, cache_safe=(cache_miss_pixels == 0))


def calibrate(left, right, grid=None, pano_width=1024, clamp_dp_window=False, method="chessboard"):
    if not 1 <= pano_width <= 2048:
        raise ValueError("Panorama width must fit the 11-bit horizontal coordinate")
    if left.shape != right.shape:
        raise ValueError("Camera dimensions differ")
    if method not in ("auto", "chessboard", "orb"):
        raise ValueError(f"Unsupported calibration method: {method}")
    h, w = left.shape[:2]
    used_method = method
    matched_grid = None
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
            lp, rp = orb_matches(left, right)
            used_method = "orb"
            ransac_thresh, min_inliers = 1.5, 12
    else:
        lp, rp = orb_matches(left, right)
        ransac_thresh, min_inliers = 1.5, 12
    right_map, mask = cv2.findHomography(lp, rp, cv2.RANSAC, ransac_thresh, maxIters=2000, confidence=0.995)
    if right_map is None or mask is None or int(mask.sum()) < min_inliers:
        raise ValueError("Insufficient homography inliers")
    left_map = np.eye(3)
    qleft, qright = coefficients(left_map), coefficients(right_map)
    # Rounding the two perspective terms changes the denominator over the
    # entire board. Refit both numerators against that *quantized* plane.
    inliers = mask.ravel().astype(bool)
    design = np.column_stack((lp[inliers], np.ones(inliers.sum())))
    denominator = design @ np.array(qright[6:])
    target = rp[inliers] * denominator[:, None]
    numerators = np.rint(np.linalg.lstsq(design, target, rcond=None)[0].T).astype(np.int64)
    if np.any((numerators < -(1 << 27)) | (numerators >= 1 << 27)):
        raise ValueError("Fitted Q12.16 numerator exceeds coefficient width")
    qright[:6] = numerators.ravel().tolist()
    fixed_right = np.array(qright).reshape(3, 3).astype(float) / 65536
    # Project actual right-camera observations back into the left-anchored panorama.
    back = cv2.perspectiveTransform(rp.astype(np.float64)[:, None, :], np.linalg.inv(fixed_right))[:, 0]
    residual = np.abs(back[mask.ravel() != 0, 1] - lp[mask.ravel() != 0, 1])
    limits = np.array([[0, 0], [w-1, 0], [0, h-1], [w-1, h-1]], np.float32)
    footprint = cv2.perspectiveTransform(limits[:, None, :], np.linalg.inv(fixed_right))[:, 0]
    start = max(0, int(np.rint(np.mean(footprint[[0, 2], 0]))))
    end = min(w-1, pano_width-1, int(np.rint(np.mean(footprint[[1, 3], 0]))))
    if start > end:
        raise ValueError(f"Camera footprints do not overlap in the panorama ({start}..{end})")
    footprint_bounds = [start, end]
    if clamp_dp_window and end - start + 1 > 256:
        start += (end - start + 1 - 256) // 2
        end = start + 255
    windows = dict(left=row_window(qleft, w, h, pano_width), right=row_window(qright, w, h, pano_width))
    return dict(method=used_method, chessboard_grid=matched_grid, row_window=windows,
                max_row_v_span=max(v['max_row_v_span'] for v in windows.values()),
                required_source_rows=max(v['required_source_rows'] for v in windows.values()),
                cache_safe=all(v['cache_safe'] for v in windows.values()),
                cache_miss_pixels=sum(v['cache_miss_pixels'] for v in windows.values()),
                h_l=qleft, h_r=qright, float_h_l=left_map.ravel().tolist(),
                float_h_r=right_map.ravel().tolist(), ov_x_start=start, ov_x_end=end,
                footprint_overlap=footprint_bounds, camera=[w, h], panorama=[pano_width, h], inliers=int(mask.sum()),
                row_error_max_px=float(residual.max()), row_error_rms_px=float(np.sqrt(np.mean(residual**2))))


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
        assert orb_res["inliers"] >= 50 and orb_res["row_error_max_px"] < 1.6 and orb_res["row_error_rms_px"] < 0.6
        assert auto_res["inliers"] >= 50 and auto_res["row_error_max_px"] < 1.6 and auto_res["row_error_rms_px"] < 0.6
        assert abs(auto_res["ov_x_start"] - 381) <= 2 and auto_res["required_source_rows"] <= 32 and auto_res["cache_safe"]
        # Verify exact strip_cache_4b miss detection catches tilt=31<=32 and vertical shift +35 (INV-STR-02).
        ce_tilt = row_window([65536, 0, -384 * 65536, 3072, 65536, -384 * 3072, 0, 0, 65536], 640, 480, 1024)
        assert ce_tilt["required_source_rows"] == 31 and not ce_tilt["cache_safe"] and ce_tilt["cache_miss_pixels"] > 0
        ce_shift = row_window([65536, 0, -384 * 65536, 0, 65536, 35 * 65536, 0, 0, 65536], 640, 480, 1024)
        assert ce_shift["required_source_rows"] == 2 and not ce_shift["cache_safe"] and ce_shift["first_miss_row"] == 0
        print(f"calibration orb_fallback inliers={auto_res['inliers']} max_row_error={auto_res['row_error_max_px']:.4f}px "
              f"overlap={auto_res['ov_x_start']}..{auto_res['ov_x_end']} rows={auto_res['required_source_rows']}")
    if args.self_test and (data["row_error_max_px"] > 0.25 or abs(data["ov_x_start"]-384) > 1):
        raise AssertionError(data)
    try:
        export(data, args.out)
    except (OSError,ValueError) as exc:
        parser.error(str(exc))
    print(f"calibration method={data['method']} corners={data['inliers']} max_row_error={data['row_error_max_px']:.4f}px overlap={data['ov_x_start']}..{data['ov_x_end']}")


if __name__ == "__main__":
    main()
