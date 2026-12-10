"""Regression checks for stereo coverage and all UART parameter send paths."""
import json
import sys
import tempfile
import copy
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from calib_stereo_h import calibrate, test_chart
from pc_host_terminal import push_from_ui, run_live_calibration
from uart_push_params import mapping_safety, push


def main():
    q = 1 << 16
    left = [q, 0, 0, 0, q, 0, 0, 0, q]
    right = [q, 0, -384 * q, 0, q, 0, 0, 0, q]
    valid = dict(h_l=left, h_r=right, ov_x_start=384, ov_x_end=639)
    steep = dict(valid, h_l=left.copy(), h_r=right.copy())
    for eye in ("h_l", "h_r"):
        steep[eye][4:6] = [3*q, -300*q]
    serial = mapping_safety(steep)
    assert not serial["cache_safe"] and not serial["safe_for_uart"], serial
    for window in serial["row_window"].values():
        assert window["required_source_rows"] == 2 and window["delivery_miss_rows"] > 0
        assert window["worst_delivery"]["output_row"] == 259 and window["worst_delivery"]["required_row"] == 478
        assert window["worst_delivery"]["delivered_through"] <= 359
    shift = right.copy()
    shift[5] = 35 * q
    chart = test_chart(1024, 392, 20, cols=12, rows=9)
    with tempfile.TemporaryDirectory() as tmp:
        params = Path(tmp) / "calibration.json"
        with patch("serial.Serial") as port:
            write = port.return_value.__enter__.return_value.write
            write.side_effect = len
            params.write_text(json.dumps(steep), encoding="utf-8")
            try:
                push(params, "MOCK")
            except ValueError as exc:
                assert "output row 259 needs 478, delivered through" in str(exc), exc
            else:
                raise AssertionError("UART accepted a row-delivery deadline miss")
            port.assert_not_called()
            for name, matrix, field, expected in (
                ("shift", shift, "cache_safe", False),
                ("same footprint", left, "covered_mid_columns", 639),
            ):
                bad = dict(valid, h_r=matrix, cache_safe=True, safe_for_uart=True)
                info = mapping_safety(bad)
                assert not info["safe_for_uart"] and info[field] == expected, info
                params.write_text(json.dumps(bad), encoding="utf-8")
                try:
                    push(params, "MOCK")
                except ValueError as exc:
                    assert "UART blocked" in str(exc), exc
                else:
                    raise AssertionError(f"{name}: direct UART accepted")
                assert not push_from_ui(params, "MOCK")
                assert len(push(params)) == 168  # Offline encoding stays available.
            ok, _, _ = run_live_calibration(chart[:, :640], chart[:, :640].copy(), params,
                                             port="MOCK", method="auto")
            assert not ok
            port.assert_not_called()

            params.write_text(json.dumps(valid), encoding="utf-8")
            assert len(push(params)) == 168 and not push_from_ui(params, "MOCK")
            port.assert_not_called()
            actual = calibrate(chart[:, :640], chart[:, 384:], method="auto")
            for name, overwrite in (
                ("foreign camera width", dict(camera=[641, 480])),
                ("foreign panorama width", dict(panorama=[1056, 480])),
                ("window outside both footprints", dict(ov_x_start=0, ov_x_end=190)),
                ("two-column window", dict(ov_x_start=501, ov_x_end=502)),
                ("window padded to whole raster", dict(ov_x_start=0, ov_x_end=1023)),
            ):
                params.write_text(json.dumps({**actual, **overwrite}), encoding="utf-8")
                try:
                    push(params, "MOCK")
                except ValueError as exc:
                    assert "UART blocked" in str(exc), exc
                    print(f"REJECT {name}: {exc}; serial_opens={port.call_count}")
                else:
                    raise AssertionError(f"Opened a port for {name}")
            # Correspondences are perfect and span the camera height, but the
            # captured target is entirely outside the selected fusion window.
            outside = copy.deepcopy(actual)
            outside.update(h_l=left, h_r=right, ov_x_start=452, ov_x_end=628)
            for group in outside["observations"].values():
                for row in group:
                    x = 385 + (row[0] - 384) * .15
                    row[:] = [x, row[1], x-384, row[1]]
            quality = mapping_safety(outside)
            assert quality["quality_safe"] and not quality["video_window_safe"], quality
            params.write_text(json.dumps(outside), encoding="utf-8")
            assert not push_from_ui(params, "MOCK")
            port.assert_not_called()
            print("REJECT strong optical observations outside selected fusion window, serial_opens=0")
            for reason in ("thin", "reuse", "reprojection"):
                bad = copy.deepcopy(actual)
                if reason == "thin":
                    for data in bad["observations"].values():
                        for pair in data:
                            pair[1] = 240 + pair[1]*.03
                            pair[3] = 240 + pair[3]*.03
                elif reason == "reuse":
                    bad["observations"]["holdout"] = bad["observations"]["train"][:6]
                else:
                    for pair in bad["observations"]["holdout"]:
                        pair[3] += 4
                bad["quality_safe"] = bad["safe_for_uart"] = True
                params.write_text(json.dumps(bad), encoding="utf-8")
                assert not mapping_safety(bad)["safe_for_uart"] and not push_from_ui(params, "MOCK")
            port.assert_not_called()
            params.write_text(json.dumps(actual), encoding="utf-8")
            assert push_from_ui(params, "MOCK")
            payload = write.call_args.args[0]
            assert len(payload) == 168 and payload[-6] == 255
            ok, _, result = run_live_calibration(chart[:, :640], chart[:, 384:], params,
                                                  port="MOCK", method="auto")
            assert ok and result["inliers"] == 88 and result["safe_for_uart"]
            assert port.call_count == 2 and write.call_count == 2
            window = dict(actual, ov_x_start=422, ov_x_end=601)
            valid_window = mapping_safety(window)
            assert valid_window["safe_for_uart"] and valid_window["fusion_fraction"] >= .15
            params.write_text(json.dumps(window), encoding="utf-8")
            assert len(push(params, "MOCK")) == 168
            assert port.call_count == 3 and write.call_count == 3
            print(f"PASS user-selected 180-column window: {valid_window['fusion_valid_pixels']} shared pixels; "
                  f"observations={valid_window['fusion_observations']}")
            print(f"PASS UART gate: unsafe opened=0, valid writes=3, bytes/write=168; "
                  f"Q12-50-3 inliers=88 max_row_error={result['row_error_max_px']:.4f}")


if __name__ == "__main__":
    main()
