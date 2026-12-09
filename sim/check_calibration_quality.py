"""Measure end-to-end recalibration and independent truth-grid errors on optical warps."""
import argparse
import importlib.util
import importlib.metadata
import json
import os
import sys
from pathlib import Path
from time import perf_counter
from unittest.mock import patch

if __name__=="__main__" and sys.platform=="win32":
    os.environ.setdefault("OPENCV_OPENCL_RUNTIME","disabled")

import cv2
import numpy as np

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/"scripts"))
import calib_stereo_h as calibration
from fixed_golden_model import panorama_points
from uart_push_params import mapping_safety


def yaw_warp(degrees, focal=800, baseline=320):
    t = np.deg2rad(degrees)
    rot = np.array([[np.cos(t),0,np.sin(t)],[0,1,0],[-np.sin(t),0,np.cos(t)]])
    k = np.array([[focal,0,320],[0,focal,240],[0,0,1.]])
    crop = np.array([[1,0,-baseline],[0,1,0],[0,0,1.]])
    return k @ rot @ np.linalg.inv(k) @ crop


def truth_grid(truth):
    y,x = np.meshgrid(np.linspace(8,471,29),np.linspace(8,631,39),indexing="ij")
    left = np.column_stack((x.ravel(),y.ravel()))
    right = cv2.perspectiveTransform(left[:,None],truth)[:,0]
    keep = ((right >= [4,4]) & (right < [636,476])).all(axis=1)
    return left[keep],right[keep]


def evaluate(solver, images, points):
    started = perf_counter()
    result = solver.calibrate(*images, method="auto")
    elapsed = (perf_counter()-started)*1000
    lhs,rhs = points
    predicted = panorama_points(np.asarray(result["h_r"],float).reshape(3,3)/65536,rhs)
    errors = predicted[:,1]-lhs[:,1]
    return result, dict(truth_peak=round(float(np.abs(errors).max()),5),
                        truth_rms=round(float(np.sqrt(np.mean(errors**2))),5),
                        elapsed_ms=round(elapsed,2), points=len(lhs),
                        inliers=result["inliers"], inlier_peak=result["row_error_max_px"],
                        inlier_rms=result["row_error_rms_px"])


def fallback_checks():
    grid = np.stack(np.meshgrid(np.linspace(400,625,12),np.linspace(175,295,7)),axis=-1).reshape(-1,2)
    inputs = (np.zeros((480,640,3),np.uint8),np.ones((480,640,3),np.uint8))
    for scale, expected in [(1.,True),(.05,False)]:
        left = grid.copy()
        left[:,1] = 230+(left[:,1]-230)*scale
        right = left-[384,0]
        with patch.object(calibration,"orb_matches",return_value=(left,right,len(grid))):
            cfg = calibration.calibrate(*inputs,method="orb")
        check = mapping_safety(cfg)
        assert cfg["safe_for_uart"] == expected == check["safe_for_uart"], cfg["quality_reason"]
        if expected:
            assert cfg["model"]=="affine" and cfg["h_r"][6:8]==[0,0]
            corrupt = right.copy()
            i = np.flatnonzero(calibration.split_matches(left,640,480))[0]
            corrupt[i,1] += 8
            with patch.object(calibration,"orb_matches",return_value=(left,corrupt,len(grid))):
                bad = calibration.calibrate(*inputs,method="orb")
            assert bad["model"]==cfg["model"] and bad["h_r"]==cfg["h_r"]
            assert bad["holdout_count"]==cfg["holdout_count"] and bad["holdout_outliers"]==1
            assert not mapping_safety(bad)["safe_for_uart"]
            print(f"BLIND retained={bad['holdout_count']} outliers={bad['holdout_outliers']} "
                  f"peak={bad['holdout_row_max_px']:.2f} model_and_coefficients_unchanged=True uart=False")
        print(f"FALLBACK spread_px={np.ptp(left[:,1]):g} model={cfg['model']} "
              f"uart={expected} reason={check['quality_reason']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference-scripts",type=Path,help="Old scripts directory for same-grid comparison")
    parser.add_argument("--cold-case",choices=("new","previous"),help="Run the first scene in a fresh process")
    args = parser.parse_args()
    reference = None
    if args.reference_scripts:
        spec = importlib.util.spec_from_file_location("previous_calibration",args.reference_scripts/"calib_stereo_h.py")
        reference = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(reference)
    try:
        wheel = importlib.metadata.version("opencv-python")
    except importlib.metadata.PackageNotFoundError:
        wheel = cv2.__version__
    print(f"Python {sys.version.split()[0]} OpenCV {wheel} NumPy {np.__version__} "
          f"OpenCL_runtime={os.environ.get('OPENCV_OPENCL_RUNTIME','default')}",flush=True)
    if args.cold_case=="previous" and reference is None:
        parser.error("--cold-case previous needs --reference-scripts")
    cases = [
        ("published",2026,np.array([[1.005,.004,-384.],[-.002,.998,1.5],[1.5e-5,-1e-5,1.]])),
        ("oblique",48123,np.array([[.997,-.008,-345.],[.009,1.004,-3.],[-2.4e-5,1.9e-5,1.]])),
        ("yaw_minus10",71379,yaw_warp(-10)), ("yaw_plus10",82481,yaw_warp(10)),
        ("yaw_minus10_f1100",91731,yaw_warp(-10,1100,250)), ("yaw_plus10_f1100",38219,yaw_warp(10,1100,250))]
    for name,seed,truth in cases:
        scene = calibration.textured_scene(1024,480,seed)
        images = (scene[:,:640],cv2.warpPerspective(scene,truth,(640,480),borderValue=(38,42,48)))
        grid = truth_grid(truth)
        if args.cold_case:
            solver = calibration if args.cold_case=="new" else reference
            _,score = evaluate(solver,images,grid)
            print(json.dumps(dict(cold_case=args.cold_case,scene=name,**score)),flush=True)
            return
        cfg,score = evaluate(calibration,images,grid)
        record = dict(scene=name,**score,method=cfg["method"],model=cfg["model"],
                      accepted=cfg["safe_for_uart"],reason=cfg["quality_reason"],rows=cfg["required_source_rows"],
                      coverage=cfg["covered_mid_columns"],overlap=cfg["overlap_mid_columns"],
                      supported_pixels=cfg["covered_canvas_pixels"],canvas_pixels=cfg["canvas_pixels"],
                      supported_columns=cfg["covered_canvas_columns"],supported_rows=cfg["covered_canvas_rows"],
                      misses=cfg["cache_miss_pixels"],
                      candidates=cfg["descriptor_candidates"],verified=cfg["verified_features"],ransac_rejected=cfg["ransac_rejected"],
                      training=[cfg.get("train_count"),cfg.get("train_row_max_px"),cfg.get("train_row_rms_px")],
                      blind=[cfg.get("holdout_count"),cfg.get("holdout_row_max_px"),cfg.get("holdout_row_rms_px")],
                      blind_outliers=cfg.get("holdout_outliers"),extrapolation=cfg.get("extrapolation_peak_px"),
                      baseline_vertical=cfg.get("baseline_vertical_words"),selected_vertical=cfg["h_r"][3:6],
                      joint_baseline=cfg.get("baseline_joint_errors"),joint_selected=cfg.get("selected_joint_errors"))
        if reference is not None:
            _,record["previous"] = evaluate(reference,images,grid)
        print(json.dumps(record),flush=True)
        assert cfg["method"]=="orb" and score["elapsed_ms"] <= 5000, name
        assert cfg["holdout_count"]==cfg["holdout_raw_count"] and cfg["holdout_count"]>=4
        assert mapping_safety(cfg)["safe_for_uart"] == cfg["safe_for_uart"], name
        assert score["truth_peak"] <= 2 and score["truth_rms"] < .6, name
        if cfg["safe_for_uart"]:
            assert cfg["holdout_row_max_px"] <= 2 and cfg["holdout_row_rms_px"] < .6
        if name in ("published","oblique","yaw_minus10_f1100","yaw_plus10_f1100"):
            assert cfg["safe_for_uart"], name
        if name=="yaw_plus10":
            assert not cfg["safe_for_uart"] and cfg["required_source_rows"]>32, name
        if cfg.get("joint_baseline"):
            assert np.all(np.array(cfg["selected_joint_errors"]) <= np.array(cfg["baseline_joint_errors"])+1e-8)
    fallback_checks()


if __name__=="__main__":
    main()
