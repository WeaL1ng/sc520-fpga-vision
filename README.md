# 基于安路 PH1P35 的高性能实时视觉终端

> 2026 全国大学生嵌入式芯片与系统设计竞赛 · FPGA 创新设计赛道 · 安路赛道 · 选题二
> 「基于安路 FPGA 的实时数字图像处理系统」
> 器件 PH1P35MDG324（-3）｜ 工具 TangDynasty 6.2.178840 ｜ 1280×720 @ 60 fps

一套**纯 RTL**（Verilog-2001，无软核/无外部处理器）的实时视觉通路：

```
SC520CS ──MIPI 2lane RAW10──> D-PHY ──> CSI 解包 ──> RAW10 解包
   ──> 去马赛克 ──> AWB ──> 五种图像模式 ──> 128 bit 打包
   ──> DDR2 四 BANK 帧缓存（固定 2 帧延迟）──> HDMI 720p60 + OSD
        ├─ 颜色目标检测（Cb/Cr 三判据 + 8×8 tile 命中统计 + 包围框/坐标）
        ├─ 运动检测（帧差 + σ-δ 背景 + 腐蚀 + 全局光照抑制）
        ├─ AE 闭环（亮度统计 → 控制器 → I2C 写曝光/增益）
        └─ UART 遥测 / 远程控制 / 160×120 抓拍（自定义 mdlink 协议）
```

## 1. 交付指标（v3，2026-11-01 构建）

| 项 | 值 |
|---|---|
| 分辨率 / 刷新 | 1280×720，显示 60.6 Hz（像素时钟 75.002 MHz，HTotal 1650 / VTotal 750） |
| 视频输入 | MIPI D-PHY 2-lane，RAW10，103.5 MHz 字节时钟（SC520CS 828 Mbps/lane） |
| 视频输出 | HDMI 1.4 TMDS，3 对数据 + 1 对时钟 |
| 帧缓存 | DDR2，4 BANK，每帧 2.64 MiB，`rp = wp + 2`（固定 2 帧延迟） |
| 资源 | 12 582 slices（**59.30%**）、71 / 108 ERAM、**11 / 40 DSP**（8 个来自厂商 AWB） |
| 时序 | Setup WNS **+0.180 ns**、Hold WNS +0.020 ns，**0 违例** |
| 图像模式 | 原图 / 灰度 / 二值化 / 反色 / 卡通（按键循环，帧首锁存） |
| 目标检测 | 16×9 个 80×80 tile，Cb/Cr + 归一化色比，命中阈值 512，长宽比 ≥2.5 判 BAR |
| 运动检测 | 8×8 块（160×90 = 14 400 块），背景自适应，阈值 24，2×2 腐蚀 |
| AE | 目标亮度 112，死区 ±3%，过曝 2% 强制降曝光，每 2 帧动作一次 |
| 串口 | 921600 8N1；STATUS 2 Hz；命令 ACK；抓拍 160×120 RGB565 |

## 2. 工程树

```
.
├─ README.md
├─ rtl/             RTL 源码：顶层 / ISP / DDR / HDMI / 检测 / AE / 串口 / 抓拍
├─ constraints/     引脚约束 pin.adc
├─ ip/              PLL / FIFO / 除法器等 IP
├─ project/         TD 工程：camera_to_dsi_display.al + .sdc
├─ sim/             testbench：tb + P1b/P3/P4/P5/P6/P7
├─ tools/           构建 / 校验 / 打包脚本
├─ host/            PC 上位机：GUI、mdlink 协议、抓拍、测试卡
├─ doc/             设计、复盘、交接、验收、工程分析
└─ bitstream/       位流说明（位流不入库，见 Release）
```

> `project/camera_to_dsi_display_Runs/`（综合/布线数据库、位流、报告）不入库，重新构建即可生成。

## 3. 构建

1. 用 TD 6.2 打开 `project/camera_to_dsi_display.al`，确认器件 `PH1P35MDG324`、Speed `-3`；
2. 依次运行 `syn_1`（综合）→ `phy_1`（布局布线）→ bitgen；
3. 产物：`project/camera_to_dsi_display_Runs/phy_1/camera_to_dsi_display.bit`。

注意事项（都踩过）：

- **构建路径必须全 ASCII**（中文路径会失败）；
- 命令行 TD 读的是 `_Runs/<run>/*.prj`，不是 `.al`；新增 `.v` 必须同时登记 `.al`、`syn_1/*.prj`、`phy_1/*.prj`，否则报 `HDL-8007 black box`，而 TD 仍会“成功”产出新时间戳的位流（假成功）；
- `set sp 1` 只能放在 `phy_1/settings.cfg`；要真正重综合，`start_step` 必须为 `read_design`；
- 构建结果核对：`route.qor` 的 WNS/TNS/违例、`*.area` 的 ERAM=71 / DSP=11；
- `tools/` 里的脚本是在旧目录（`user_source/`、`td_project/`）下写的，直接跑前先改路径。

## 4. 运行

1. 烧录位流（JTAG 或 QSPI Flash），接 MIPI 排线、HDMI 显示器、USB（供电 + 串口）；
2. 上电约 10 s 出现实时画面与 OSD（安路 Logo、模式号、检测框、坐标、AE 状态行）；
3. 上位机：

```powershell
cd host
python mdlink_gui.py            # 选 COM 口与 921600，点“连接”
python mdlink_gui.py --console --port COM5 --seconds 6   # 无窗口自检
```

4. 点“抓拍一张”，约 0.45 s 后画面区出现 160×120 RGB565 缩略图，PNG 存到 `host/snaps/`。

## 5. 串口协议（mdlink）

- 物理帧：`AA 55 | LEN(2, LE) | PAYLOAD | CRC16(2, LE)`，CRC16-CCITT（poly 0x1021，init 0xFFFF），只覆盖 PAYLOAD；
- `TYPE_STATUS = 0x01`：16 B TLM 头 + 16 B 体（luma / clip‰ / AE / AG / fps×10 / status_bits / rx_ok / drop_cnt）；
- `TYPE_IMAGE = 0x05`：16 B TLM 头 + 12 B 图像头（frame_seq / chunk_idx / chunk_total / width / height / format / flags）+ ≤512 B 数据；
- 命令（4 B：`'M','C',cmd,arg`）：`0x10` AE 自动/手动、`0x11` OSD 文字、`0x12` 运动识别、`0x20` 立刻回帧、`0x21` 抓拍一张。

## 6. 已知限制

- 抓拍为 160×120 缩略图，UART 带宽下不是实时视频；
- `mipi_rx_error` 检测模块未接入（接 0），`video_in` 的错误保护分支属预留；
- 极暗场景下 AE/AG 会顶到执行机构上限，OSD 饱和位显示 `+`；
- 暗光下哑光橙与肤色 Cb/Cr 接近（相差约 3 LSB），当前策略优先认哑光橙；
- Hold 余量仅 +0.020 ns，加逻辑前先看时序余量。

## 7. 发布物

位流、演示视频、技术文档在 **Releases**：

<https://github.com/WeaL1ng/sc520-fpga-vision/releases/tag/v3-20261101>

## 8. 版本

- 2026-12-07：按工程树重排（`rtl / constraints / ip / project / sim / tools / host / doc / bitstream`），`.al` 相对路径同步更新；
- 2026-11-02：整理为核心的源码仓库，位流与报告见 Release；
- 2026-11-01：v3 —— 修 clip 千分比换算、拆 tready 组合环、OSD 每帧刷新，WNS +0.180 ns。
