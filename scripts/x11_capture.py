#!/usr/bin/env python3
"""Capture root window of an X display to PPM using libX11 via ctypes."""
import ctypes, sys

class XImage(ctypes.Structure):
    _fields_ = [
        ('width', ctypes.c_int), ('height', ctypes.c_int),
        ('xoffset', ctypes.c_int), ('format', ctypes.c_int),
        ('data', ctypes.POINTER(ctypes.c_ubyte)),
        ('byte_order', ctypes.c_int), ('bitmap_unit', ctypes.c_int),
        ('bitmap_bit_order', ctypes.c_int), ('bitmap_pad', ctypes.c_int),
        ('depth', ctypes.c_int), ('bytes_per_line', ctypes.c_int),
        ('bits_per_pixel', ctypes.c_int),
        ('red_mask', ctypes.c_ulong), ('green_mask', ctypes.c_ulong),
        ('blue_mask', ctypes.c_ulong),
    ]

def main():
    if len(sys.argv) < 3:
        print('usage: x11_capture.py DISPLAY out.ppm [width height]')
        return 2
    display, out = sys.argv[1], sys.argv[2]
    x11 = ctypes.CDLL('libX11.so.6')
    x11.XOpenDisplay.restype = ctypes.c_void_p
    x11.XOpenDisplay.argtypes = [ctypes.c_char_p]
    x11.XDefaultRootWindow.restype = ctypes.c_ulong
    x11.XDefaultRootWindow.argtypes = [ctypes.c_void_p]
    x11.XGetImage.restype = ctypes.POINTER(XImage)
    x11.XGetImage.argtypes = [ctypes.c_void_p, ctypes.c_ulong, ctypes.c_int, ctypes.c_int,
                              ctypes.c_uint, ctypes.c_uint, ctypes.c_ulong, ctypes.c_int]
    x11.XFree.argtypes = [ctypes.c_void_p]
    dpy = x11.XOpenDisplay(display.encode())
    if not dpy:
        print('cannot open display', display)
        return 1
    root = x11.XDefaultRootWindow(dpy)
    w = int(sys.argv[3]) if len(sys.argv) > 3 else 440
    h = int(sys.argv[4]) if len(sys.argv) > 4 else 900
    ZPixmap = 2
    AllPlanes = 0xFFFFFFFFFFFFFFFF
    imgp = x11.XGetImage(dpy, root, 0, 0, w, h, AllPlanes, ZPixmap)
    if not imgp:
        print('XGetImage failed')
        return 1
    img = imgp.contents
    bpp = max(1, img.bits_per_pixel // 8)
    def channel(val, mask):
        if not mask:
            return 0
        shift = (mask & -mask).bit_length() - 1
        return (val & mask) >> shift
    rbits = (img.red_mask & -img.red_mask).bit_length() - 1 if img.red_mask else 0
    gbits = (img.green_mask & -img.green_mask).bit_length() - 1 if img.green_mask else 0
    bbits = (img.blue_mask & -img.blue_mask).bit_length() - 1 if img.blue_mask else 0
    rmax = (img.red_mask >> rbits) if img.red_mask else 255
    gmax = (img.green_mask >> gbits) if img.green_mask else 255
    bmax = (img.blue_mask >> bbits) if img.blue_mask else 255
    outdata = bytearray()
    for y in range(h):
        row = img.bytes_per_line * y
        for x in range(w):
            off = row + x * bpp
            val = 0
            for k in range(bpp):
                val |= int(img.data[off + k]) << (8 * k)
            r = channel(val, img.red_mask) * 255 // rmax if rmax else 0
            g = channel(val, img.green_mask) * 255 // gmax if gmax else 0
            b = channel(val, img.blue_mask) * 255 // bmax if bmax else 0
            outdata += bytes((r, g, b))
    with open(out, 'wb') as f:
        f.write(f'P6\n{w} {h}\n255\n'.encode())
        f.write(outdata)
    x11.XFree(imgp)
    return 0

if __name__ == '__main__':
    sys.exit(main())
