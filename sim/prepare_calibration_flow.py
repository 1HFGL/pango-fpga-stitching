"""Create an independent UART/warp reference from an optically warped checkerboard pair."""
import contextlib
import io
import json
import os
from pathlib import Path
import sys

if sys.platform == 'win32':
    os.environ.setdefault('OPENCV_OPENCL_RUNTIME', 'disabled')
import cv2
import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1] / 'scripts'
sys.path.insert(0, str(SCRIPTS))
import calib_stereo_h
import fixed_golden_model
import uart_push_params
from calib_stereo_h import test_chart
from fixed_golden_model import project, rgb565

_CLI_MAINS = {
    'calib_stereo_h.py': calib_stereo_h.main,
    'fixed_golden_model.py': fixed_golden_model.main,
    'uart_push_params.py': uart_push_params.main,
}


def cli(script, *args, reject=None):
    fn = _CLI_MAINS[script]
    stdout, stderr = io.StringIO(), io.StringIO()
    old_argv = sys.argv
    returncode = 0
    try:
        sys.argv = [str(SCRIPTS / script), *args]
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            fn()
    except SystemExit as exc:
        code = exc.code
        if code is None:
            returncode = 0
        elif isinstance(code, int):
            returncode = code
        else:
            stderr.write(str(code))
            returncode = 1
    finally:
        sys.argv = old_argv
    out_text = stdout.getvalue()
    err_text = stderr.getvalue()
    if reject is None:
        if returncode:
            raise RuntimeError(err_text)
        print(out_text.strip())
        return out_text
    elif returncode != 2 or reject not in err_text:
        raise RuntimeError(f'Expected CLI rejection for {script}: {err_text}')


def write_hex64(path, values):
    flat = np.ascontiguousarray(values.ravel(), dtype='>u8')
    raw = np.frombuffer(flat.tobytes().hex().encode('ascii'), dtype=np.uint8)
    lines = np.empty((flat.size, 17), dtype=np.uint8)
    lines[:, :16] = raw.reshape(-1, 16)
    lines[:, 16] = 10
    Path(path).write_bytes(lines.tobytes())


def check_float_horizon():
    # At x=3 the exact projection is undefined, but the Q12.16 divisor rounds to one.
    # The bright stripe makes counting that point inflate a sub-LSB error to 255.
    stripe = np.zeros((3, 5, 3), dtype=np.uint8)
    stripe[:, 2] = 255
    cv2.imencode('.png', stripe)[1].tofile('horizon.png')
    identity = [1, 0, 0, 0, 1, 0, 0, 0, 1]
    right = [-1/3, 0, 1+1/65536, 0, 1, 0, -1/3, 0, 1]
    params = dict(camera=[5, 3], panorama=[5, 3], ov_x_start=0, ov_x_end=4,
                  h_l=[v*65536 for v in identity], h_r=[round(v*65536) for v in right],
                  float_h_l=identity, float_h_r=right)
    Path('horizon.json').write_text(json.dumps(params), encoding='utf-8')
    result = json.loads(cli('fixed_golden_model.py', '--params', 'horizon.json', '--left', 'horizon.png',
                            '--right', 'horizon.png', '--out', 'horizon_panorama.png'))
    if not 0 < result['float_vs_fixed_max_channel'][1] < 0.02:
        raise ValueError('Floating projective horizon included in common-pixel error')


def main():
    chart = test_chart(1024, 404, 28)
    transform = np.array([[1.01, .012, -344.5], [.008, .995, -4.25], [.00010, -.000045, 1.]])
    images = (chart[:, :640], cv2.warpPerspective(chart, transform, (640,480), borderValue=(110,110,110)))
    for path, image in zip(('flow_left.png','flow_right.png'), images):
        ok, data = cv2.imencode('.png', image)
        if not ok:
            raise RuntimeError('Encoding synthetic camera input failed')
        data.tofile(path)
    cli('calib_stereo_h.py', 'flow_left.png','flow_right.png','--clamp-dp-window','--out','flow.json')
    cfg = json.loads(Path('flow.json').read_text(encoding='utf-8'))
    if (cfg['inliers'] != 35 or cfg['row_error_max_px'] > 2 or cfg['h_r'][6] == 0 or cfg['h_r'][7] == 0
            or cfg['ov_x_end']-cfg['ov_x_start'] != 255):
        raise ValueError(f'Unexpected calibration geometry: {cfg}')
    metrics = json.loads(cli('fixed_golden_model.py','--params','flow.json','--left','flow_left.png',
                             '--right','flow_right.png','--out','flow_panorama.png'))
    if metrics['flat_overlap_rows'] == 0 or metrics['flat_max_gray_step'] > 5 or metrics['max_gray_step'] < 50:
        raise ValueError('Missing flat-region or checkerboard-edge seam evidence')
    cli('uart_push_params.py','flow.json','--out','flow_uart.bin')
    if Path('flow_uart.bin').stat().st_size != 168:
        raise ValueError('Expected 21 eight-byte commands')

    # The reference is derived from the JSON, independently of serial byte order and register IDs.
    words = cfg['h_l'] + cfg['h_r'] + [cfg['ov_x_start'], cfg['ov_x_end']]
    np.savetxt('flow_registers.hex', np.array(words,dtype=np.int64) & 0xfffffff, fmt='%07x')
    y, x = np.indices((480,1024),dtype=np.int64)
    projections = [project(rgb565(im[:,:,::-1]),cfg[key],x,y,1024,0,eye)
                   for eye,(im,key) in enumerate(zip(images,('h_l','h_r')))]
    left,right = projections
    packed = (left[0].astype(np.uint64) << 1) | right[0].astype(np.uint64)
    for coord in (*left[1:3], *right[1:3]):
        packed = (packed << 15) | coord.astype(np.uint64)
    write_hex64('flow_coords.hex', packed)

    cv2.imencode('.png',images[1][:240])[1].tofile('flow_short.png')
    cli('fixed_golden_model.py','--params','flow.json','--left','flow_left.png','--right','flow_short.png',
        '--out','invalid_panorama.png',reject='expected calibrated image size')
    invalid = dict(cfg, ov_x_end=1024)
    Path('flow_invalid.json').write_text(json.dumps(invalid), encoding='utf-8')
    cli('uart_push_params.py','flow_invalid.json','--out','invalid.bin',reject='Invalid overlap bounds')
    if Path('invalid.bin').exists() or Path('invalid_panorama.png').exists():
        raise ValueError('Rejected input produced an output file')
    check_float_horizon()
    print(f"FLOW_REFERENCE samples={packed.size} valid_l={int(left[0].sum())} valid_r={int(right[0].sum())} "
          f"h20={cfg['h_r'][6]} h21={cfg['h_r'][7]} overlap={cfg['ov_x_start']}..{cfg['ov_x_end']} rejected_inputs=2")


if __name__ == '__main__':
    main()
