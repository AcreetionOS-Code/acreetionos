#!/usr/bin/env python3
"""Extract the AcreetionOS animated boot logo frames for the plymouth theme.

Plymouth's script theme can only load PNG stills, so the site's
rocket-blastoff.gif (the animated AcreetionOS logo on the website hero) is
split into its 100 frames here. Run from anywhere:

    python3 generate-frames.py [path/to/rocket-blastoff.gif]

Frames land next to this script as rocket-00.png .. rocket-99.png.

Why indexed PNG instead of RGBA: every gif frame has binary alpha and at most
255 opaque colours (it came from a gif palette in the first place), so an
indexed PNG with a transparent palette slot is byte-for-byte lossless and
about half the size of the RGBA version. Less to carry in the initramfs and
in the live ISO squashfs.

The script theme advances frames on refresh ticks; acreetion.script assumes
60 ms per frame (3 ticks at the theme's 50 Hz rate). If the gif is ever
re-exported at a different speed, this fails instead of silently desyncing.
"""
import io
import os
import sys

import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.abspath(os.path.join(HERE, '..', '..', '..', '..', '..', '..'))
SRC = sys.argv[1] if len(sys.argv) > 1 else os.path.join(REPO_ROOT, 'rocket-blastoff.gif')
EXPECTED_MS = 60

im = Image.open(SRC)
if im.format != 'GIF':
    sys.exit(f'{SRC} is not a GIF (got {im.format})')

for i in range(im.n_frames):
    im.seek(i)
    delay = im.info.get('duration')
    if delay != EXPECTED_MS:
        sys.exit(f'frame {i} lasts {delay} ms, theme expects {EXPECTED_MS} ms; '
                 'update FLARE/FRAME timing in acreetion.script too')

    rgba = np.array(im.convert('RGBA'))
    h, w, _ = rgba.shape
    alpha = rgba[..., 3]
    if not np.isin(alpha, (0, 255)).all():
        sys.exit(f'frame {i} has partial alpha; indexed PNG cannot hold it')

    opaque = alpha == 255
    cols, inv = np.unique(rgba[..., :3][opaque].reshape(-1, 3), axis=0,
                          return_inverse=True)
    if len(cols) > 255:
        # one palette slot is reserved for transparent
        sys.exit(f'frame {i} has {len(cols)} opaque colours (>255); '
                 'needs RGBA PNG instead')

    # palette slot 0 is the transparent pixel, opaque colours are 1..N
    idx = np.zeros((h, w), np.uint8)
    idx[opaque] = (inv + 1).astype(np.uint8)
    frame = Image.fromarray(idx, 'P')
    pal = [0, 0, 0]
    for c in cols:
        pal += [int(c[0]), int(c[1]), int(c[2])]
    pal += [0] * (768 - len(pal))
    frame.putpalette(pal)

    buf = io.BytesIO()
    frame.save(buf, 'PNG', optimize=True, transparency=0)
    data = buf.getvalue()

    # prove the round trip before writing: a lossy frame here would show up
    # as banding in the boot splash where nobody is looking closely enough
    back = np.array(Image.open(io.BytesIO(data)).convert('RGBA'))
    if (not np.array_equal(alpha, back[..., 3])
            or not np.array_equal(rgba[opaque][:, :3], back[opaque][:, :3])):
        sys.exit(f'frame {i} did not round-trip losslessly')

    out = os.path.join(HERE, f'rocket-{i:02d}.png')
    with open(out, 'wb') as f:
        f.write(data)

print(f'wrote {im.n_frames} frames from {SRC} to {HERE}')
