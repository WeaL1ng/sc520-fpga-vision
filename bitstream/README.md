# bitstream

按约定，位流不入库（体积大、可由源码重建）。需要时从这里取：

| 用途 | 位置 | MD5 |
|---|---|---|
| **最终交付位流** | 本机 `02_交付归档\最终提交包_47995\td_project\camera_to_dsi_display_Runs\phy_1\camera_to_dsi_display.bit` | `889A7E2088BD958FA114062FAB57FDC6` |
| GitHub Release | <https://github.com/WeaL1ng/sc520-fpga-vision/releases/tag/v3-20261101> | 见 Release 说明 |

- 所有 `camera_to_dsi_display.bit` 均为 **1 789 539 B**，大小不能证明版本，烧写前比 MD5；
- 重新构建：用 TD 6.2 打开 `../project/camera_to_dsi_display.al`，跑 `syn_1` → `phy_1` → bitgen；
- 构建结果核对：`route.qor` 的 WNS/TNS/违例、`*.area` 的 ERAM=71 / DSP=11。
