"""Drive the production preview and seam window with one known UDP frame on localhost."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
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
        raise ct.WinError(ct.get_last_error())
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

    ready=threading.Event()
    seen=set()
    expected=np.zeros((480,1024,3),np.uint8)
    expected[:,512:,0]=24  # RGB565 0x0003; FPGA gray difference across seam is 6.
    def send():
        if not ready.wait(8):
            raise TimeoutError('Preview did not enter its socket loop')
        with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as tx:
            for row in range(480):
                for half in (1,0):
                    header=struct.pack('>4H',0xaa55,42,row|(half<<15),512)
                    tx.sendto(header+struct.pack('>H',3*half)*512,('127.0.0.1',6102))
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
        ready.set()
        if 'Seam' in seen:
            return ord('q')
        return ord('z') if seen else 255

    args=SimpleNamespace(frame_step=2,stats_only=False,bind='127.0.0.1',seconds=8,seam=512,port=None,params=None)
    with ThreadPoolExecutor(max_workers=1) as runner:
        sending=runner.submit(send)
        with patch.object(cv2,'imshow',side_effect=observe), patch.object(cv2,'waitKey',side_effect=key):
            preview(args)
        sending.result()
    if seen!={'Panorama | blind-zone motion','Seam'}:
        raise ValueError(f'Missing preview or seam window: {seen}')
    print(f'PASS HighGUI={cv2.currentUIFramework()} UDP_halves=960 verified_BGR_pixels=491520 seam_panel=480x400')


if __name__=='__main__':
    with test_desktop():
        exercise()
