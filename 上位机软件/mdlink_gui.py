#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
mdlink_gui.py —— 山地救援视觉终端 · 遥测/控制上位机

功能
----
1. 实时遥测：帧率 / 平均亮度 / 曝光 / 增益 / 模式 / 开关生效态 / 下行收发计数
2. 一键控制：OSD 文字开关、动作识别开关、AE 自动手动、立刻回帧
3. 画面区：协议已预留 IMAGE 通道（type=5），当前固件还没做抓拍——面板会显示
   “无图像通道”，等 FPGA 侧抓拍模块上线后**这里不用改代码**就能出图。
4. 日志：每条命令与每个异常都带时间戳。

用法
----
    python mdlink_gui.py                 # 打开窗口
    python mdlink_gui.py --console       # 不开窗口，连板子读 10 帧（自检用）
"""
from __future__ import annotations

import os
import argparse
import queue
import sys
import threading
import time
import tkinter as tk
from tkinter import ttk

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mdlink  # noqa: E402  复用 PC 端协议实现（crc16 / 帧切片 / 解析）

try:
    from PIL import Image, ImageTk
    HAS_PIL = True
except Exception:
    HAS_PIL = False

try:
    import serial
    from serial.tools import list_ports
except Exception:                                    # pragma: no cover
    serial = None
    list_ports = None

BAUDS = ["921600", "3000000", "115200", "230400"]

CMD_AE_AUTO = 0x10
CMD_OSD = 0x11
CMD_MOT = 0x12
CMD_ACK = 0x20

HINT_TEXT = "点「📷 抓拍一张」：板上抓 160×120 RGB565，约 0.23 s 回传（3 Mbps）。"
SNAP_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "snaps")
EV_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "evidence")

BG = "#0d1421"
CARD = "#121c2e"
LINE = "#22304a"
CYAN = "#38e1d0"
AMBER = "#ffb02e"
GREEN = "#48d17a"
RED = "#ff6b6b"
GREY = "#93a4bd"
WHITE = "#e8eef7"


# ---------------------------------------------------------------- 串口线程
class Link(threading.Thread):
    """后台读串口，切帧后把 Telemetry 丢进队列。"""

    def __init__(self, port: str, baud: int, out_q: queue.Queue):
        super().__init__(daemon=True)
        self.port, self.baud, self.q = port, baud, out_q
        self.sp = None
        self.framer = mdlink.UartFramer()
        self.running = False

    def run(self):
        try:
            self.sp = serial.Serial(self.port, self.baud, timeout=0.2)
        except Exception as exc:
            msg = str(exc)
            hint = '（端口被占用：先关掉串口助手/另一个上位机，或先运行 烧录修复\\reset_usb.ps1）' \
                   if ('denied' in msg.lower() or 'busy' in msg.lower() or '拒绝' in msg or '占用' in msg) else ''
            self.q.put(("error", f"打开 {self.port} 失败：{msg}{hint}"))
            return
        self.running = True
        self.q.put(("log", f"已连接 {self.port} @ {self.baud}"))
        while self.running:
            try:
                data = self.sp.read(256)
            except Exception as exc:
                self.q.put(("error", f"读串口失败：{exc}"))
                break
            if not data:
                continue
            for payload in self.framer.feed(data):
                t, chunk = mdlink.parse_payload(payload)
                if t is not None:
                    self.q.put(("tlm", (t, chunk)))
        try:
            if self.sp and self.sp.is_open:
                self.sp.close()
        except Exception:
            pass

    def send_cmd(self, cmd: int, arg: int = 0):
        if not (self.sp and self.sp.is_open):
            self.q.put(("error", "串口未连接"))
            return
        payload = bytes([0x4D, 0x43, cmd & 0xFF, arg & 0xFF])
        crc = mdlink.crc16_ccitt(payload)
        frame = b"\xAA\x55" + len(payload).to_bytes(2, "little") + payload + crc.to_bytes(2, "little")
        try:
            self.sp.write(frame)
            self.q.put(("log", f"TX cmd=0x{cmd:02X} arg={arg}  (crc=0x{crc:04X})"))
        except Exception as exc:
            self.q.put(("error", f"写串口失败：{exc}"))

    def stop(self):
        self.running = False


# ---------------------------------------------------------------- 界面
class App:
    def __init__(self, root: tk.Tk):
        self.root = root
        self.q: queue.Queue = queue.Queue()
        self.link: Link | None = None
        self.last_t: mdlink.Telemetry | None = None
        self.n_frame = 0
        self.t0 = time.time()
        self.cap = None          # 抓拍中的字节缓冲
        self.cap_meta = None
        self.cap_t0 = 0.0
        self.cap_photo = None

        root.title("山地救援视觉终端 · 遥测/控制台")
        root.configure(bg=BG)
        root.geometry("1240x900+30+20")
        root.minsize(1150, 820)

        self._build_top()
        self._build_metrics()
        self._build_ctrl()
        self._build_preview()
        self._build_log()

        self.root.after(50, self._pump)

    # ---------------- 顶部：串口
    def _build_top(self):
        bar = tk.Frame(self.root, bg=CARD, padx=12, pady=10)
        bar.pack(fill="x", side="top")
        tk.Label(bar, text="端口", bg=CARD, fg=GREY).pack(side="left")
        self.cmb_port = ttk.Combobox(bar, width=10, values=self._ports(), state="readonly")
        self.cmb_port.pack(side="left", padx=(6, 12))
        if self.cmb_port["values"]:
            self.cmb_port.current(0)
        tk.Label(bar, text="波特率", bg=CARD, fg=GREY).pack(side="left")
        self.cmb_baud = ttk.Combobox(bar, width=8, values=BAUDS, state="readonly")
        self.cmb_baud.current(0)
        self.cmb_baud.pack(side="left", padx=(6, 12))

        self.btn_conn = tk.Button(bar, text="连接", width=8, bg=CYAN, fg="#06202a",
                                  relief="flat", command=self._toggle_conn)
        self.btn_conn.pack(side="left")
        self.lbl_state = tk.Label(bar, text="未连接", bg=CARD, fg=GREY)
        self.lbl_state.pack(side="left", padx=12)

        tk.Button(bar, text="立刻回帧", bg=CARD, fg=WHITE, relief="flat",
                  command=lambda: self._cmd(CMD_ACK, 0)).pack(side="right")

    def _ports(self):
        if list_ports is None:
            return ["COM5"]
        devs = [p.device for p in list_ports.comports()]
        # 把 USB 串口（板载 FTDI）排前面，避免默认选中蓝牙口
        usb = [p.device for p in list_ports.comports()
               if "USB" in (p.description or "")]
        rest = [d for d in devs if d not in usb]
        return (usb + rest) or ["COM5"]

    # ---------------- 指标卡片
    def _build_metrics(self):
        wrap = tk.Frame(self.root, bg=BG, padx=12, pady=6)
        wrap.pack(fill="x")
        self.vals = {}
        cards = [("fps", "帧率", "—", CYAN), ("luma", "平均亮度", "—", GREEN),
                 ("ae", "曝光", "—", AMBER), ("ag", "增益", "—", AMBER),
                 ("mode", "图像模式", "—", WHITE), ("flags", "开关生效态", "—", CYAN),
                 ("rx_ok", "下行 OK", "—", GREEN), ("rx_err", "下行错误", "—", RED)]
        for i, (key, title, preview, color) in enumerate(cards):
            c = tk.Frame(wrap, bg=CARD, padx=12, pady=6, highlightbackground=LINE,
                         highlightthickness=1)
            c.grid(row=i // 4, column=i % 4, sticky="nsew", padx=5, pady=5)
            wrap.columnconfigure(i % 4, weight=1)
            tk.Label(c, text=title, bg=CARD, fg=GREY, font=("Microsoft YaHei UI", 8)).pack(anchor="w")
            lbl = tk.Label(c, text=preview, bg=CARD, fg=color, font=("Consolas", 17, "bold"))
            lbl.pack(anchor="w")
            self.vals[key] = lbl

    # ---------------- 控制按钮
    def _build_ctrl(self):
        box = tk.Frame(self.root, bg=BG, padx=12)
        box.pack(fill="x")
        tk.Label(box, text="控制", bg=BG, fg=GREY).pack(anchor="w", pady=(6, 4))
        row = tk.Frame(box, bg=BG)
        row.pack(fill="x")

        def mk(text, cmd, arg, color):
            b = tk.Button(row, text=text, bg=CARD, fg=color, relief="flat", width=13, pady=6,
                          activebackground=LINE, activeforeground=color,
                          command=lambda: self._cmd(cmd, arg))
            b.pack(side="left", padx=(0, 8))
            return b

        mk("OSD 文字 · 开", CMD_OSD, 1, CYAN)
        mk("OSD 文字 · 关", CMD_OSD, 0, GREY)
        mk("动作识别 · 开", CMD_MOT, 1, GREEN)
        mk("动作识别 · 关", CMD_MOT, 0, GREY)
        mk("AE · 自动", CMD_AE_AUTO, 1, AMBER)
        mk("AE · 手动", CMD_AE_AUTO, 0, AMBER)
        mk("📷 抓拍一张", 0x21, 0, GREEN)
        row2 = tk.Frame(box, bg=BG)
        row2.pack(fill="x", pady=(6, 0))
        b = tk.Button(row2, text="📂 抓拍目录", bg=CARD, fg=GREY, relief="flat", width=14, pady=5,
                      activebackground=LINE, activeforeground=WHITE, command=self._open_snapdir)
        b.pack(side="left", padx=(0, 10))

        # ---- 手工测试取证 ----
        tk.Label(row2, text="本步备注", bg=BG, fg=GREY).pack(side="left", padx=(0, 4))
        self.ent_note = tk.Entry(row2, width=28, bg="#0a1018", fg=WHITE,
                                 insertbackground=WHITE, relief="flat")
        self.ent_note.pack(side="left", ipady=5)
        self.btn_ev = tk.Button(row2, text="📸 存证据", bg=AMBER, fg="#1a1200", relief="flat",
                                width=12, pady=5, command=self._save_evidence)
        self.btn_ev.pack(side="left", padx=(10, 0))

    # ---------------- 画面区
    def _build_preview(self):
        box = tk.Frame(self.root, bg=BG, padx=12, pady=4)
        box.pack(fill="x", expand=False)
        tk.Label(box, text="画面", bg=BG, fg=GREY).pack(anchor="w")
        self.cv = tk.Canvas(box, bg="#0a1018", height=180, highlightthickness=1,
                            highlightbackground=LINE)
        self.cv.pack(fill="x")
        self.cv_text = self.cv.create_text(
            500, 52, fill=GREY, font=("Microsoft YaHei UI", 10),
            text=HINT_TEXT)

    def _hint(self, msg=HINT_TEXT):
        """清空画布并放一行提示（画布被 delete 之后 id 会失效，必须重建）。"""
        self.cv.delete("all")
        self.cv_text = self.cv.create_text(
            max(self.cv.winfo_width(), 320) // 2,
            max(self.cv.winfo_height(), 120) // 2,
            fill=GREY, font=("Microsoft YaHei UI", 10), text=msg)

    # ---------------- 日志
    def _build_log(self):
        box = tk.Frame(self.root, bg=BG, padx=12, pady=8)
        box.pack(fill="both", expand=True)
        self.txt = tk.Text(box, bg="#0a1018", fg=GREY, relief="flat", height=6,
                           font=("Consolas", 9), insertbackground=GREY)
        self.txt.pack(fill="both", expand=True)
        self.txt.insert("end", "就绪。选择端口后点“连接”。\n")
        self.txt.see("end")

    # ---------------- 逻辑
    def _toggle_conn(self):
        if self.link and self.link.running:
            self.link.stop()
            self.link = None
            self.btn_conn.config(text="连接", bg=CYAN)
            self.lbl_state.config(text="未连接", fg=GREY)
            return
        if serial is None:
            self._log("没有 pyserial：pip install pyserial")
            return
        port = self.cmb_port.get()
        baud = int(self.cmb_baud.get())
        self.link = Link(port, baud, self.q)
        self.link.start()
        self.btn_conn.config(text="断开", bg=RED)
        self.lbl_state.config(text=f"{port} @ {baud}", fg=GREEN)

    def _save_evidence(self):
        """截当前窗口 + 把遥测写一行到 evidence.csv。"""
        os.makedirs(EV_DIR, exist_ok=True)
        ts = time.strftime("%Y%m%d_%H%M%S")
        note = (self.ent_note.get() or "").strip()
        png = os.path.join(EV_DIR, f"ev_{ts}.png")
        ok_img = False
        try:
            from PIL import ImageGrab
            # 先把自己提到最前，否则截到的是它上面的窗口
            self.root.lift()
            self.root.attributes("-topmost", True)
            self.root.update()
            time.sleep(0.25)
            # 用 Win32 GetWindowRect 拿带边框的真实窗口矩形，避免裁歪
            try:
                import ctypes
                from ctypes import wintypes
                hwnd = int(self.root.wm_frame(), 16)
                r = wintypes.RECT()
                ctypes.windll.user32.GetWindowRect(hwnd, ctypes.byref(r))
                x, y, w, h = r.left, r.top, r.right - r.left, r.bottom - r.top
            except Exception:
                x, y = self.root.winfo_rootx(), self.root.winfo_rooty()
                w, h = self.root.winfo_width(), self.root.winfo_height()
            img = ImageGrab.grab(bbox=(x, y, x + w, y + h))
            img.save(png)
            ok_img = True
            self.root.attributes("-topmost", False)
        except Exception as exc:
            self._log(f"截图失败：{exc}")

        t = self.last_t
        row = [ts, note,
               f"{t.fps_x10/10:.1f}" if t and t.fps_x10 is not None else "",
               t.luma_mean if t else "", t.ae if t else "", t.ag if t else "",
               t.mode if t else "",
               ("文字开" if (t and t.status_bits and t.status_bits & 1) else "文字关") if t else "",
               ("动作开" if (t and t.status_bits and t.status_bits & 2) else "动作关") if t else "",
               (t.body[11] if t and len(t.body) > 11 else ""),
               os.path.basename(png) if ok_img else "(截图失败)"]
        csv_path = os.path.join(EV_DIR, "evidence.csv")
        new_file = not os.path.exists(csv_path)
        with open(csv_path, "a", newline="", encoding="utf-8-sig") as f:
            import csv as _csv
            wr = _csv.writer(f)
            if new_file:
                wr.writerow(["时间", "备注", "帧率", "亮度", "曝光", "增益", "模式",
                             "文字", "动作", "下行OK", "截图文件"])
            wr.writerow(row)
        self._log(f"已存证据：{os.path.basename(png)}  备注='{note}'")
        self.ent_note.delete(0, "end")

    def _open_snapdir(self):
        os.makedirs(SNAP_DIR, exist_ok=True)
        try:
            os.startfile(SNAP_DIR)      # Windows
        except Exception:
            self._log(f"抓拍目录：{SNAP_DIR}")

    def _start_capture(self):
        if not self.link:
            self._log("未连接，抓拍命令未发送")
            self._hint()
            return
        self.cap = None
        self.cap_meta = None
        self.cap_t0 = time.time()
        self._hint("抓拍中 … 请稍候（约 0.25 s）")
        self.link.send_cmd(0x21, 0)      # 直接发，不要再走 _cmd（否则递归）

    def _on_chunk(self, chunk):
        """攒 IMAGE 块，齐了或超时就画出来。"""
        if self.cap_meta is None:
            self.cap_meta = chunk
            self.cap = bytearray(chunk["w"] * chunk["h"] * 2)
        off = chunk["idx"] * 512
        n = min(512, len(chunk["data"]), len(self.cap) - off)
        if n > 0:
            self.cap[off:off + n] = chunk["data"][:n]
        if chunk["idx"] + 1 >= chunk["total"] or (time.time() - self.cap_t0) > 2.5:
            self._render_snapshot()

    def _render_snapshot(self):
        if not self.cap or self.cap_meta is None:
            return
        w, h = self.cap_meta["w"], self.cap_meta["h"]
        rgb = bytearray(w * h * 3)
        for i in range(w * h):
            v = self.cap[2 * i] | (self.cap[2 * i + 1] << 8)
            r5, g6, b5 = (v >> 11) & 0x1F, (v >> 5) & 0x3F, v & 0x1F
            rgb[3 * i] = (r5 << 3) | (r5 >> 2)
            rgb[3 * i + 1] = (g6 << 2) | (g6 >> 4)
            rgb[3 * i + 2] = (b5 << 3) | (b5 >> 2)
        if not HAS_PIL:
            self._log("没有 PIL，抓拍数据已收到但无法显示（pip install pillow）")
            return
        im = Image.frombytes("RGB", (w, h), bytes(rgb))
        cw = max(self.cv.winfo_width(), 320)
        ch = max(self.cv.winfo_height(), 160)
        sc = min(cw / w, ch / h)
        im = im.resize((int(w * sc), int(h * sc)), Image.NEAREST)
        # 先存盘（原尺寸），再显示
        try:
            os.makedirs(SNAP_DIR, exist_ok=True)
            fn = os.path.join(SNAP_DIR, time.strftime("snap_%Y%m%d_%H%M%S.png"))
            Image.frombytes("RGB", (w, h), bytes(rgb)).save(fn)
            self._log(f"已保存：{fn}")
        except Exception as exc:
            self._log(f"存盘失败：{exc}")

        self.cap_photo = ImageTk.PhotoImage(im)
        self.cv.delete("all")
        self.cv.create_image(cw // 2, ch // 2, image=self.cap_photo)
        self.cv_text = None
        self._log(f"画面已更新：{w}×{h} RGB565（{self.cap_meta['total']} 块）")
        self.cap = None
        self.cap_meta = None

    def _cmd(self, cmd: int, arg: int):
        if cmd == 0x21:
            self._start_capture()
            return
        if self.link:
            self.link.send_cmd(cmd, arg)
        else:
            self._log("未连接，命令未发送")

    def _log(self, msg: str):
        self.txt.insert("end", f"{time.strftime('%H:%M:%S')}  {msg}\n")
        self.txt.see("end")

    def _pump(self):
        # 抓拍超时兜底：3 s 没进展就把提示恢复，避免一直挂在"抓拍中"
        if self.cap_meta is not None and (time.time() - self.cap_t0) > 3.0:
            self.cap_meta = None
            self.cap = None
            self._hint()
            self._log("抓拍超时（没收到图像块）")
        try:
            while True:
                kind, data = self.q.get_nowait()
                if kind == "tlm":
                    self._on_tlm(*data)
                elif kind == "log":
                    self._log(data)
                elif kind == "error":
                    self._log("⚠ " + data)
        except queue.Empty:
            pass
        self.root.after(50, self._pump)

    def _on_tlm(self, t, chunk):
        if chunk is not None:          # IMAGE 帧：只喂图像，不动指标卡
            self._on_chunk(chunk)
            return
        self.last_t = t
        self.n_frame += 1
        self.vals["fps"].config(text=f"{t.fps_x10 / 10:.1f}" if t.fps_x10 is not None else "—")
        self.vals["luma"].config(text=f"{t.luma_mean}" if t.luma_mean is not None else "—")
        self.vals["ae"].config(text=f"{t.ae}" if t.ae is not None else "—")
        self.vals["ag"].config(text=f"{t.ag}" if t.ag is not None else "—")
        self.vals["mode"].config(text=f"{t.mode}")
        fl = t.status_bits if t.status_bits is not None else 0
        desc = "文字{} 动作{}".format("开" if fl & 1 else "关", "开" if fl & 2 else "关")
        self.vals["flags"].config(text=desc)
        self.vals["rx_ok"].config(text=f"{t.body[11] if len(t.body) > 11 else 0}")
        self.vals["rx_err"].config(text=f"{t.drop_cnt & 0xFF if t.drop_cnt is not None else 0}")

        if chunk is not None:
            self._log(f"IMAGE chunk {chunk['idx'] + 1}/{chunk['total']} "
                      f"{chunk['w']}x{chunk['h']} fmt={chunk['fmt']} bytes={len(chunk['data'])}")


# ---------------------------------------------------------------- console 自检
def console(port: str, baud: int, seconds: float = 6.0):
    q: queue.Queue = queue.Queue()
    link = Link(port, baud, q)
    link.start()
    end = time.time() + seconds
    n = 0
    while time.time() < end:
        try:
            kind, data = q.get(timeout=0.3)
        except queue.Empty:
            continue
        if kind == "tlm":
            t, _ = data
            n += 1
            print(t.summary())
        elif kind == "log":
            print("[log]", data)
        elif kind == "error":
            print("[err]", data)
    link.stop()
    print(f"\n收到 {n} 帧（{seconds:.0f} 秒）")
    return 0 if n else 1


def _dpi_aware():
    """让 Tk/截屏都用物理像素，否则 150% 缩放下截图会裁歪。"""
    try:
        import ctypes
        ctypes.windll.shcore.SetProcessDpiAwareness(2)
    except Exception:
        try:
            ctypes.windll.user32.SetProcessDPIAware()
        except Exception:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--console", action="store_true")
    ap.add_argument("--port", default="COM5")
    ap.add_argument("--baud", type=int, default=921600)
    ap.add_argument("--seconds", type=float, default=6.0)
    ap.add_argument("--autotest", action="store_true", help="自动连接+抓拍一次后退出（自检用）")
    ap.add_argument("--autoev", action="store_true", help="自动连接+存一条证据后退出")
    a = ap.parse_args()
    _dpi_aware()
    if a.console:
        sys.exit(console(a.port, a.baud, a.seconds))
    root = tk.Tk()
    app = App(root)
    if a.autoev:
        def _auto2():
            app.cmb_port.set(a.port)
            app.cmb_baud.set(str(a.baud))
            app._toggle_conn()
        def _ev():
            app.ent_note.insert(0, "自检：存证据按钮")
            app._save_evidence()
        root.after(400, _auto2)
        root.after(2500, _ev)
        root.after(5000, root.destroy)
    if a.autotest:
        def _auto():
            app.cmb_port.set(a.port)
            app.cmb_baud.set(str(a.baud))
            app._toggle_conn()
        root.after(400, _auto)
        root.after(1800, app._start_capture)
        root.after(9000, root.destroy)
    root.mainloop()


if __name__ == "__main__":
    main()
