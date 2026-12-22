#!/usr/bin/env python3
"""Build the AcreetionOS animated boot logo video loops for plymouth.

The plymouth theme is a small C plugin (plugin/acreetion-video.c) that plays
a VP9 loop; this script turns the site's rocket-blastoff.gif (the animated
AcreetionOS logo from the website hero) into those loops:

    python3 generate-video.py [path/to/rocket-blastoff.gif]

Writes video/1080.webm, video/1440.webm and video/2160.webm next to this script.
The artwork is square, so one loop per short-edge height covers every aspect
ratio: 1080 covers 1920x1080 (16:9), 2160x1080 (18:9), 2560x1080 (21:9);
1440 covers 2560x1440 and 3440x1440; 2160 covers 3840x2160 and 5120x2160.
The plugin boolean-checks the panel's short edge at boot and picks the loop.

Each gif frame is first upscaled in premultiplied alpha and flattened onto
black (the gif stores transparent pixels as light grey - resizing straight
RGBA bleeds that into the circular edge as a halo), then the PNG frames are
encoded with libvpx-vp9 yuv420p crf 12 in WebM. VP9/yuv420p was picked after
the H.264 version would not open in VLC: VLC's default install has the vpx
plugin (VP9) but not the optional avcodec plugin, so H.264 says "Codec not
supported". VP9 profile 0/yuv420p is what VLC's libvpx decoder handles
without a chroma converter gap. That comes out at ~44 dB PSNR against the
lossless frames while dropping three sets of 100 PNGs from 370 MB to about
3 MB of video.

The loop is exactly 50/3 fps (60 ms per gif frame). The plugin reads the
container frame rate, so if the gif is ever re-exported at another speed
this fails here rather than silently playing at the wrong speed.
"""
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ProcessPoolExecutor
from functools import partial

import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, '..', '..', '..', '..', '..', '..'))
SRC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(REPO_ROOT, 'rocket-blastoff.gif')
EXPECTED_MS = 60
FPS = '50/3'  # 60 ms per frame, same as the gif
SIZES = [1080, 1440, 2160]  # short-edge heights the plugin boolean-checks for

def render_frame(i, tmp_dir):
    im = Image.open(SRC)
    im.seek(i)
    delay = im.info.get('duration')
    if delay != EXPECTED_MS:
        return f'frame {i} lasts {delay} ms, video expects {EXPECTED_MS} ms'

    rgba = np.array(im.convert('RGBA'))
    a = rgba.astype(np.float64)
    alpha = a[..., 3:4] / 255.0
    premult = np.clip(a[..., :3] * alpha, 0, 255).round().astype(np.uint8)
    base = Image.fromarray(premult, 'RGB')

    for size in SIZES:
        # level 1: these are temp inputs for the encoder, no reason to spend
        # minutes deflating them harder
        out = os.path.join(tmp_dir, str(size), f'rocket-{i:02d}.png')
        base.resize((size, size), Image.LANCZOS).save(out, 'PNG', compress_level=1)
    return None


if __name__ == '__main__':
    probe = Image.open(SRC)
    if probe.format != 'GIF':
        sys.exit(f'{SRC} is not a GIF (got {probe.format})')
    n_frames = probe.n_frames

    outdir = os.path.join(HERE, 'video')
    os.makedirs(outdir, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix='acreetion-video-') as tmp:
        for size in SIZES:
            os.makedirs(os.path.join(tmp, str(size)), exist_ok=True)

        workers = min(8, os.cpu_count() or 1)
        render = partial(render_frame, tmp_dir=tmp)
        with ProcessPoolExecutor(max_workers=workers) as pool:
            for error in pool.map(render, range(n_frames)):
                if error:
                    sys.exit(error)

        for size in SIZES:
            out = os.path.join(outdir, f'{size}.webm')
            cmd = [
                'ffmpeg', '-y', '-loglevel', 'error',
                '-framerate', FPS,
                '-i', os.path.join(tmp, str(size), 'rocket-%02d.png'),
                '-c:v', 'libvpx-vp9', '-pix_fmt', 'yuv420p',
                '-crf', '12', '-b:v', '0',
                '-deadline', 'good', '-cpu-used', '2', '-row-mt', '1',
                '-an',
                out,
            ]
            subprocess.run(cmd, check=True)
            print(f'{out}: {os.path.getsize(out) / 1024 / 1024:.2f} MB')
