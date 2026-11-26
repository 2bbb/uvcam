#!/usr/bin/env python3
"""Capture tool for the "Geek szitman supercamera" (USB 2ce3:3828, Useeplus protocol) on macOS.

The device is not UVC. It speaks a vendor protocol over bulk endpoints:
  - interface 0 (iAP) EP 0x02 OUT : magic  FF 55 FF 55 EE 10
  - interface 1 alt 1  EP 0x01 OUT : start  BB AA 05 00 00
  - interface 1 alt 1  EP 0x81 IN  : UPP packets carrying JPEG fragments

Protocol notes from hbens/geek-szitman-supercamera (CC0).

Usage:
  .venv/bin/python supercam.py                 # MJPEG server on http://localhost:8080/
  .venv/bin/python supercam.py --port 9000
  .venv/bin/python supercam.py --save-dir pics # also save every frame
  .venv/bin/python supercam.py --probe         # dump the first packets and exit
"""

import argparse
import datetime
import os
import struct
import sys
import threading
import signal
import socketserver
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import usb.core
import usb.util

DEVICE_IDS = [(0x2CE3, 0x3828), (0x0329, 0x2022)]
IF_A, IF_B, IF_B_ALT = 0, 1, 1
EP_MAGIC_OUT, EP_CMD_OUT, EP_IN = 0x02, 0x01, 0x81
MAGIC = bytes([0xFF, 0x55, 0xFF, 0x55, 0xEE, 0x10])
START = bytes([0xBB, 0xAA, 0x05, 0x00, 0x00])
UPP_MAGIC = 0xBBAA
USB_HDR = struct.Struct("<HBH")    # magic, cid, length (excludes this 5-byte header)
CAM_HDR = struct.Struct("<BBBI")   # fid, cam_num, flags, g_sensor
READ_SIZE = 0x400
TIMEOUT_MS = 1000


def log(*a):
    print(*a, file=sys.stderr, flush=True)


def jpeg_size(buf):
    """Return (w, h) from a JPEG SOF marker, or None."""
    i = 2
    n = len(buf)
    while i + 9 < n:
        if buf[i] != 0xFF:
            i += 1
            continue
        m = buf[i + 1]
        if m in (0xD8, 0x01) or 0xD0 <= m <= 0xD7:
            i += 2
            continue
        seglen = (buf[i + 2] << 8) | buf[i + 3]
        if m in (0xC0, 0xC1, 0xC2):
            h = (buf[i + 5] << 8) | buf[i + 6]
            w = (buf[i + 7] << 8) | buf[i + 8]
            return w, h
        i += 2 + seglen
    return None


class Camera:
    def __init__(self):
        self.dev = None
        self.claimed = []

    def open(self):
        for vid, pid in DEVICE_IDS:
            self.dev = usb.core.find(idVendor=vid, idProduct=pid)
            if self.dev is not None:
                log(f"found device {vid:04x}:{pid:04x}")
                break
        else:
            raise SystemExit("supercamera not found (is it plugged in?)")
        dev = self.dev
        try:
            dev.set_configuration()
        except usb.core.USBError as e:
            log(f"set_configuration: {e} (continuing)")
        for intf in (IF_A, IF_B):
            try:
                usb.util.claim_interface(dev, intf)
                self.claimed.append(intf)
            except usb.core.USBError as e:
                log(f"claim interface {intf} failed: {e}")
                if intf == IF_B:
                    raise
        dev.set_interface_altsetting(interface=IF_B, alternate_setting=IF_B_ALT)
        try:
            dev.clear_halt(EP_CMD_OUT)
        except usb.core.USBError as e:
            log(f"clear_halt: {e} (continuing)")
        if IF_A in self.claimed:
            try:
                dev.write(EP_MAGIC_OUT, MAGIC, TIMEOUT_MS)
            except usb.core.USBError as e:
                # Happens when a previous session left the device streaming.
                log(f"magic write failed: {e} (continuing)")
        else:
            log("interface 0 not claimed; skipping magic write (stream may still start)")
        dev.write(EP_CMD_OUT, START, TIMEOUT_MS)
        log("stream start sent")

    def read(self):
        try:
            return bytes(self.dev.read(EP_IN, READ_SIZE, TIMEOUT_MS))
        except usb.core.USBTimeoutError:
            return None

    def close(self):
        if self.dev is None:
            return
        for intf in self.claimed:
            try:
                usb.util.release_interface(self.dev, intf)
            except usb.core.USBError:
                pass
        usb.util.dispose_resources(self.dev)


class FrameAssembler:
    """Rebuild JPEG frames from UPP packets (one packet per bulk read)."""

    def __init__(self, on_frame, on_button):
        self.on_frame = on_frame
        self.on_button = on_button
        self.buf = bytearray()
        self.hdr = None
        self.bad = 0

    def feed(self, data):
        if len(data) < USB_HDR.size + CAM_HDR.size:
            self.bad += 1
            return
        magic, cid, length = USB_HDR.unpack_from(data)
        if magic != UPP_MAGIC or cid not in (7, 11) or USB_HDR.size + length > len(data):
            self.bad += 1
            return
        fid, cam_num, flags, _g = CAM_HDR.unpack_from(data, USB_HDR.size)
        has_g, button, other = flags & 1, (flags >> 1) & 1, flags >> 2
        if self.buf and self.hdr[0] != fid:
            self.on_frame(bytes(self.buf), self.hdr[1])
            self.buf.clear()
        if not self.buf:
            if not (cam_num < 2 and has_g == 0 and other == 0):
                self.bad += 1
                return
            self.hdr = (fid, cam_num, has_g, other)
        elif self.hdr != (fid, cam_num, has_g, other):
            self.bad += 1
            return
        if button:
            self.on_button()
        self.buf += data[USB_HDR.size + CAM_HDR.size: USB_HDR.size + length]


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def server_bind(self):
        # HTTPServer.server_bind calls socket.getfqdn(), which can hang on macOS mDNS lookups.
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


class Hub:
    """Holds the latest frame and wakes up HTTP streamers."""

    def __init__(self, save_dir=None):
        self.cond = threading.Condition()
        self.frame = None
        self.seq = 0
        self.save_dir = save_dir
        self.save_all = False
        self.save_next = False
        self.count = 0
        self.t0 = time.monotonic()
        self.size = None

    def on_frame(self, jpg, cam_num):
        if not (jpg.startswith(b"\xff\xd8")):
            return
        with self.cond:
            self.frame = jpg
            self.seq += 1
            self.cond.notify_all()
        self.count += 1
        if self.size is None:
            self.size = jpeg_size(jpg)
            log(f"first frame: {len(jpg)} bytes, size={self.size}, cam={cam_num}")
        if self.save_dir and (self.save_all or self.save_next):
            self.save_next = False
            name = datetime.datetime.now().strftime("frame_%Y%m%d_%H%M%S_%f.jpg")
            with open(os.path.join(self.save_dir, name), "wb") as f:
                f.write(jpg)

    def on_button(self):
        if not self.save_next:
            log("BUTTON PRESS -> saving next frame")
        self.save_next = True

    def wait(self, last_seq, timeout=2.0):
        with self.cond:
            self.cond.wait_for(lambda: self.seq != last_seq, timeout)
            return self.frame, self.seq


INDEX_HTML = b"""<!doctype html><meta charset=utf-8><title>supercamera</title>
<style>body{margin:0;background:#111;display:grid;place-items:center;height:100vh}
img{max-width:100vw;max-height:100vh}</style><img src="/stream">"""


def make_handler(hub):
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            if self.path == "/":
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.end_headers()
                self.wfile.write(INDEX_HTML)
            elif self.path == "/snapshot":
                frame, _ = hub.wait(-1, 0)
                if frame is None:
                    frame, _ = hub.wait(0)
                if frame is None:
                    self.send_error(503, "no frame yet")
                    return
                self.send_response(200)
                self.send_header("Content-Type", "image/jpeg")
                self.send_header("Content-Length", str(len(frame)))
                self.end_headers()
                self.wfile.write(frame)
            elif self.path == "/stream":
                self.send_response(200)
                self.send_header("Content-Type", "multipart/x-mixed-replace; boundary=frame")
                self.send_header("Cache-Control", "no-cache")
                self.end_headers()
                seq = 0
                try:
                    while True:
                        frame, new = hub.wait(seq)
                        if frame is None or new == seq:
                            continue
                        seq = new
                        self.wfile.write(b"--frame\r\nContent-Type: image/jpeg\r\n"
                                         b"Content-Length: %d\r\n\r\n" % len(frame))
                        self.wfile.write(frame)
                        self.wfile.write(b"\r\n")
                except (BrokenPipeError, ConnectionResetError):
                    pass
            else:
                self.send_error(404)

    return H


def probe(cam, n=20):
    for i in range(n):
        d = cam.read()
        if d is None:
            log(f"[{i}] timeout")
            continue
        log(f"[{i}] {len(d)} bytes: {d[:24].hex(' ')}")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=8080)
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--save-dir", default="pics", help="where button-press snapshots go")
    ap.add_argument("--save-all", action="store_true", help="save every frame")
    ap.add_argument("--probe", action="store_true", help="dump raw packets and exit")
    args = ap.parse_args()

    def _stop(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    cam = Camera()
    cam.open()
    try:
        if args.probe:
            probe(cam)
            return
        os.makedirs(args.save_dir, exist_ok=True)
        hub = Hub(args.save_dir)
        hub.save_all = args.save_all
        asm = FrameAssembler(hub.on_frame, hub.on_button)

        srv = Server((args.host, args.port), make_handler(hub))
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        log(f"serving http://{args.host}:{args.port}/  (/stream, /snapshot)  Ctrl-C to quit")

        last = time.monotonic()
        last_count = 0
        while True:
            d = cam.read()
            if d is not None:
                asm.feed(d)
            now = time.monotonic()
            if now - last >= 5:
                fps = (hub.count - last_count) / (now - last)
                log(f"{fps:.1f} fps, size={hub.size}, bad packets={asm.bad}")
                last, last_count = now, hub.count
    except KeyboardInterrupt:
        pass
    except usb.core.USBError as e:
        log(f"USB error: {e}")
    finally:
        cam.close()


if __name__ == "__main__":
    main()
