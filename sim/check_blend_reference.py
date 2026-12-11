"""Check the fixed model against independently calculated seam and gain steps."""
from pathlib import Path
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from fixed_golden_model import combine, gain_step


def main():
    columns = np.indices((4, 40))[1]
    valid = np.ones_like(columns, dtype=bool)
    left = np.full((*columns.shape, 3), 64)
    right = np.full_like(left, 192)
    pair = ((valid, None, None, left), (valid, None, None, right))
    gains = np.full((2, 3), 512)
    previous = np.array([16, 16, 22, 22])
    measured = np.array([22, 22, 16, 16])
    stepped = np.array([18, 18, 20, 20])
    for trace, history, published in ((measured, None, measured), (measured, previous[:, None], stepped),
                                      (None, previous, previous), (stepped, previous, previous)):
        weight = np.clip((columns - published[:, None] + 16) * 8, 0, 256)
        gray = (64 * (256 - weight) + 192 * weight + 128) // 256
        actual = combine(pair, columns, 0, 39, gains, mode=2, seam=trace, previous_seam=history)
        np.testing.assert_array_equal(actual, np.repeat(gray[..., None], 3, axis=2))

    right[:] = 161
    right[0, :31] = 160
    np.testing.assert_array_equal(gain_step(left, right, valid, gains), gains)
    right[0, 31] = 160
    np.testing.assert_array_equal(gain_step(left, right, valid, gains), [[520]*3, [504]*3])

    # Mode 3 (Two-Band) checks: zero step-edge halo overshoot and crisp high-frequency preservation.
    step_l = np.where(columns[..., None] >= 18, 220, 20)
    step_r = np.where(columns[..., None] >= 16, 220, 20)
    step_pair = ((valid, None, None, np.repeat(step_l, 3, axis=2)),
                 (valid, None, None, np.repeat(step_r, 3, axis=2)))
    tb = combine(step_pair, columns, 0, 39, gains, mode=3, seam=np.full(4, 20))
    lo = np.minimum(step_pair[0][3], step_pair[1][3])
    hi = np.maximum(step_pair[0][3], step_pair[1][3])
    assert np.all((tb >= lo) & (tb <= hi)), 'Two-Band overshot [min(L,R), max(L,R)] on misaligned step edge'
    assert int(tb[0, 19, 0]) == 220, f'Expected exact 220 with anti-ringing clamp, got {tb[0, 19, 0]}'
    print('PASS blend reference: per-row path, slew, deadband, hold, two-band anti-ringing; luma 96/97 and inliers 31/32')


if __name__ == '__main__':
    main()
