"""Measure the published calibration CLI and preview key dispatch with synthetic inputs."""
import argparse
import contextlib
import io
import json
from pathlib import Path
from queue import Queue
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
from unittest.mock import patch
import cv2
import numpy as np


def required_rows(coeff, w, h, pw):
    # Floor of signed homogeneous coordinates at Q12.4. Both bilinear row taps must fit.
    y,x=np.indices((h,pw),dtype=np.int64)
    a,b,c,d,e,f,g,i,j=coeff
    den=g*x+i*y+j
    u=np.floor_divide((a*x+b*y+c)*16,np.where(den==0,1,den))
    v=np.floor_divide((d*x+e*y+f)*16,np.where(den==0,1,den))
    valid=(den!=0)&(u>=0)&(u<(w-1)*16)&(v>=0)&(v<(h-1)*16)
    spans=[]
    for row in range(h):
        v0=v[row,valid[row]]//16
        if v0.size:
            spans.append((int(v0.max()-v0.min()),row))
    max_span,row=max(spans)
    return dict(v0_span=max_span,rows_including_neighbor=max_span+2,
                output_row=row,exceeding_output_rows=sum(s+2>32 for s,r in spans))


def calibration(project, output):
    from calib_stereo_h import row_window, test_chart
    diagonal = [65536,0,0,65536,65536,0,0,0,65536]
    for width, needed in [(32,32),(33,33)]:
        window = row_window(diagonal, width, 96, 64)
        assert window["required_source_rows"] == needed
        assert (window["exceeding_output_rows"] > 0) == (needed > 32)
    scene=test_chart(1024,398,28)
    left=scene[:,:640]
    cv2.imencode('.png',left)[1].tofile(output/'left.png')
    all_results={}
    for label,shear in [('identity',0.0),('tilt',0.09)]:
        right=cv2.warpAffine(scene,np.float64([[1,0,-384],[shear,1,-512*shear]]),(640,480),
                             flags=cv2.INTER_LINEAR,borderMode=cv2.BORDER_REPLICATE)
        image=output/('right_'+label+'.png')
        cv2.imencode('.png',right)[1].tofile(image)
        dest=output/(label+'.json')
        cmd=[sys.executable,'-B',str(project/'scripts/calib_stereo_h.py'),str(output/'left.png'),str(image),
             '--width','1024','--out',str(dest)]
        result=subprocess.run(cmd,cwd=output,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
        log=result.stdout.decode(errors='replace')
        (output/(label+'.log')).write_text(log,encoding='utf-8')
        assert result.returncode==0 and dest.is_file() and dest.with_suffix('.vh').is_file(),log
        data=json.loads(dest.read_bytes())
        measures=[required_rows(data['h_'+eye],640,480,1024) for eye in ('l','r')]
        assert data['inliers']==35 and data['row_error_max_px']<0.5
        assert measures[0]['rows_including_neighbor']==2
        assert (measures[1]['rows_including_neighbor']>32)==(label=='tilt')
        assert data['max_row_v_span']==max(v['v0_span'] for v in measures)
        assert data['required_source_rows']==max(v['rows_including_neighbor'] for v in measures)
        assert ('32-row' in log and 'WARNING' in log)==(label=='tilt'),log
        all_results[label]=dict(returncode=result.returncode,inliers=data['inliers'],max_residual_px=data['row_error_max_px'],
                                left=measures[0],right=measures[1],CLI=log.strip())
    return all_results


def preview_keys(output):
    from pc_host_terminal import preview
    from fixed_golden_model import expand565
    yy,xx=np.indices((480,1024),dtype=np.uint16)
    pixels=((xx%32)<<11)|((yy%64)<<5)|((xx+yy)%32)
    expected=expand565(pixels).astype(np.uint8)[:,:,::-1]
    order=['Z','S','s','z','q']
    actions=[]; windows=[]; has_frame=threading.Event(); bound_port=Queue(maxsize=1)
    errors=[]
    def sender():
        try:
            port = bound_port.get(timeout=4)
            with socket.socket(socket.AF_INET,socket.SOCK_DGRAM) as sock:
                for y in range(480):
                    for side in (1,0):
                        header=struct.pack('>4H',0xaa55,42,y|(side<<15),512)
                        sock.sendto(header+pixels[y,512*side:512*(side+1)].astype('>u2').tobytes(),('127.0.0.1',port))
                    if y%8==0:time.sleep(.002)
        except Exception as exc:
            errors.append(exc)
    def show(name,img):
        if name.startswith('Panorama'):
            assert np.array_equal(img,expected)
            has_frame.set()
        windows.append([actions[-1] if actions else 'receive',name,list(img.shape)])
    def key(delay):
        if not has_frame.is_set():return 255
        k=order[len(actions)]
        actions.append(k)
        return ord(k)
    args=SimpleNamespace(frame_step=2,stats_only=False,bind='127.0.0.1',udp_port=0,seconds=6,seam=512,port=None,params=None)
    with tempfile.TemporaryDirectory(prefix='p5keys_') as folder, contextlib.chdir(folder):
        thread=threading.Thread(target=sender);thread.start()
        stream=io.StringIO()
        try:
            with patch.object(cv2,'destroyWindow'),patch.object(cv2,'imshow',side_effect=show),patch.object(cv2,'waitKey',side_effect=key), \
                 patch.object(cv2,'destroyAllWindows'),contextlib.redirect_stdout(stream):
                preview(args, on_listening=bound_port.put)
        finally:thread.join(6)
        assert not errors and not thread.is_alive() and actions==order,(errors,actions,stream.getvalue())
        files=[str(p.relative_to(folder)) for p in Path(folder).rglob('*') if p.is_file()]
        assert len(files)==2 and all(n.endswith('.png') for n in files),files
        for n in files:
            saved=cv2.imdecode(np.fromfile(n,dtype=np.uint8),cv2.IMREAD_COLOR)
            assert np.array_equal(saved,expected[:,192:832]),n
        (output/'capture_center.png').write_bytes(Path(files[0]).read_bytes())
    assert [(k,n) for k,n,sz in windows if n=='Seam']==[('Z','Seam')],windows
    return dict(injected=actions,windows=windows,files=files,raw_center_shape=list(expected[:,192:832].shape),
                received_pixels=480*1024,stdout=stream.getvalue())


if __name__=='__main__':
    p=argparse.ArgumentParser()
    p.add_argument('--project',required=True,type=Path)
    p.add_argument('--out',required=True,type=Path)
    a=p.parse_args();project=a.project.resolve();out=a.out.resolve();out.mkdir(parents=True,exist_ok=True)
    sys.path.insert(0,str(project/'scripts'))
    findings=dict(calibration=calibration(project,out),preview=preview_keys(out))
    (out/'results.json').write_text(json.dumps(findings,indent=2)+'\n',encoding='utf-8')
    print(json.dumps(findings,ensure_ascii=False))
