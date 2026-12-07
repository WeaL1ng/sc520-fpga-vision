# -*- coding: utf-8 -*-
"""snap_capture.py —— 触发板上抓拍，收 RGB565 图并存 PNG（彩色）。

用法：
    python snap_capture.py --port COM5 --out snap.png [--baud 921600] [--seconds 1.5]
"""
from __future__ import annotations

import argparse
import os
import sys
import time

import serial

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mdlink  # noqa: E402


def send_cmd(sp, cmd, arg=0):
    payload = bytes([0x4D, 0x43, cmd & 0xFF, arg & 0xFF])
    crc = mdlink.crc16_ccitt(payload)
    sp.write(b"\xAA\x55" + len(payload).to_bytes(2, "little") + payload + crc.to_bytes(2, "little"))


def rgb565_to_rgb(data: bytes, w: int, h: int) -> bytes:
    """RGB565(小端) → RGB888。"""
    out = bytearray(w * h * 3)
    for i in range(w * h):
        v = data[2 * i] | (data[2 * i + 1] << 8)
        r5 = (v >> 11) & 0x1F
        g6 = (v >> 5) & 0x3F
        b5 = v & 0x1F
        out[3 * i]     = (r5 << 3) | (r5 >> 2)
        out[3 * i + 1] = (g6 << 2) | (g6 >> 4)
        out[3 * i + 2] = (b5 << 3) | (b5 >> 2)
    return bytes(out)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", default="COM5")
    ap.add_argument("--baud", type=int, default=921600)
    ap.add_argument("--out", default="snap.png")
    ap.add_argument("--seconds", type=float, default=1.6)
    a = ap.parse_args()

    sp = serial.Serial(a.port, a.baud, timeout=0.1)
    time.sleep(0.2)
    sp.reset_input_buffer()

    t0 = time.time()
    send_cmd(sp, 0x21)
    print(f"已发抓拍命令（{a.baud} bps），接收 {a.seconds:.1f}s ...")

    fr = mdlink.UartFramer()
    img = None
    meta = {}
    got = 0
    while time.time() - t0 < a.seconds:
        data = sp.read(2048)
        if not data:
            continue
        for payload in fr.feed(data):
            t, chunk = mdlink.parse_payload(payload)
            if t is None or chunk is None:
                continue
            got += 1
            if img is None:
                meta = {k: chunk[k] for k in ("w", "h", "total", "fmt", "frame_seq")}
                img = bytearray(chunk["w"] * chunk["h"] * 2)
            off = chunk["idx"] * 512
            n = min(512, len(chunk["data"]), len(img) - off)
            img[off:off + n] = chunk["data"][:n]
    sp.close()

    print(f"收到 IMAGE 块 {got}，头信息 {meta}，CRC ok {fr.ok} / bad {fr.bad_crc}")
    if img is None:
        print("没收到图像 —— 确认烧的是带 snap_tx 的位流、波特率一致")
        return 1

    w, h = meta["w"], meta["h"]
    rgb = rgb565_to_rgb(bytes(img), w, h)
    try:
        from PIL import Image
        im = Image.frombytes("RGB", (w, h), rgb)
        im = im.resize((w * 4, h * 4), Image.NEAREST)
        im.save(a.out)
        print(f"已保存 {a.out}（{w}×{h} RGB565 → ×4 放大）")
    except Exception as exc:
        with open(a.out + ".raw", "wb") as f:
            f.write(rgb)
        print(f"没有 PIL（{exc}），已存 RGB888 原始数据到 {a.out}.raw")
    return 0


if __name__ == "__main__":
    sys.exit(main())
