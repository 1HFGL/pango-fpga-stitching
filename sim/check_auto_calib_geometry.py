"""Cross-check the on-chip affine family against the production DDR row scheduler."""
from pathlib import Path
import sys

import numpy as np

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from fixed_golden_model import homography_coords, row_window


def aperture(excursion):
    # The output aperture can expand only for a non-sheared final view.
    # Keep at least half a source row at both ends.
    return np.select([excursion <= 28672, excursion <= 212992, excursion <= 458752],
                     [65280, 64512, 63488], default=61440)


def matrices(dx4, dy4, tilt, shear=0, final=False):
    excursion = abs(dy4) * 8192 + abs(tilt) * 512
    scale = int(aperture(excursion)) if final and not shear else 61440
    base_u = 320 * 65536 - 512 * scale
    base_v = 240 * (65536 - scale)
    delta = dx4 * 8192 - shear * 240
    left = (scale, shear, base_u + delta,
            0, scale, base_v + dy4 * 8192, 0, 0, 65536)
    right = (scale, -shear, base_u - delta,
             tilt, scale, base_v - dy4 * 8192 - tilt * 512, 0, 0, 65536)
    return left, right


def check_case(dx4, dy4, tilt, shear=0, final=False):
    columns = np.arange(1024, dtype=np.int64)
    max_span = 0
    optical_ranges = []
    for matrix in matrices(dx4, dy4, tilt, shear, final):
        top, _, _ = homography_coords(matrix, columns, 0, 640, 480)
        bottom, _, _ = homography_coords(matrix, columns, 479, 640, 480)
        # The outer limits move under H01. The common 256 columns must
        # remain covered at both extremes and hence on all affine rows.
        assert np.all(top[384:640] & bottom[384:640]), (dx4, dy4, tilt, shear)
        if not shear:
            assert np.array_equal(top, bottom)
        active = columns[top]
        optical_ranges.append((int(active[0]), int(active[-1])))
        result = row_window(matrix, 640, 480, 1024)
        assert result["cache_miss_pixels"] == result["delivery_miss_rows"] == 0, result
        max_span = max(max_span, result["required_source_rows"])
    return max_span, optical_ranges


def main():
    # Check acceptance bounds at every dy/slope combination in the specified
    # discrete Q grid. Horizontal placement cancels from the full-canvas bound.
    slopes = np.arange(-1638, 1639, dtype=np.int64)
    dy4 = np.arange(-96, 97, dtype=np.int64)[:, None]
    excursion = np.abs(dy4) * 8192 + np.abs(slopes) * 512
    accepted = excursion <= 14 * 65536 + 32768
    lo = (15 * 65536 - excursion[accepted]) // 65536
    hi = (15 * 65536 + excursion[accepted]) // 65536
    bottom = (479 * 61440 + 15 * 65536 + excursion[accepted]) // 65536
    assert lo.min() >= 0 and hi.max() + 1 < 32 and bottom.max() + 1 < 480
    # Across each eye's complete footprint the largest vertical spread is
    # ceil(639 * max_abs_slope / 61440). Source-row minima and maxima advance
    # by at most one per output line. The previous line's minimum + 31 thus
    # always permits the next bilinear neighbor, with 12 rows of lookahead.
    assert (639 * 1638 + 61439) // 61440 + 12 < 31
    assert not accepted[-1, -1] and not accepted[0, 0]

    effective = excursion[accepted]
    scales = aperture(effective)
    y0 = 240 * (65536 - scales)
    assert (y0 - effective).min() >= 32768
    assert (y0 + effective).max() < 31 * 65536
    assert (y0 + effective + 479 * scales).max() < 479 * 65536
    assert y0.min() // 65536 == 0 and (y0 + 479 * scales).max() // 65536 == 478

    samples = set()
    for dy in (-96, -40, 0, 40, 96):
        bound = int(slopes[accepted[dy + 96]].max())
        for tilt in (-bound, 0, bound):
            for dx in (0, 529, 1280, 1536):
                samples.add((dx, dy, tilt))
    samples.add((528, 40, 640))
    # Repeat the publication view at each scale transition, plus the
    # largest safe dx at each tested shear (both signs and row extremes).
    extra = {(dx, dy, 0, 0, True) for dx in (0, 1536)
             for dy in (0, 3, 4, 26, 27, 56, 57, 96)}
    for shear in (-4800, -3960, -2400, -480, 480, 2400, 3960, 4800):
        max_dx = min(1536, (199 * 65536 + 61440 - 1 - abs(shear) * 240) // 8192)
        for tilt in (-1638, 0, 1638):
            extra.add((max_dx, 0, tilt, shear, True))
    samples.update(extra)
    max_rows = max(check_case(*sample)[0] for sample in sorted(samples))
    default_rows, ranges = check_case(528, 40, 640)
    assert ranges == [(101, 781), (242, 922)]
    # Negative control: a narrow per-line footprint alone does not ensure the
    # last requested neighbor is resident before the first visible pixel.
    late_eye = (65536, 0, 0, 0, 65536, 40 * 65536, 0, 0, 65536)
    rejected = row_window(late_eye, 640, 480, 1024)
    assert rejected["required_source_rows"] == 2 and rejected["delivery_miss_rows"] > 0
    print(f"Full raster: {len(samples)} candidates, both eyes, 0 cache/delivery misses, "
          f"worst required rows={max_rows}/32")
    print(f"All {accepted.size} dy/tilt pairs: {accepted.sum()} within bounds; "
          f"first tap >= {lo.min()}, highest first-line neighbor={hi.max()+1}, "
          f"highest last-line neighbor={bottom.max()+1}")
    print(f"Measured preset dx=132 dy=10 H_R10=640/65536: x={ranges}; "
          f"required rows={default_rows}; DP=384..639")
    print(f"Negative +40px vertical shift: row span=2 but first missed line="
          f"{rejected['first_miss_row']}, late rows={rejected['delivery_miss_rows']}")


if __name__ == "__main__":
    main()
