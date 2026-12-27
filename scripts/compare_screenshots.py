#!/usr/bin/env python3
"""Compare two PNG screenshots by decoding to raw RGB via ffmpeg."""
import subprocess, sys, os

def raw(path):
    return subprocess.check_output([
        'ffmpeg', '-v', 'error', '-i', path, '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'
    ])

def main():
    if len(sys.argv) < 3:
        print('usage: compare_screenshots.py actual.png baseline.png')
        return 2
    a, b = sys.argv[1], sys.argv[2]
    if not os.path.exists(a) or not os.path.exists(b):
        print('missing screenshot baseline or actual')
        return 2
    da, db = raw(a), raw(b)
    if len(da) != len(db):
        print(f'FAIL size mismatch actual={len(da)} baseline={len(db)}')
        return 1
    if not da:
        print('FAIL empty screenshot')
        return 1
    diff = sum(abs(x - y) for x, y in zip(da, db)) / (len(da) * 255.0)
    print(f'screenshot mean abs diff: {diff:.4f}')
    threshold = float(os.environ.get('SCREENSHOT_TOLERANCE', '0.08'))
    if diff > threshold:
        print(f'FAIL screenshot diff {diff:.4f} > {threshold}')
        return 1
    print('PASS screenshot regression')
    return 0

if __name__ == '__main__':
    sys.exit(main())
