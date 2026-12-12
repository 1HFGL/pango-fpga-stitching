"""Generate deterministic 640x480 grayscale inputs. The SV fixture quantizes to RGB565."""
import argparse
from hashlib import sha256
from pathlib import Path

import cv2
import numpy as np


Y, X = np.indices((480, 640), dtype=np.float32)
HEX = np.asarray([f"{i:02x}\n".encode() for i in range(256)], dtype="S3")
CHART_SHA256 = "bd1af2b0996f7bf84aebfbef1f836145de55b4b6ca1dc476ebc6072fec43c49a"


def emit(name, pair):
    for eye, pixels in zip("LR", pair):
        HEX[pixels].tofile(f"{name}_{eye}.hex")


def with_strip(board, x, y, first):
    blocks = ((x >= 244) & (x < 309)) | ((x >= 354) & (x < 379)) | ((x >= 441) & (x < 564))
    stripe = np.where(blocks, 60, 176)
    return np.where((y >= first) & (y < first + 24), stripe, board).astype("uint8")


def strip_pair(first):
    def sample(x):
        board = np.where(((x // 50 + Y // 50) % 2) == 0, 24, 220)
        return with_strip(board, x, Y, first)

    return sample(X), sample(X + 204)


def bounded_pair(dx, square, dy=0, noisy=False):
    # Left-camera coordinates of the projected 12x8 grid. Both eyes see the same plane.
    left = 320 + dx / 2 - 6 * square
    top = 432 - 8 * square
    rng = np.random.default_rng(1212)

    def sample(x, y):
        inside = (x >= left) & (x < left + 12 * square) & (y >= top) & (y < 432)
        black = (((x - left) // square + (y - top) // square) % 2) == 0
        board = np.where(inside & black, 24, 220)
        img = with_strip(board, x, y, 440)
        if noisy:
            img = cv2.GaussianBlur(img, (7, 7), 0.85)
            img = np.rint(img + rng.normal(0, 2, img.shape)).clip(0, 255).astype("uint8")
        return img

    return sample(X, Y), sample(X + dx, Y + dy)


def read_chart(chart, fx, fy):
    sampled = cv2.remap(chart, fx, fy, cv2.INTER_LINEAR, borderMode=cv2.BORDER_CONSTANT, borderValue=255)
    blurred = cv2.GaussianBlur(sampled, (7, 7), 0.85)
    return 20 + blurred.astype(np.float32) * (210 / 255)


def marked_pair(chart, dx, dy, square, vshift=0):
    def sample(x, y):
        fx = (x - (320 + dx / 2)) * (220 / square) + 1920
        fy = (y - 240 + vshift) * (220 / square) + 1080
        return np.rint(read_chart(chart, fx, fy)).clip(0, 255).astype("uint8")

    return sample(X, Y), sample(X + dx, Y + dy)


def plane_pair(chart, dx, square, degrees, axis="pitch", noise=2, focal=800.0):
    # Rectified pinhole cameras looking at one plane rotated around its centre.
    # World coordinates use the magnification at the centre. Camera centres
    # at -dx/2 and +dx/2 set the known centre disparity independently of focal.
    angle = np.deg2rad(degrees)
    cos_a = float(np.cos(angle))
    k = float(np.tan(angle))
    kx, ky = (0.0, k) if axis == "pitch" else (k, 0.0)
    rng = np.random.default_rng(1212)
    u, v = X - 320, Y - 240

    def eye(c):
        z = (1 + c * kx / focal) / (1 - (u * kx + v * ky) / focal)
        chart_x = (c + u * z) / (cos_a if axis == "yaw" else 1.0)
        chart_y = v * z / (cos_a if axis == "pitch" else 1.0)
        raw = read_chart(chart, 1920 + chart_x * (220 / square), 1080 + chart_y * (220 / square))
        if noise:
            raw = raw + rng.normal(0, noise, raw.shape)
        return np.rint(raw).clip(0, 255).astype("uint8")

    return eye(-dx / 2), eye(dx / 2)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("chart", type=Path, help="Path to calib_board_12x8_anti_alias_4K.png")
    args = parser.parse_args()
    data = args.chart.read_bytes()
    if sha256(data).hexdigest() != CHART_SHA256:
        raise ValueError("Chart differs from the 8030c91 reference")
    chart = cv2.imdecode(np.frombuffer(data, np.uint8), cv2.IMREAD_GRAYSCALE)
    emit("bottom456", strip_pair(456))
    emit("bottom432", strip_pair(432))
    emit("grid204", bounded_pair(204, 55))
    emit("grid360", bounded_pair(360, 68.5))
    emit("skip2", bounded_pair(202, 55))
    emit("skip4", bounded_pair(358, 68.5))
    emit("skip2y", bounded_pair(202, 55, dy=10, noisy=True))
    emit("skip4y", bounded_pair(358, 68.5, dy=10, noisy=True))
    emit("mark202", marked_pair(chart, 202, 0, 55, 28))
    emit("mark358", marked_pair(chart, 358, 0, 68.5, 82))
    emit("limit384", marked_pair(chart, 384, 8, 64))
    for angle in (0, 12, 15):
        emit(f"pitch204a{angle}", plane_pair(chart, 204, 50, angle))
    for angle in (-15, -12, -10, 0, 5, 8, 10, 12, 15):
        emit(f"pitch360a{angle}", plane_pair(chart, 360, 64, angle))
    emit("pitch360a10clean", plane_pair(chart, 360, 64, 10, noise=0))
    emit("pitch360a10f1100", plane_pair(chart, 360, 64, 10, focal=1100))
    emit("yaw360a10", plane_pair(chart, 360, 64, 10, axis="yaw"))
    for dx in (201, 203, 357, 359):
        square = 55 if dx < 300 else 68.5
        emit(f"odd{dx}", bounded_pair(dx, square, dy=10, noisy=True))
        emit(f"plain{dx}", bounded_pair(dx, square))
    emit("small_y", marked_pair(chart, 204, 1, 55))
    # A pure periodic field has no absolute column references.
    pattern = lambda x: np.where(((x // 48 + Y // 48) % 2) == 0, 24, 220).astype("uint8")
    emit("periodic", (pattern(X), pattern(X + 202)))
    # Strong disagreement: top and bottom support 204, centre supports 80.
    # No single affine plane can explain all three bands.
    left, right = marked_pair(chart, 204, 0, 55)
    changed = right.copy()
    changed[176:304] = np.roll(right, 124, axis=1)[176:304]
    emit("conflict", (left, changed))


if __name__ == "__main__":
    main()
