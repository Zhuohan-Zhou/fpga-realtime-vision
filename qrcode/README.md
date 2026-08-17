# qrcode/ — 多 QR 码查找 + 矫正放大（FPGA，EP4CE10 / AX4010）

分支：`qr-code`（独立 worktree：`C:\Users\zhuoh\.codex\worktrees\qr-code`）。
本工作区在复杂场景中查找画面里**所有** QR 码（最多 4 个），
对每个码做透视矫正 + 放大，输出到 LCD 上可被手机/扫码器直接扫描。纯 RTL，无 ARM/软核。

算法与算力论证见 [docs/DESIGN.md](docs/DESIGN.md)。

## 当前状态（2026-08-17）

- **算法已在 Python 参考模型上全链路验证**：4 个合成场景（正码×3、旋转 20°/35°、透视、
  干扰环/棋盘格诱饵）共 9 个码 → **9/9 检出、9/9 矫正后 zxing 解码成功、0 伪阳性**。
- **RTL 已完成首次工程化重构并通过 Quartus 全流程**：Analysis & Synthesis、Fitter、
  Assembler、Timing Analyzer 均为 0 error，已经生成 `output_files/CameraCapture.sof`。
- 实测资源：**9550 / 10320 LE（93%）**、310272 / 423936 memory bits（73%）、
  36 / 46 个 9-bit multiplier elements（78%）。慢速 85°C 模型 setup slack 为 **83.0 ns**。
- Questa 已对 Finder 单元、Tracker 单元和完整 pipeline 三个测试台完成编译检查（0 error / 0 warning）；
  本机尚未配置 Questa 仿真许可证，因此行为仿真仍需在有许可证的环境执行。
- **尚未烧录验证 LCD 和手机扫码效果，也尚未接入摄像头实时流**。

## 目录结构

```
qrcode/
  docs/DESIGN.md          算法设计 + EP4CE10 算力成本分析（超低算力方案论证）
  rtl/
    qr_frame_store.v      1-bit 二值帧存，双缓冲（32 M9K），任意像素 1 拍可读
    qr_finder_detect.v    流式 1:1:3:1:1 Finder 检测（每像素，无帧存）
    qr_finder_track.v     跨行候选跟踪（垂直一致性，纯寄存器）
    qr_verify_group.v     帧后 FSM：合并→垂直复核+中心精化→三点分组→静区校验→方向判定
    qr_rectify.v          增量定点双线性矫正 + 2x2 多数采样（无逐像素除法）
    qr_pattern_gen.v      demo 图案发生器（2 正码 + 1 个 20° 旋转码，不依赖摄像头）
    qr_demo_rom.vh        图案 ROM（脚本生成，勿手改）
    qr_detect_top.v       顶层（LCD 渲染三模式 + 按键 + LED）
  scripts/                Python 参考模型、场景生成、评估、ROM 生成
  testbench/              仿真测试台（项目惯例，供后续 iverilog/Questa 使用）
  ref/                    合成场景与参考检测结果
```

## 流水线（每帧）

```
图案/摄像头像素流
  → 1-bit 二值化
  → ① 流式 run-length 1:1:3:1:1 检测（每像素，旋转/透视不变性）
  → ② 跨行候选跟踪（≥4 行命中，span ≤ 4w）
  → ③ 帧后 FSM：合并 → 垂直 1:1:3:1:1 复核（中心精化）→ 等腰直角三点分组
      → 平行四边形补第四角 → BR 静区校验 → timing 定向（防镜像）
  → ④ 增量定点双线性矫正（128×128/码，2x2 多数采样）
  → 3 个 rect 缓冲（6 M9K）→ LCD 渲染
```

## 算力成本（Quartus 25.1 实测）

| 项 | 数值 |
|---|---|
| LE | 9550 / 10320（93%） |
| memory bits | 310272 / 423936（73%） |
| 9-bit multiplier elements | 36 / 46（78%） |
| 峰值 | 检测端每像素 ~1.5 拍（加/比较/移位），无除法、无乘法 |

## 你要做的（Quartus 编译/烧录/验证）

### 1. 切换顶层

编辑 `CameraCapture.qsf`，把：

```
set_global_assignment -name TOP_LEVEL_ENTITY camera_display_top
```

改成：

```
set_global_assignment -name TOP_LEVEL_ENTITY qr_detect_top
```

新文件已经加进 qsf（`qrcode/rtl/` 下 7 个 .v），无需再手动添加。

### 2. 编译

Quartus Prime 25.1 Lite → 打开 CameraCapture.qpf → Processing → Start Compilation。
当前分支已通过一次完整编译；复编后应与上面的实测资源接近。

### 自动检查

Python 参考模型依赖：

```powershell
python -m pip install -r qrcode/requirements.txt
python qrcode/scripts/gen_test_scenes.py --out-dir <临时目录>
python qrcode/scripts/eval_ref.py --ref-dir <临时目录> --require-decode
```

`eval_ref.py` 现在会在漏检、方向错误、quad 数量不匹配或解码失败时返回非零退出码，
适合放进 CI。RTL 测试台位于 `qrcode/testbench/`，包括 Finder、串行 Tracker 和完整 pipeline。

### 3. 烧录 + 观察

- 烧录 `output_files/CameraCapture.sof`。
- 上电后 LCD 应显示：浅灰背景 + 3 个二维码（左上大码、右上小码、右下旋转码）
  各自带**绿色边框**和 3 个**绿色 Finder 中心点**；4 个 LED 二进制显示检测到的码数（应 = 3）。
- **KEY1** 循环三种显示模式：
  - 模式 0：实时画面 + 绿框/绿点
  - 模式 1：下方 3 个 128×128 矫正放大窗口（每码一个，可直接用手机扫）
  - 模式 2：选中的码 2 倍放大（256×256，居中，每 ~2 秒自动轮换到下一个码）
- 手机对着 LCD 扫矫正窗口里的码，应能读出 `DEMO-0` / `DEMO-1` / `DEMO-2`。

### 4. 验证后切回摄像头主流程

把 TOP_LEVEL_ENTITY 改回 `camera_display_top` 即可；QR 模块不参与顶层例化，
不占资源。后续把 `qr_pattern_gen` 的像素流换成摄像头流水线（`disp_y`/`pixel_x/y`/
`lcd_de_w`/`lcd_frame_pulse` 信号都是现成的）就能做真实场景检测。

## 已知限制（V1，如实记录）

- 码过小（模块 <4px）或 45° 附近旋转 + 小码：检测可能漏（命中行数不足）。
- 强透视/斜切（非正方形投影）：中心估计噪声会超出分组容差。
- 固定阈值二值化（`THRESH` 默认 100）：光照剧烈变化需重新调参。
- 只消除镜像（转置），90° 旋转歧义交给解码器（QR 标准允许）。
- 4 个码以上：检测仍会找到（8 候选上限），但矫正窗口按 3 个轮转显示。

## 下一步（V2，可选）

- 摄像头接入（像素源替换）、自适应阈值、多行 EAN-13 复用（已有 ean13_decoder.v）。
- 参考模型与 RTL 的逐 bit 交叉验证（需要 iverilog，脚本已备好）。
