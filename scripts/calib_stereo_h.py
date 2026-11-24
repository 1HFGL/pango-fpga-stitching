"""Estimate panorama-to-camera homographies from a synchronized planar checkerboard."""
import argparse
import json
import sys
from pathlib import Path

import cv2
import numpy as np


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


def coefficients(matrix):
    matrix = np.asarray(matrix, dtype=np.float64)
    if matrix.shape != (3,3) or not np.isfinite(matrix).all() or matrix[2,2] == 0:
        raise ValueError('Expected a finite 3x3 homography normalizable at the panorama origin')
    scaled = np.rint(matrix / matrix[2, 2] * 65536)
    if not np.isfinite(scaled).all() or np.any((scaled < -(1 << 27)) | (scaled >= 1 << 27)):
        raise ValueError("Coefficient outside signed Q12.16")
    return scaled.astype(np.int64).ravel().tolist()


def row_window(matrix, width, height, pano_width):
    from fixed_golden_model import homography_coords
    x = np.arange(pano_width, dtype=np.int64)
    required = exceeded = 0
    peak_row = None
    for y in range(height):
        valid, _, v = homography_coords(matrix, x, y, width, height)
        rows = v[valid] >> 4
        if rows.size:
            # Both floor(v) and floor(v)+1 are fetched by the four-bank sampler.
            count = int(rows.max() - rows.min()) + 2
            exceeded += int(count > 32)
            if count > required:
                required, peak_row = count, y
    return dict(max_row_v_span=max(0, required - 2), required_source_rows=required,
                peak_output_row=peak_row, exceeding_output_rows=exceeded)


def calibrate(left, right, grid, pano_width, clamp_dp_window=False):
    if not 1 <= pano_width <= 2048:
        raise ValueError("Panorama width must fit the 11-bit horizontal coordinate")
    if left.shape != right.shape:
        raise ValueError("Camera dimensions differ")
    h, w = left.shape[:2]
    lp, rp = corners(left, grid), corners(right, grid)
    # Resolve the 180 degree chessboard ordering ambiguity for upright stereo cameras.
    if np.dot(lp[-1] - lp[0], rp[-1] - rp[0]) < 0:
        rp = rp[::-1].copy()
    right_map, mask = cv2.findHomography(lp, rp, cv2.RANSAC, 1.25)
    if right_map is None or mask is None or mask.sum() < 6:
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
    back = cv2.perspectiveTransform(rp[:, None, :], np.linalg.inv(fixed_right))[:, 0]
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
    return dict(row_window=windows, max_row_v_span=max(v['max_row_v_span'] for v in windows.values()),
                required_source_rows=max(v['required_source_rows'] for v in windows.values()),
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


def test_chart(width, board_x, square):
    panorama = np.full((480, width, 3), 110, np.uint8)
    for row in range(6):
        for col in range(8):
            x, y = board_x + col*square, 130 + row*square
            panorama[y:y+square, x:x+square] = 245 if (col+row)%2 else 12
    return panorama


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("left", nargs="?")
    parser.add_argument("right", nargs="?")
    parser.add_argument("--grid", type=int, nargs=2, default=(7, 5), metavar=("COLS","ROWS"))
    parser.add_argument("--width", type=int, default=1024)
    parser.add_argument("--out", type=Path, default=Path("calibration.json"))
    parser.add_argument("--clamp-dp-window", action="store_true",
                        help="Use the center 256 pixels of a wider overlap for DP")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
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
        data = calibrate(left, right, tuple(args.grid), args.width, args.clamp_dp_window)
    except (ValueError, np.linalg.LinAlgError, cv2.error) as exc:
        parser.error(str(exc))
    for eye, window in data["row_window"].items():
        if window["required_source_rows"] > 32:
            print(f"WARNING: {eye} exceeds the 32-row cache on {window['exceeding_output_rows']} output rows; "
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
        wide = calibrate(wide_left, wide_right, tuple(args.grid), 960)
        centered = calibrate(wide_left, wide_right, tuple(args.grid), 960, True)
        assert wide["row_error_max_px"] < 0.25 and centered["footprint_overlap"] == wide["footprint_overlap"]
        assert [wide['ov_x_start'], wide['ov_x_end']] == [320, 639]
        assert [centered['ov_x_start'], centered['ov_x_end']] == [352, 607]
        print("calibration wide=320..639 (320 px) centered=352..607 (256 px)")
    if args.self_test and (data["row_error_max_px"] > 0.25 or abs(data["ov_x_start"]-384) > 1):
        raise AssertionError(data)
    try:
        export(data, args.out)
    except (OSError,ValueError) as exc:
        parser.error(str(exc))
    print(f"calibration corners={data['inliers']} max_row_error={data['row_error_max_px']:.4f}px overlap={data['ov_x_start']}..{data['ov_x_end']}")


if __name__ == "__main__":
    main()
