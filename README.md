# PH1P35 视觉终端 —— 交付工程（v3，2026-11-01 修订）

安路 PH1P35MDG324（PH1P35 · -3）／ TD 6.2.178840 ／ 1280×720 ／ 4 个时钟域
摄像头 → ISP → DDR2 帧缓存 → HDMI 输出，含 AE 闭环、颜色目标检测、动作检测、
按键/拨码控制、LED+蜂鸣器、串口遥测与抓拍回传。

---

## 1. 目录

| 路径 | 说明 |
|---|---|
| `user_source/hdl_source/` | 全部 RTL（含厂商加密 IP 的 wrapper） |
| `user_source/constraints_source/pin.adc` | 引脚约束 |
| `td_project/camera_to_dsi_display.al` | 工程文件，TD 打开这个 |
| `td_project/camera_to_dsi_display.sdc` | 时序约束 |
| `td_project/camera_to_dsi_display_Runs/` | 构建产物（`*.bit`、`*.db` 未入库，见下） |
| └ `phy_1/route.qor` / `camera_to_dsi_display_phy.area` / `final_timing.rpt` | 时序与面积证据 |
| `SHA256SUMS.txt` | 上述产物的校验和，可用来确认"bit 出自这份源码" |

> **位流、演示视频、技术文档**不在仓库内（体积大），请到本仓库 **Releases → `v3-20261101`** 下载：
>
> | 附件 | 说明 |
> |---|---|
> | `camera_to_dsi_display.bit` | 烧写用位流（1.7 MB） |
> | `…三分钟版.mp4` | 演示视频，179.8 s / 1080p30 |
> | `…技术文档-修订版4.docx` | 技术文档 |
>
> 克隆下来的仓库是**源码工程**：`Runs/` 下只有时序与面积报告，没有 `*.bit` 和 `*.db`。
> 需要位流时，要么用 Release 里的，要么在 TD 里重新跑 syn/phy 生成。


## 2. 本版（v3）相对上一版改了什么

1. **`mdlink_tx.v` clip 千分比换算修对** —— 上一版常数用 1422（= 按 1024×720 算满幅，
   偏高 25%），且乘法在 20 位上下文里做、右移 20 位恒为 0。现改为 `(I_clip * 32'd1138) >> 20`。
   副作用：多用 1 个 DSP（10→11 / 40），已在该行注释里记明。
2. **`isp_top.v` 拆掉 tready 组合环** —— gb/ct 的 `O_tready` 原本既作模块输出又被 `assign` 驱动，
   且回接到自己的输入。上一版综合报 `TMR-2507 CRITICAL-WARNING: Combinational loop` ×3。
3. **OSD 的 AE 信息行改为每帧刷新** —— 原来只在 AE/AG/饱和变化时刷，AE 落进死区后
   屏上的"平均亮度 / 过曝计数"永久冻结。
4. ~~`luma_stats.v` 增加 `I_tuser` 帧首对齐~~ —— **评估后不采纳**：tuser 在 awb 输出端比数据早
   2 拍，要做对必须把"帧末结算"提到最高优先级，实测多花 **274 切片**（58.9% → 60.2%）、
   WNS 掉 11 ps，而它防的是一个从未在板上观察到的失效模式（丢拍）。理由已写进模块头注释。
   本次**没有改动 luma_stats**，AE 统计行为与上一版逐字相同。
5. 注释对齐：ISP 域时钟 60 MHz → **103.52 MHz**（时钟迁移实验已回退，见顶层注释）。

## 3. 构建结果（2026-11-01 23:06）

| 项 | 值 | 上一版 |
|---|---|---|
| Setup WNS | **+0.180 ns** | +0.151 ns |
| Hold WNS | +0.020 ns | +0.020 ns |
| 违例端点 | 0 / 0 | 0 / 0 |
| 切片 | 12 582 / 21 216 = **59.30%** | 12 522（59.02%） |
| ERAM | 71 / 108 = 65.74% | 71 |
| DSP | 11 / 40 = 27.50% | 10 |
| 组合环告警 | **0 条** | 3 条 |

改动只碰了三处逻辑：**遥测字段换算、tready 连线、OSD 刷新触发**。
视频通路、模式切换、目标/动作检测、AE 控制律、按键拨码、串口命令解析**一行未动**。

## 4. 怎么重建

TD 命令行**不会**自己从 `.al` 生成 `.prj`，所以两种方式：

- **GUI**：双击 `td_project/camera_to_dsi_display.al` → 依次 Run Synthesis / Run Physical。
- **命令行**：进入 `Run` 目录，用 TD 自带的默认流程（Tcl 路径必须用花括号或正斜杠，
  否则 `\a` `\s` 会被 Tcl 当转义吃掉）：

```tcl
# 存成 Run 目录下的 _run_flow.tcl
source {F:/al/scripts/DefaultFlow.tcl}
```
```bat
cd /d td_project\camera_to_dsi_display_Runs\syn_1
F:\al\bin\td_commands_prompt.exe _run_flow.tcl
cd /d ..\phy_1
F:\al\bin\td_commands_prompt.exe _run_flow.tcl
```

每次构建后请核对 `phy_1/route.qor` 的 WNS 与 `route_flow.status` 的违例数 ——
余量只有 0.155 ns（周期的 1%），加任何模块都可能掉成负 slack。

## 5. 已知未修（不影响出图，但建议知道）

- 顶层仍有约 325 行 ChipWatcher 调试寄存器，其中 8 个源被 `assign 1'b0`，永远采不到 1。
- `user_source/hdl_source/data_96bit_to_128bit.v` **不参与编译**；真正的模块定义在
  `user_source/hdl_source/isp/data96_128/data96_128.v`（改前者无效且无提示）。
- SDC 里 `set_clock_groups` 的 `get_clocks` 在综合日志报 `USR-6001 No clocks matched`，
  异步时钟组是否真的生效需要再确认（当前"0 违例"是在更保守的条件下拿到的）。
- HDMI 像素时钟 75.002 MHz + 1650×750 → 60.6 Hz，CEA-861 的 720p60 是 74.25 MHz / 60.0 Hz。
