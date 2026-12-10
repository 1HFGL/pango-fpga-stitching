"""Drive the production preview and seam window with one known UDP frame on localhost."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
from queue import Queue
from types import SimpleNamespace
from unittest.mock import patch
import socket
import struct
import sys
import threading
import time


@contextmanager
def test_desktop():
    if sys.platform != 'win32':
        yield
        return
    # Exercise real Win32 HighGUI windows on a private, non-visible desktop.
    import ctypes as ct
    from ctypes import wintypes as wt
    from uuid import uuid4
    user = ct.WinDLL('user32',use_last_error=True)
    user.GetThreadDesktop.argtypes=[wt.DWORD]; user.GetThreadDesktop.restype=wt.HANDLE
    user.CreateDesktopW.argtypes=[wt.LPCWSTR,wt.LPCWSTR,ct.c_void_p,wt.DWORD,wt.DWORD,ct.c_void_p]
    user.CreateDesktopW.restype=wt.HANDLE
    user.SetThreadDesktop.argtypes=[wt.HANDLE]; user.CloseDesktop.argtypes=[wt.HANDLE]
    old=user.GetThreadDesktop(ct.windll.kernel32.GetCurrentThreadId())
    desk=user.CreateDesktopW('MES50HP-'+uuid4().hex,None,None,0,0x01ff,None)
    if not desk:
        error = ct.get_last_error()
        if error != 5:  # ERROR_ACCESS_DENIED
            raise ct.WinError(error)
        # Some Windows accounts can create normal application windows but
        # cannot create a second desktop. Still draw and inspect real windows.
        import cv2
        real_show = cv2.imshow
        positioned = set()

        def show_offscreen(name, image):
            if name not in positioned:
                cv2.namedWindow(name, cv2.WINDOW_AUTOSIZE)
                cv2.moveWindow(name, -30000, -30000)
                positioned.add(name)
            return real_show(name, image)

        print('Private Win32 desktop unavailable; using actual HighGUI windows offscreen.')
        with patch.object(cv2, 'imshow', new=show_offscreen):
            yield
        return
    try:
        if not user.SetThreadDesktop(desk):
            raise ct.WinError(ct.get_last_error())
        try:
            yield
        finally:
            if not user.SetThreadDesktop(old):
                raise ct.WinError(ct.get_last_error())
    finally:
        user.CloseDesktop(desk)


def exercise():
    import cv2
    import numpy as np
    sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'scripts'))
    from pc_host_terminal import preview

    bound_port=Queue(maxsize=1)
    seen=set()
    expected=np.zeros((480,1024,3),np.uint8)
    expected[:,512:,0]=24  # RGB565 0x0003; FPGA gray difference across seam is 6.
    def send():
        port = bound_port.get(timeout=8)
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as tx:
            for row in range(480):
                for half in (1,0):
                    header=struct.pack('>4H',0xaa55,42,row|(half<<15),512)
                    tx.sendto(header+struct.pack('>H',3*half)*512,('127.0.0.1',port))
                if row%8==0:
                    time.sleep(.002)

    real_show,real_key=cv2.imshow,cv2.waitKey
    def observe(name,image):
        if name.startswith('Panorama') and not np.array_equal(image,expected):
            raise ValueError('UDP preview rendered different BGR pixels')
        if name=='Seam' and image.shape!=(400,480,3):
            raise ValueError('Seam panel dimensions changed')
        real_show(name,image)
        real_key(1)
        if cv2.getWindowProperty(name,cv2.WND_PROP_VISIBLE)<1:
            raise ValueError(f'HighGUI window unavailable: {name}')
        seen.add(name)

    def key(delay):
        real_key(delay)
        if 'Seam' in seen:
            return ord('q')
        return ord('z') if seen else 255

    args=SimpleNamespace(frame_step=2,stats_only=False,bind='127.0.0.1',udp_port=0,seconds=8,seam=512,port=None,params=None)
    with ThreadPoolExecutor(max_workers=1) as runner:
        sending=runner.submit(send)
        with patch.object(cv2,'imshow',side_effect=observe), patch.object(cv2,'waitKey',side_effect=key):
            preview(args, on_listening=bound_port.put)
        sending.result()
    if seen!={'Panorama | blind-zone motion','Seam'}:
        raise ValueError(f'Missing preview or seam window: {seen}')
    print(f'PASS HighGUI={cv2.currentUIFramework()} UDP_halves=960 verified_BGR_pixels=491520 seam_panel=480x400')


def exercise_cockpit():
    import tempfile
    import cv2
    import numpy as np
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
    import pc_host_terminal as host
    from calib_stereo_h import test_chart
    from fixed_golden_model import rgb565

    chart = test_chart(1024, 410, 24)
    left_frame = np.zeros((480, 1024, 3), np.uint8)
    right_frame = np.zeros((480, 1024, 3), np.uint8)
    left_frame[:, 192:832] = chart[:, :640]
    right_frame[:, 192:832] = chart[:, 384:]
    # OpenCV BGR -> RGB for rgb565 packing
    left_565 = rgb565(left_frame[:, :, ::-1])
    right_565 = rgb565(right_frame[:, :, ::-1])

    bound_port = Queue(maxsize=1)
    got_left = threading.Event()
    got_right = threading.Event()
    seen_hud = False
    seen_watch = False
    seam_views = []
    stage = 0

    def send_frame(sock, port, fid, pix565):
        for row in range(480):
            for half in (1, 0):
                header = struct.pack('>4H', 0xaa55, fid, row | (half << 15), 512)
                sock.sendto(header + pix565[row, 512 * half:512 * (half + 1)].astype('>u2').tobytes(), ('127.0.0.1', port))
            if row % 8 == 0:
                time.sleep(.002)

    def send():
        port = bound_port.get(timeout=8)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as tx:
            send_frame(tx, port, 100, left_565)
            if not got_left.wait(6):
                raise TimeoutError('Left capture key was not reached')
            send_frame(tx, port, 102, right_565)

    real_show, real_key = cv2.imshow, cv2.waitKey

    def observe(name, image):
        nonlocal seen_hud, seen_watch
        if name.startswith('Panorama'):
            if image.shape != (480, 1024, 3):
                raise ValueError(f'Unexpected HUD panorama shape: {image.shape}')
            if not np.array_equal(image, left_frame) and not np.array_equal(image, right_frame):
                seen_hud = True
        elif name == 'Latency Stopwatch':
            if image.shape != (220, 640, 3):
                raise ValueError(f'Unexpected stopwatch shape: {image.shape}')
            seen_watch = True
        elif name == 'Seam':
            if image.shape != (400, 480, 3):
                raise ValueError(f'Unexpected shifted seam shape: {image.shape}')
            seam_views.append(image.copy())
        real_show(name, image)
        real_key(1)
        if cv2.getWindowProperty(name, cv2.WND_PROP_VISIBLE) < 1:
            raise ValueError(f'HighGUI window unavailable: {name}')

    def key(delay):
        nonlocal stage
        real_key(delay)
        if stage == 0 and seen_hud:
            stage = 1
            return ord('1')
        if stage == 1:
            got_left.set()
            stage = 2
            return ord('t')
        if stage == 2 and seen_watch:
            stage = 3
            return ord('z')
        if stage == 3 and len(seam_views) >= 1:
            stage = 4
            return ord('.')
        if stage == 4 and len(seam_views) >= 2:
            stage = 5
            return 255
        if stage == 5:
            # Wait until second frame (fid=102) has arrived before pressing 2 and C.
            if not got_right.is_set():
                return 255
            stage = 6
            return ord('2')
        if stage == 6:
            stage = 7
            return ord('c')
        if stage == 7:
            return ord('q')
        return 255

    orig_detect = host.detect_blind_motion
    frames_seen = 0

    def spy_detect(gray, previous, width=None):
        nonlocal frames_seen
        frames_seen += 1
        if frames_seen >= 2:
            got_right.set()
        return orig_detect(gray, previous, width)

    with tempfile.TemporaryDirectory(prefix='cockpit_preview_') as tmp:
        out_json = Path(tmp) / 'live.json'
        args = SimpleNamespace(frame_step=2, stats_only=False, bind='127.0.0.1', udp_port=0, seconds=10,
                               seam=512, port='MOCK', params=str(out_json),
                               capture_dir=Path(tmp), cockpit=True, beep=False,
                               method='auto', clamp_dp_window=False, grid=(7, 5))
        with ThreadPoolExecutor(max_workers=1) as runner:
            sending = runner.submit(send)
            with patch.object(cv2, 'imshow', side_effect=observe), \
                 patch.object(cv2, 'waitKey', side_effect=key), \
                 patch.object(host, 'detect_blind_motion', side_effect=spy_detect), \
                 patch.object(host, 'push', return_value=b'') as mocked_push:
                host.preview(args, on_listening=bound_port.put)
            sending.result()
        if not seen_hud or not seen_watch:
            raise ValueError(f'Missing cockpit HUD ({seen_hud}) or stopwatch ({seen_watch})')
        if len(seam_views) < 2 or np.array_equal(seam_views[0], seam_views[1]):
            raise ValueError('Seam shift hotkey did not update seam panel')
        if not out_json.is_file() or not out_json.with_suffix('.vh').is_file():
            raise ValueError('Live 1/2/C calibration did not export JSON and .vh')
        mocked_push.assert_called_once()
    print('PASS Cockpit HUD + Latency Stopwatch (640x220) + live seam shift + 1/2/C calibration & UART push')


if __name__=='__main__':
    with test_desktop():
        exercise()
        exercise_cockpit()
