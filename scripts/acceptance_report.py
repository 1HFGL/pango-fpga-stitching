"""Quantify the active panorama. Images are uint8 BGR, in native pixel coordinates."""
import json
import math
from datetime import datetime, timezone
from pathlib import Path

import numpy as np

from fixed_golden_model import calibration_quality, homography_coords, luma8


def _image(value, label):
    arr = np.asarray(value)
    if arr.ndim != 3 or arr.shape[2] != 3 or min(arr.shape[:2]) < 2 or arr.dtype != np.uint8:
        raise ValueError(f"{label} must be an H×W×3 uint8 BGR image")
    return arr


def _number(value):
    if isinstance(value, (int, float, np.integer, np.floating)) and not isinstance(value, bool):
        if math.isfinite(value) and value >= 0:
            return float(value)
    return None


def _threshold(value, limit, lower=False):
    if value is None:
        return "unavailable"
    return "pass" if (value >= limit if lower else value <= limit) else "fail"


def _resolution(w, h, source, in_view):
    # hdmi_capture.py returns 1024×480 even when the capture had fewer samples.
    sampled_w, sampled_h = w, h
    evidence = "supplied_active_pixels"
    known = in_view and not (isinstance(source, dict) and (source.get("geometry_verified") is False or
                             source.get("viewport_mode") in ("unconfirmed", "direct-resize")))
    if isinstance(source, dict) and "viewport_xywh" in source:
        viewport = source["viewport_xywh"]
        if not isinstance(viewport, (list, tuple)) or len(viewport) != 4:
            raise ValueError("invalid viewport metadata")
        bw, bh = viewport[2:]
        if any(type(n) is not int or n <= 0 for n in (bw, bh)):
            raise ValueError("invalid viewport dimensions")
        if source.get("viewport_mode") == "active-band":
            known = known and tuple(viewport) == (0, 0, 1024, 480)
            sampled_w, sampled_h = min(w, bw), min(h, bh)
        elif (w, h) == (1024, 480):
            sampled_w = min(w, bw)
            sampled_h = min(h, bh*480//600)
        evidence = "capture_viewport_sampling"
        known = known and source.get("geometry_verified") is True
    raster_status = ("pass" if sampled_w >= 1024 and sampled_h >= 480 else "fail") if known else "unavailable"
    return {"active_width": w, "active_height": h, "sampled_width": sampled_w, "sampled_height": sampled_h,
            "evidence": evidence, "raster_status": raster_status, "projection_support": None,
            "status": "geometry_unverified" if raster_status == "pass" else raster_status}


def _projection_support(union):
    """Only a rectangle fully backed by at least one valid four-tap source counts."""
    h, w = union.shape
    row_counts = union.sum(axis=1)
    sufficient = False
    if h >= 480 and w >= 1024:
        # Sum missing samples down each 480-row window, then horizontally across 1024 columns.
        missing = np.pad(np.cumsum(~union, axis=0, dtype=np.int32), ((1, 0), (0, 0)))
        columns = missing[480:] - missing[:-480]
        bands = np.pad(np.cumsum(columns, axis=1, dtype=np.int32), ((0, 0), (1, 0)))
        sufficient = bool(np.any(bands[:, 1024:] == bands[:, :-1024]))
    return {"evidence": "union_of_q12_four_tap_source_masks", "valid_pixels": int(row_counts.sum()),
            "panorama_pixels": int(union.size), "percent": float(100*row_counts.sum()/union.size),
            "covered_mid_columns": int(row_counts[h//2]), "mid_row": h//2,
            "covered_rows": int(np.count_nonzero(row_counts)), "covered_columns": int(union.any(0).sum()),
            "fully_supported_1024x480_rectangle": sufficient}


def _near_bgr(image, color):
    # Per-channel tolerance 2 keeps DEBUG red RGB ff3030 distinct from OSD ff3838.
    return np.all((image >= np.maximum(0, np.array(color)-2)) &
                  (image <= np.minimum(255, np.array(color)+2)), axis=-1)


def _geometry(params, shape):
    height, width = shape
    if list(params.get("panorama", (1024, 480))) != [width, height]:
        raise ValueError("标定全景尺寸与分析画面不一致")
    size = params.get("camera", (640, 480))
    if (len(size) != 2 or any(type(n) is not int or not 2 <= n <= 8192 for n in size)):
        raise ValueError("标定相机尺寸无效")
    y, x = np.ogrid[:height, :width]
    maps = []
    for key, alias in (("h_l", "h_left"), ("h_r", "h_right")):
        words = params.get(key, params.get(alias))
        if (not isinstance(words, (list, tuple)) or len(words) != 9 or
                any(type(n) is not int or not -(1 << 27) <= n < 1 << 27 for n in words)):
            raise ValueError(f"{key} 需包含 9 个带符号 28 位 Q12.16 系数")
        maps.append(homography_coords(words, x, y, *size))
    return size, maps


def _registered(raw, mapping, size):
    raw = _image(raw, "camera image")
    if raw.shape[:2] != (size[1], size[0]):
        raise ValueError("原始眼图尺寸与相机标定不符，须传原始有效画面")
    valid, u, v = mapping
    u, v = np.where(valid, u, 0), np.where(valid, v, 0)
    x, y = u >> 4, v >> 4
    fx, fy = (u & 15)[..., None], (v & 15)[..., None]
    top = raw[y, x]*(16-fx) + raw[y, x+1]*fx
    bottom = raw[y+1, x]*(16-fx) + raw[y+1, x+1]*fx
    return ((top*(16-fy)+bottom*fy+128) >> 8).astype(np.uint8)


def _color_difference(pair, mask):
    left, right = [image[mask] for image in pair]
    def means(image):
        return dict(zip(("R", "G", "B", "Y"), [*map(float, image[:, ::-1].mean(0)),
                                                float(luma8(image).mean())]))
    lm, rm = means(left), means(right)
    return {"left_mean": lm, "right_mean": rm,
            "absolute_mean_gap": {key: abs(lm[key]-rm[key]) for key in lm}}


def _alignment(cal, camera_size):
    result = {"evidence": "missing", "status": "unavailable", "limit_px": 2,
              "max_px": None, "rms_px": None, "samples": None}
    if cal.get("observations") is not None:
        if camera_size is None:
            return result
        try:
            measured = calibration_quality(cal, cal.get("h_l", cal.get("h_left")),
                                            cal.get("h_r", cal.get("h_right")), *camera_size)
        except (TypeError, ValueError) as exc:
            result["quality_reason"] = str(exc)
            return result
        cal = measured
        result["quality_reason"] = measured["quality_reason"]
        for group in ("train", "development", "holdout"):
            result[group + "_count"] = int(measured.get(group + "_count", 0))
    else:
        cal = {key: cal.get(key) for key in ("row_error_max_px", "row_error_rms_px", "inliers")}
    for maximum, rms, count, evidence in (
        ("holdout_row_max_px", "holdout_row_rms_px", "holdout_count", "calibration_holdout"),
        ("row_error_max_px", "row_error_rms_px", "inliers", "calibration_fit"),
    ):
        peak, quadratic = _number(cal.get(maximum)), _number(cal.get(rms))
        samples = cal.get(count)
        if peak is None or quadratic is None:
            continue
        if type(samples) is not int or samples < 1 or quadratic > peak+1e-8:
            continue
        status = _threshold(peak, 2)
        if evidence == "calibration_fit" and status == "pass":
            status = "fit_only"
        if cal.get("quality_safe") is False and status == "pass":
            status = "insufficient_coverage"
        result.update(evidence=evidence, status=status, max_px=peak, rms_px=quadratic, samples=samples)
        break
    return result


def _path(debug, supplied, region):
    h, w = region.shape
    if supplied is not None:
        rows = np.asarray(supplied)
        if rows.shape != (h,) or rows.dtype.kind not in "iu" or not np.all((rows >= -1) & (rows < w)):
            raise ValueError("逐行缝线须为与画面等高的整数序列，缺行用 -1")
        trace = rows.astype(np.int32)
        trace[~region[np.arange(h), np.maximum(trace, 0)]] = -1
        return trace, 0, "provided_same_frame_trace"
    if debug is None:
        return np.full(h, -1), 0, "missing"
    markers = _near_bgr(debug, (48, 48, 255)) & region
    counts = markers.sum(1)
    return np.where(counts == 1, markers.argmax(1), -1), int((counts > 1).sum()), "debug_marker"


def _peak(values, valid, x, rows):
    if not np.any(valid):
        return None
    data = np.where(valid, values, -1)
    worst = np.unravel_index(np.argmax(data), data.shape)
    per_row = data.max(1)
    return {"max": int(data[worst]), "p95": float(np.percentile(per_row[per_row >= 0], 95)),
            "worst_row": int(rows[worst[0]]), "worst_x": int(x[worst]),
            "rows": int((per_row >= 0).sum())}


def _osd_geometry(x, y, w, h):
    # Mirrors osd_overlay.v. Thin guides always cover the scene when OSD is on.
    # An active blind alert can thicken its box up to three pixels; safely omit
    # this border even when capture-side chroma subsampling changed its color.
    left, right = 24*w//1024, 160*w//1024
    top, bottom = 156*h//480, 300*h//480
    thick = max(1, min(3, (right-left+1)//2, (bottom-top+1)//2))
    boxes = np.zeros(x.shape, dtype=bool)
    for pos in (x, w-1-x):
        inside = (pos >= left) & (pos <= right) & (y >= top) & (y <= bottom)
        boxes |= inside & ((pos < left+thick) | (pos > right-thick) |
                           (y < top+thick) | (y > bottom-thick))
    rail = 412*w//1024 - ((y*((480*w*65536)//(2048*h))) >> 16)
    mirror, thick = w-1-rail, max(1, (3*w+512)//1024)
    across = (y == 232*h//480) | (y == 320*h//480) | (y == 416*h//480)
    rails = ((x >= rail) & (x < rail+thick)) | ((x <= mirror) & (x+thick > mirror))
    return boxes | ((y > 160*h//480) & (rails | (across & (x >= rail) & (x <= mirror))))


def _measure_seam(frame, trace, region, eyes, osd, marked):
    h, w = region.shape
    rows = np.arange(h)
    # Five adjacent-pixel transitions covering the seam and its two flanks.
    x = trace[:, None] + np.arange(-2, 3)
    lo, hi = x-1, x.copy()
    if marked:
        # The red marker overwrites x(y). Only its two visible neighbours survive.
        lo[:, 2], hi[:, 2] = trace-1, trace+1
    valid = (trace[:, None] >= 0) & (lo >= 0) & (hi < w)
    lo, hi = lo.clip(0, w-1), hi.clip(0, w-1)
    samples = rows[:, None]
    valid &= region[samples, lo] & region[samples, hi]
    if marked:
        valid[:, 3] = False
    required = valid.copy()
    if osd or marked:
        for col in (lo, hi):
            pixels = frame[samples, col]
            colors = [(56, 56, 255), (56, 206, 255), (136, 237, 56)] if osd else []
            if osd:
                valid &= ~_osd_geometry(col, samples, w, h)
            if marked:
                colors += [(192, 255, 0), (48, 48, 255)]
            for color in colors:
                valid &= ~_near_bgr(pixels, color)
    lum = luma8(frame).astype(np.int16)
    jump = lum[samples, hi]-lum[samples, lo]
    raw = _peak(abs(jump), valid, x, rows)
    cross_valid = valid.copy()
    cross_valid[:, [0, 1, 3, 4]] = False
    cross = _peak(abs(jump), cross_valid, x, rows)
    complete = ((trace >= 0) & (valid == required).all(1) & cross_valid[:, 2])
    eligible = (region[:, :-1] & region[:, 1:]).any(1)
    missing = int(np.count_nonzero(eligible & ~complete))
    residual = None
    confirmed = scene = ambiguous = 0
    if eyes is not None:
        gradients = []
        for image in eyes:
            ey = luma8(image).astype(np.int16)
            gradients.append(ey[samples, hi]-ey[samples, lo])
        gl, gr = gradients
        # Source gradients must agree in sign and magnitude. For an agreed edge,
        # allow the full range spanned by both eyes (and zero); report excess.
        agree = (abs(gl-gr) <= 5) & (gl*gr.astype(np.int32) >= 0)
        high = np.maximum(np.maximum(gl, gr), 0)
        low = np.minimum(np.minimum(gl, gr), 0)
        excess = np.maximum(np.maximum(jump-high, low-jump), 0)
        residual = _peak(excess, valid & agree, x, rows)
        scene = int(np.sum(valid & agree & (abs(jump) > 5) & (excess <= 5)))
        confirmed = int(np.sum(valid & agree & (excess > 5)))
        ambiguous = int(np.sum(valid & ~agree & (abs(jump) > 5)))
    status = "unavailable"
    if raw:
        if marked:
            status = "estimated"
        elif confirmed:
            status = "fail"
        elif missing:
            status = "partial"
        elif raw["max"] <= 5:
            status = "pass"
        elif eyes is not None and scene and not ambiguous:
            status = "scene_supported"
        else:
            status = "unattributed"
    return {"status": status, "raw_threshold_status": _threshold(raw["max"] if raw else None, 5),
            "limit_y8": 5, "eligible_rows": int(eligible.sum()), "incomplete_rows": missing,
            "masked_transitions": int(np.count_nonzero(required & ~valid)),
            "crossing": cross, "band": raw, "excess_over_stereo_gradients": residual,
            "scene_supported_transitions": scene, "stitch_excess_transitions": confirmed,
            "ambiguous_strong_transitions": ambiguous,
            "sampling": "flanks_across_overwritten_marker" if marked else "adjacent_unmarked_pixels"}


def analyze_frame(frame_bgr, *, fps=None, calibration=None, view_mode="panorama", debug_bgr=None,
                  seam_x_by_row=None, dp_active=None, osd_enabled=True, left_bgr=None, right_bgr=None,
                  matched_eyes=False, after_left_bgr=None, after_right_bgr=None, matched_after=False,
                  source=None, pair_stage="before"):
    """Analyze active pixels only. A separate DEBUG image/trace must match this exact frame.

    matched_eyes attests that the raw eyes correspond to one another AND to this frame.
    For a stationary calibration pair unrelated to this panorama, leave it False; only
    the registered before-color statistic is computed and explicitly marked unpaired.
    matched_after attests identical scene, timing and exposure across all four eye images.
    dp_active must come from independent telemetry. The DEBUG marker also marks fallback.
    Use pair_stage="unknown" for snapshots of LEFT/RIGHT with unknown compensation state.
    """
    frame = _image(frame_bgr, "frame")
    h, w = frame.shape[:2]
    if view_mode not in ("panorama", "debug", "left", "right", "unknown"):
        raise ValueError("view_mode must be panorama, debug, left, right or unknown")
    if pair_stage not in ("before", "unknown"):
        raise ValueError("pair_stage must be before or unknown")
    if debug_bgr is not None:
        debug_bgr = _image(debug_bgr, "debug")
        if debug_bgr.shape != frame.shape:
            raise ValueError("DEBUG 与全景画面尺寸不一致")
    cal = {} if calibration is None else calibration
    if not isinstance(cal, dict):
        raise ValueError("calibration must be a decoded JSON object")
    warnings = []
    in_view = view_mode in ("debug", "panorama")
    fps = _number(fps)
    resolution = _resolution(w, h, source, in_view)
    capture = {"value": fps, "status": _threshold(fps, 25, lower=True), "limit_fps": 25,
               "evidence": "host_capture_cadence" if fps is not None else "missing"}
    overlap = {"status": "unavailable", "percent": None, "limit_percent": 15,
               "denominator": "active_panorama_area", "evidence": "missing"}
    size = maps = None
    full = np.ones((h, w), dtype=bool)
    both = full
    if cal:
        try:
            size, maps = _geometry(cal, (h, w))
            both = maps[0][0] & maps[1][0]
            support = _projection_support(maps[0][0] | maps[1][0])
            resolution["projection_support"] = support
            if resolution["raster_status"] == "pass":
                resolution["status"] = "pass" if support["fully_supported_1024x480_rectangle"] else "partial_geometry"
            pct = 100 * np.count_nonzero(both) / both.size
            overlap.update(status=_threshold(pct, 15, lower=True), percent=float(pct),
                           valid_pixels=int(both.sum()), panorama_pixels=both.size,
                           evidence="q12_bilinear_valid_intersection")
        except (TypeError, ValueError) as exc:
            warnings.append(str(exc))
    region = both.copy()
    if "ov_x_start" in cal or "ov_x_end" in cal:
        start, end = cal.get("ov_x_start"), cal.get("ov_x_end")
        if maps is not None and type(start) is int and type(end) is int and 0 <= start <= end < w:
            region[:, :start] = False
            region[:, end+1:] = False
        else:
            warnings.append("有效融合窗未与当前全景核对，未用它截取缝线")
    before = after = None
    color = {"status": "unavailable", "before": None, "after": None, "unknown_stage": None, "pixels": 0,
             "before_evidence": "missing", "after_evidence": "missing", "improvement": None}
    has_pixel_overlap = maps is not None and np.any(both)
    for pair, after_stage in (((left_bgr, right_bgr), False), ((after_left_bgr, after_right_bgr), True)):
        if all(im is None for im in pair):
            continue
        if any(im is None for im in pair) or not has_pixel_overlap:
            warnings.append("色彩统计须有左右两眼、同尺寸标定和有效重叠区")
            continue
        if after_stage and (before is None or not matched_after):
            warnings.append("均衡后画面尚未与均衡前双眼同步配对")
            continue
        registered = tuple(_registered(im, mapping, size) for im, mapping in zip(pair, maps))
        if after_stage:
            after = registered
            color.update(after=_color_difference(after, both), after_evidence="matched_compensated_eyes",
                         status="paired_measurement")
        elif pair_stage == "before":
            before = registered
            before_kind = "frame_matched_raw_eyes" if matched_eyes else "separate_raw_pair"
            color.update(before=_color_difference(before, both), before_evidence=before_kind,
                         status="before_only", pixels=int(both.sum()))
        else:
            color.update(unknown_stage=_color_difference(registered, both),
                         status="stage_unknown", pixels=int(both.sum()))
    if before is not None and after is not None:
        color["improvement"] = {ch: color["before"]["absolute_mean_gap"][ch] -
                                color["after"]["absolute_mean_gap"][ch] for ch in ("R", "G", "B", "Y")}
    path_img = frame if view_mode == "debug" else debug_bgr
    trace, ambiguous, trace_source = _path(path_img if in_view else None,
                                           seam_x_by_row if in_view else None, region)
    seam = _measure_seam(frame, trace, region, (after if after is not None else before)
                         if matched_eyes else None, osd_enabled, view_mode == "debug")
    if resolution["evidence"] == "capture_viewport_sampling" and resolution["raster_status"] != "pass":
        warnings.append("原始有效采样不足或视口未确认，重采样图上的跳变不能鉴定原始 HDMI 像素")
        if seam["status"] in ("pass", "fail", "scene_supported"):
            seam["status"] = "sample_limited"
    seam.update(trace_source=trace_source, x_by_row=trace.tolist(), trace_rows=int(np.sum(trace >= 0)),
                ambiguous_marker_rows=ambiguous, dp_active=dp_active,
                path_mode={True: "dp_confirmed", False: "fallback_confirmed",
                           None: "dp_unverified"}.get(dp_active, "dp_unverified"))
    if not in_view:
        warnings.append("当前视图缺少已确认的全景画面")
    if seam["status"] in ("estimated", "partial") or ambiguous:
        warnings.append("保留缺行、覆盖和掩膜统计，整帧接缝尚未由原始相邻像素完整测得")
    align = _alignment(cal, size)
    return {"schema_version": 1, "created_utc": datetime.now(timezone.utc).isoformat(),
            "source": source if source is not None else "unspecified", "view_mode": view_mode,
            "resolution": resolution, "capture_fps": capture, "overlap": overlap,
            "row_alignment": align, "seam": seam, "color_balance": color, "warnings": warnings,
            "rubric": [
                {"item": "行对齐误差", "points_available": 8, "evidence_status": align["status"]},
                {"item": "接缝亮度跳变", "points_available": 5, "evidence_status": seam["status"]},
                {"item": "色彩与曝光一致性", "points_available": 5, "evidence_status": color["status"]},
                {"item": "误差分析与实测数据", "points_available": 3, "evidence_status": "review_required"}]}


LABELS = {"unavailable": "证据不足", "pass": "达标", "fail": "超限", "fit_only": "仅拟合数据",
          "insufficient_coverage": "验证点覆盖不足", "estimated": "标记遮挡，仅估计", "partial": "部分行可测",
          "scene_supported": "强边缘获得双眼支持", "unattributed": "跳变来源待判",
          "paired_measurement": "已取得配对前后数据", "before_only": "仅有均衡前数据",
          "stage_unknown": "标定对补偿状态未知", "sample_limited": "输入采样受限",
          "partial_geometry": "有效映射覆盖不足", "geometry_unverified": "源画面覆盖待验",
          "review_required": "需结合实测记录评审"}


def _fmt(value):
    return "—" if value is None else f"{value:.3f}".rstrip("0").rstrip(".")


def _stat_text(stat):
    if stat is None:
        return "—"
    return (f"最大 {_fmt(stat['max'])}、P95 {_fmt(stat['p95'])} 灰阶，"
            f"最坏 (x, y) = ({stat['worst_x']}, {stat['worst_row']})，覆盖 {stat['rows']} 行")


def render_markdown(report):
    res, fps, ov = (report[k] for k in ("resolution", "capture_fps", "overlap"))
    align, seam, col = (report[k] for k in ("row_alignment", "seam", "color_balance"))
    status = lambda d: LABELS[d["status"]]
    source = report["source"]
    if isinstance(source, dict):
        source = "，".join(f"{k}={v}" for k, v in source.items() if v is not None)
    support = res["projection_support"]
    support_text = "尚无有效标定可计算源像素覆盖"
    if support is not None:
        support_text = (f"左右至少一眼四邻点有效的映射覆盖 {_fmt(support['percent'])}%"
                        f"（{support['valid_pixels']}/{support['panorama_pixels']} 像素），"
                        f"中行 y={support['mid_row']} 有 {support['covered_mid_columns']}/{res['active_width']} 列。"
                        f"完整有效 1024×480 矩形：{'有' if support['fully_supported_1024x480_rectangle'] else '无'}")
    lines = ["# 视频拼接验收摘要", "",
             f"来源：{source}。视图：{report['view_mode']}。记录时间：{report['created_utc']}。", "",
             "| 指标 | 数值与依据 | 结论 |", "|---|---|---|",
             f"| 有效画面 ≥1024×480 | 分析画布 {res['active_width']}×{res['active_height']}，有效采样至多 "
             f"{res['sampled_width']}×{res['sampled_height']} px | {status(res)} |",
             f"| 采集 ≥25 FPS | 主机接收 {_fmt(fps['value'])} FPS | {status(fps)} |",
             f"| 重叠 ≥15% | 双眼有效 Q12 映射交集 / 全景面积 {_fmt(ov['percent'])}% | {status(ov)} |",
             f"| 行对齐 ≤2 px | 最大 {_fmt(align['max_px'])}、RMS {_fmt(align['rms_px'])} px，"
             f"样本 {_fmt(align['samples'])}，{align['evidence']} | {status(align)} |",
             f"| 接缝 ≤5 灰阶 | {_stat_text(seam['band'])} | {status(seam)} |", "",
             f"画布采样：{LABELS[res['raster_status']]}。{support_text}。", "",
             f"行误差依据：{align.get('quality_reason') or align['evidence']}。训练、开发、盲测对应点数依次为 "
             f"{_fmt(align.get('train_count'))}、{_fmt(align.get('development_count'))}、"
             f"{_fmt(align.get('holdout_count'))}。只有互相独立的盲测通过复核，才报告行误差达标。", "",
             "## 接缝定位与干扰", "",
             f"缝线来源：{seam['trace_source']}。DP 状态：{seam['path_mode']}。逐行坐标保存在同名 JSON 的 "
             f"`seam.x_by_row`（缺行为 -1）。有效轨迹 {seam['trace_rows']} 行。"
             f"多标记 {seam['ambiguous_marker_rows']} 行，应评估 {seam['eligible_rows']} 行，"
             f"其中覆盖不全 {seam['incomplete_rows']} 行。", "",
             f"跨缝位置本身：{_stat_text(seam['crossing'])}。采样方式：{seam['sampling']}。", "",
             "窄带取 x(y) 左右各两列的水平亮度跃迁。最大值与 P95 均按各行最坏跃迁统计。"
             "DEBUG 红线覆盖中心像素，跨标记仅能比较两侧。掩膜按 RTL 警戒框、导轨坐标与标记颜色剔除遮挡。", "",
             f"受掩膜影响 {seam['masked_transitions']} 处；同帧双眼支持的场景强边缘 "
             f"{seam['scene_supported_transitions']} 处，超出双眼梯度范围 {seam['stitch_excess_transitions']} 处，"
             f"双眼不一致的强边缘 {seam['ambiguous_strong_transitions']} 处。", "",
             f"相对于双眼共同梯度的剩余跳变：{_stat_text(seam['excess_over_stereo_gradients'])}。", "",
             "## 曝光与色彩一致性", "",
             f"{status(col)}。同一标定交集含 {col['pixels']} 个像素。均衡前依据：{col['before_evidence']}；"
             f"均衡后依据：{col['after_evidence']}。Y = (R + 2G + B) >> 2。", "",
             "| 左右眼均值的绝对差 | R | G | B | Y |", "|---|---:|---:|---:|---:|"]
    for label, data in (("均衡前", col["before"]), ("均衡后", col["after"])):
        vals = (data or {}).get("absolute_mean_gap", {})
        lines.append(f"| {label} | " + " | ".join(_fmt(vals.get(ch)) for ch in "RGBY") + " |")
    if col["unknown_stage"] is not None:
        vals = col["unknown_stage"]["absolute_mean_gap"]
        lines.append("| 补偿状态未知的标定对 | " + " | ".join(_fmt(vals[ch]) for ch in "RGBY") + " |")
    lines += ["| 改善量（前减后） | " + " | ".join(_fmt((col["improvement"] or {}).get(ch)) for ch in "RGBY") + " |",
              "", "## 对应评分项", "", "| 评分项 | 满分 | 证据状态 |", "|---|---:|---|"]
    lines += [f"| {r['item']} | {r['points_available']} | {LABELS[r['evidence_status']]} |" for r in report["rubric"]]
    lines += ["", "满分为赛题权重。设备来源、切换同步和误差归因须由评审结合原始记录核实。"]
    if report["warnings"]:
        lines += ["", "## 证据限制", ""] + [f"- {msg}" for msg in report["warnings"]]
    return "\n".join(lines) + "\n"


def export_report(report, output_base):
    """Write matching, UTF-8 JSON/Markdown reports. Returns both pathlib.Path objects."""
    base = Path(output_base)
    if base.suffix.lower() in (".json", ".md"):
        base = base.with_suffix("")
    base.parent.mkdir(parents=True, exist_ok=True)
    json_path, md_path = (base.parent / (base.name + suffix) for suffix in (".json", ".md"))
    payload = json.dumps(report, ensure_ascii=False, allow_nan=False, indent=2)
    markdown = render_markdown(report)
    json_path.write_text(payload+"\n", encoding="utf-8")
    md_path.write_text(markdown, encoding="utf-8")
    return json_path, md_path
