#!/usr/bin/env python3
"""Render the AcreetionOS animated boot logo loops for plymouth.

The plymouth theme is the small C plugin in plugin/acreetion-video.c playing
three VP9 WebM loops (video/1080.webm, 1440.webm, 2160.webm).
This script rebuilds them from scratch, remastering the old 600x600 16.7 fps
gif into a real 4K 60 fps brand animation:

  1. Background: gif frame 0 (planet, moon, nebula, no rocket) is upscaled in
     premultiplied alpha to 2160x2160 with Lanczos, then run through a guided
     filter to remove the 256-colour gif posterisation/banding, with a tiny
     static film grain to keep gradients from re-banding.
  2. Rocket: assets/rocket.svg (vector trace of the AcreetionOS rocket) at
     1748 px, repositioned every frame with the exact orbit/hover/approach
     choreography from the website's rocket-stage.js - no rotation, clean
     transforms - so the motion is a genuine 60 fps curve instead of 16.7 fps
     gif frames or motion-interpolated smears.
  3. Playwright renders assets/stage.html (background, planet overlay for the
     behind-the-planet pass, twinkling stars with integer cycles per loop,
     atmosphere breathing, soft plume glow) at 2160x2160, 360 frames / 6.0 s
     -> JPEG q100 frames.
  4. ffmpeg encodes VP9 profile 0 yuv420p WebM at 60 fps, crf 10: 2160 direct,
     1440 and 1080 from the same master with Lanczos scaling. VP9/yuv420p is
     deliberate: VLC with its default plugins has no H.264 (avcodec) decoder
     and no I444 converter; VP9 profile 0 plays in VLC and ffmpeg alike.

    python3 generate-video.py [path/to/rocket-blastoff.gif]

Needs: python3 + numpy, scipy, Pillow, playwright; Chromium (system
`chromium` or a Playwright-managed browser); ffmpeg with libvpx-vp9.
Everything is deterministic except Chromium's JPEG encoder.
"""
import os
import shutil
import subprocess
import sys
import tempfile

import numpy as np
from PIL import Image
from scipy.ndimage import uniform_filter

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, '..', '..', '..', '..', '..', '..'))
SRC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(REPO_ROOT, 'rocket-blastoff.gif')
MASTER = 2160
FPS = 60
LOOP_SECONDS = 6.0
N_FRAMES = int(round(FPS * LOOP_SECONDS))  # 360
SIZES = [2160, 1440, 1080]


def box(x, r):
    return uniform_filter(x, size=2 * r + 1, mode='reflect')


def build_background(tmp, gif_path):
    """Frame 0 of the gif, upscaled and debanded.

    The gif is 256 colours, so the planet/nebula gradients are posterised
    into visible bands. A guided filter (luminance guide) smooths those
    bands while keeping the planet limb, moon and star points sharp; then a
    static 0.8/255 grain keeps VP9 from re-banding the dark space gradients.
    """
    im = Image.open(gif_path)
    if im.format != 'GIF':
        sys.exit(f'{gif_path} is not a GIF (got {im.format})')
    im.seek(0)
    rgba = np.array(im.convert('RGBA')).astype(np.float64)
    alpha = rgba[..., 3:4] / 255.0
    premult = np.clip(rgba[..., :3] * alpha, 0, 255).round().astype(np.uint8)
    base = Image.fromarray(premult, 'RGB').resize((MASTER, MASTER), Image.LANCZOS)

    img = np.array(base).astype(np.float32) / 255.0
    gray = img[..., 0] * 0.299 + img[..., 1] * 0.587 + img[..., 2] * 0.114
    r, eps = 14, 0.004
    mean_i = box(gray, r)
    var_i = box(gray * gray, r) - mean_i * mean_i
    out = np.empty_like(img)
    for c in range(3):
        p = img[..., c]
        mean_p = box(p, r)
        cov = box(gray * p, r) - mean_i * mean_p
        a = cov / (var_i + eps)
        b = mean_p - a * mean_i
        out[..., c] = box(a, r) * gray + box(b, r)
    out = np.clip(out, 0, 1)
    rng = np.random.default_rng(1234)
    out = np.clip(out + rng.normal(0, 0.8 / 255.0, out.shape).astype(np.float32), 0, 1)
    Image.fromarray((out * 255).round().astype(np.uint8)).save(
        os.path.join(tmp, 'bg-2160.png'))
    return im.n_frames


def render_frames(tmp, gif_frames):
    from playwright.sync_api import sync_playwright

    frames_dir = os.path.join(tmp, 'frames')
    os.makedirs(frames_dir, exist_ok=True)
    shutil.copy(os.path.join(HERE, 'assets', 'rocket.svg'), os.path.join(tmp, 'rocket.svg'))
    shutil.copy(os.path.join(HERE, 'assets', 'stage.html'), os.path.join(tmp, 'stage.html'))

    chromium = None
    for candidate in ('/usr/bin/chromium', '/usr/bin/chromium-browser', '/usr/bin/google-chrome'):
        if os.path.exists(candidate):
            chromium = candidate
            break
    launch_args = ['--no-sandbox', '--disable-gpu']
    with sync_playwright() as p:
        kwargs = {'headless': True, 'args': launch_args}
        if chromium:
            kwargs['executable_path'] = chromium
        browser = p.chromium.launch(**kwargs)
        page = browser.new_page(viewport={'width': MASTER, 'height': MASTER},
                                device_scale_factor=1)
        page.goto('file://' + os.path.join(tmp, 'stage.html'))
        page.wait_for_load_state('networkidle')
        page.wait_for_timeout(250)
        for i in range(N_FRAMES):
            page.evaluate(f'window.setTime({i / FPS})')
            data = page.screenshot(type='jpeg', quality=100)
            with open(os.path.join(frames_dir, f'f{i:04d}.jpg'), 'wb') as f:
                f.write(data)
        browser.close()
    return frames_dir


def encode(frames_dir, size, out):
    cmd = [
        'ffmpeg', '-y', '-loglevel', 'error',
        '-framerate', str(FPS),
        '-i', os.path.join(frames_dir, 'f%04d.jpg'),
    ]
    if size != MASTER:
        cmd += ['-vf', f'scale={size}:{size}:flags=lanczos+accurate_rnd+full_chroma_int']
    cmd += [
        '-c:v', 'libvpx-vp9', '-pix_fmt', 'yuv420p',
        '-crf', '10', '-b:v', '0',
        '-deadline', 'good', '-cpu-used', '2', '-row-mt', '1',
        '-an',
        '-metadata:s:v:0', 'title=AcreetionOS boot logo',
        out,
    ]
    subprocess.run(cmd, check=True)


if __name__ == '__main__':
    outdir = os.path.join(HERE, 'video')
    os.makedirs(outdir, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='acreetion-video-') as tmp:
        gif_frames = build_background(tmp, SRC)
        if gif_frames != 100:
            print(f'warning: gif has {gif_frames} frames (expected 100);'
                  ' timeline is authored for the 6.0 s loop anyway', file=sys.stderr)
        frames_dir = render_frames(tmp, gif_frames)
        for size in SIZES:
            out = os.path.join(outdir, f'{size}.webm')
            encode(frames_dir, size, out)
            print(f'{out}: {os.path.getsize(out) / 1024 / 1024:.2f} MB')
