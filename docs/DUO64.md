# Milk-V Duo 64M（CV1800B）移植说明与硬件验证清单

本文记录 `-Dplatform=duo64` 的硬件依据、与 Duo 256M（SG2002）的差异、官方启动/USB 网络/串口标准、内存边界，以及**在真实板卡上首次启动时**建议检查的项目。与 Duo 256M 共用的大部分实现见 [ARCHITECTURE.md](ARCHITECTURE.md)、[DUO256.md](DUO256.md)，官方文档逐项对照见 [OFFICIAL_COMPLIANCE.md](OFFICIAL_COMPLIANCE.md)。

> **实机验证状态（2026-12-26/27）**：Milk-V Duo 64M（CV1800B）已实机验证以下路径：
> - 官方基础镜像卡替换 `boot.sd` 后，由 stock U-Boot 以 FIT `bootm` 启动内核（实测为 V1 配置路径；V2 双配置 FIT 结构通过 `dumpimage`/LZMA/DTB 校验，未单独实机测试）；
> - 内核/用户态运行、蓝色 LED 约 1 Hz 心跳、DWC2 USB 480 Mbps 枚举（`0525:a4a1`，`vela NCM`）、macOS 原生 NCM 驱动绑定、数据接口 `SET_INTERFACE` alt 1、EP1 链路通知、DHCP 自动获取地址（macOS 获得 `192.168.42.101`）、SSH `root@192.168.42.1` 登录与命令执行；
> - 实机过程中定位并修复了 T-Head 叶子 PTE 属性位未屏蔽导致的首次 `exec` 崩溃、`SET_INTERFACE` 标准请求号错误（应为 `0x0B`）导致 macOS 永不切换 alt 1、`iMACAddress` 与板端 MAC 相同、NCM 通知时序以及 pty 输出缺少 `\r` 导致的换行错位；
> - **v1.1.0 持久化整卡镜像**（`vela-duo64-v1.1.0.img.zip`）：实机验证 SDHCI 持久根盘挂载为 `sd0`（786432 块/4096 inode）、首启只读不写卡、写文件后断电重启持久化、删除空间回收、`usertests writebig` 600 块双级间接无泄漏，以及 `vela-httpd` `/health`、`/api/status`（`kind: sd0`）。
>
> **尚未在实机逐项覆盖**：串口控制台、RNDIS 模式、Linux/Windows 主机、V2 官方基础卡、PTY 行编辑/rekey/SFTP/legacy SCP/端口转发、`vela-top`/`vela-ed` 交互；**Duo 256M 尚未实机验证**。烧录和首次连接步骤见 [FLASHING.md](FLASHING.md)。

## 1. 硬件概况与平台差异

| 项目 | Milk-V Duo 64M（本平台 `duo64`） | 对比：Duo 256M（`duo256`） |
|---|---|---|
| SoC | CVITEK CV1800B | Sophgo SG2002 |
| RISC-V 核 | T-Head C906 @1GHz（RV64IMAFDC，Sv39）；另一颗 C906L @700MHz 运行 vendor RTOS，Linux/本系统只使用主核（hart 0） | C906 @1GHz + Cortex-A53；本系统只使用 C906 |
| DRAM | 64 MiB SIP @ `0x80000000` | 256 MiB SIP @ `0x80000000` |
| 官方 DTB memory | `0x80000000..0x83f40000`（`0x3f40000` = 63.25 MiB）；顶部 `0x83f40000..0x84000000` 的 `0xc0000` 为 C906L FreeRTOS `fast_image` 保留区 | `0x80000000..0x8fe00000`（254 MiB）；顶部 `0x8fe00000..0x90000000`（2 MiB）为 RTOS `fast_image` 保留区 |
| 本内核 `phy_stop` | **`0x83f40000`**（不触碰 FreeRTOS 保留区与顶部） | **`0x8fe00000`**（官方 DTB 的 254 MiB 边界，保留顶部 2 MiB） |
| 本内核内存布局 | 低区 `0x80000000` 起为 OpenSBI/FSBL 保留（SDK memmap 预留 512 KiB；官方 DTB `memreserve` V1 为 512 KiB、V2 为 256 KiB）；内核 link `0x80200000`，`end=0x80b30340`；页分配器初始 13,327 页（约 52.06 MiB；v1.0.0 为 13,457 页） | 内核 `0x80200000` 起，`end=0x80b30338`，初始 62,159 页（约 242.81 MiB；v1.0.0 为 62,289 页）；`0x8fe00000..0x90000000` 不触碰 |
| UART0 | `0x04140000`，IRQ 44，DW-APB UART（32 位寄存器、步长 4，`reg-shift=2`） | 同左 |
| CLINT / timebase | `0x74000000`，25 MHz（S-mode 通过 SBI TIME） | 同左 |
| PLIC | `0x70000000`（T-Head 变体，本内核轮询，不使用） | 同左 |
| DWC2 USB OTG | `0x04340000`，IRQ 30，DWC_otg 4.20a 设备模式 | 同左 |
| USB2 PHY / 时钟 / 复位 | top syscon `0x03000000+0x48`；`CLK_EN_1` bit28–31、`CLK_EN_2` bit0、`CLK_BYP_0` bit17/18 **清 0**（FPLL 1500MHz/12=125MHz、/125=12MHz；置 1 为 25MHz 旁路）；`RST_USB=11`、`RST_COMBO_PHY0=58` 为 active-low（写 0 断言、写 1 释放） | 同左（CV1800B 与 SG2002 共用 `cv180x.dtsi` / `phy-cv1800-usb2.c` / `clk-cv1800.c` / `reset-simple.c`） |
| 启动切换 | 无 ARM 核，不涉及 pin 35 的 RISC-V/ARM 切换；始终由 RISC-V C906 启动 | pin 35 Boot-Switch 短接 GND 可切到 Cortex-A53 |
| 根文件系统 | 默认内嵌 `fs.img`（4 MiB RAM 盘，掉电丢失）；可选 SDHCI PIO 探测 p2 上的 768 MiB Vela 持久 FS（需显式生成镜像，失败/官方 ext4 回退 RAM 盘，**Duo 64M 实机已验证**） | 同左；Duo 256M 的 SDHCI pinmux 使用 CV181x 偏移 |

引脚/串口：pin 16 = UART0 TX（接 USB-TTL 白线/RX）、pin 17 = UART0 RX（绿线/TX）、pin 18 = GND（黑线），3.3V TTL，115200 8N1，无流控；USB-C 不提供串口。CV1800B 与 SG2002 的 UART 都是 32 位步长 4 的 DW-APB UART；本内核在 Duo 上**不重写波特率分频**（FSBL/U-Boot 已配置 115200，错误的输入时钟假设会导致控制台失联）。

## 2. 官方启动标准与我们的产物

### 2.1 官方镜像与启动链

官方文档推荐 Duo 64M 使用 **V1 SDK** 镜像（最新如 `milkv-duo-sd-v1.1.4.img`，下载自 `milkv-duo/duo-buildroot-sdk` releases）；V2 SDK 也提供 `milkv-duo-musl-riscv64-sd_v2.0.1.img`（`milkv-duo/duo-buildroot-sdk-v2`）。两者与 Duo 256M 的分区布局相同：

- microSD 卡容量 **> 1 GB**；
- p1：FAT32 启动分区 128 MiB（bootable），含 `fip.bin`（FSBL + OpenSBI + U-Boot）与 `boot.sd`（FIT：内核 + DTB）；
- p2：官方 ext4 rootfs（768 MiB，本系统默认不使用且不改写）。若用 `tools/make_persistent_sd.py --base <官方镜像> --out <新镜像>` 主动把 p2 替换为合法 Vela FS，内核会通过 SDHCI 将其作为持久根盘；该路径已在 Duo 64M 实机验证（首启只读、写删与断电重启持久化、`usertests writebig` 回收）；官方 ext4/损坏/旧布局会校验失败并回退 RAM 盘。详见 [PERSISTENT_SD.md](PERSISTENT_SD.md)。

启动链：BootROM → `fip.bin` 中 FSBL → OpenSBI（位于 `0x80000000`，保留低 512 KiB）→ U-Boot → 从 p1 FAT 加载 `boot.sd` → `bootm` 解析 FIT，把内核加载到 `0x80200000`（V1/V2 stock U-Boot 的启动脚本命令名以固件为准）。

两款 stock U-Boot 对 Duo 64M 使用的 FIT 配置名不同（已从官方镜像提取核对）：

| 官方 SDK | 官方 `boot.sd` 配置名 | 我们 FIT 中的节点 | 对应 DTB |
|---|---|---|---|
| V1（V1.1.4；推荐用于 64M） | `config-cv1800b_milkv_duo_sd` | 默认配置（`fdt-1`） | `tools/duo64-v1.dtb`（从 V1.1.4 `boot.sd` 提取） |
| V2（V2.0.1） | `config-cv1800b_milkv_duo_musl_riscv64_sd` | 第二配置（`fdt-2`） | `tools/duo64-v2.dtb`（从 V2.0.1 `boot.sd` 提取） |

我们的 `zig-out/duo64/boot.sd` **同时包含两个配置与各自 DTB**（共用同一个 `kernel-1`），默认配置为 V1 名称；这样同一个 `boot.sd` 可被 V1 或 V2 stock U-Boot 加载（无论 U-Boot 使用 FIT 默认配置还是按自己的板名配置名请求）。内核自身忽略 U-Boot 传入的 FDT 内容，DTB 仅用于满足 `bootm`。

```
BootROM -> FSBL -> OpenSBI (0x80000000, 512 KiB) -> U-Boot (reloc near top below fast_image)
   -> sdboot/load boot.sd -> bootm
        FIT config-cv1800b_milkv_duo_sd        (V1, fdt-1)
        or config-cv1800b_milkv_duo_musl_riscv64_sd (V2, fdt-2)
             -> kernel-1 LZMA decompress to 0x80200000
             -> Image header jal +64 -> _entry 0x80200040 -> startS()
```

### 2.2 构建产物（`zig build duo-image -Dplatform=duo64 -Doptimize=ReleaseSafe`）

- **`zig-out/duo64/boot.sd`（官方启动流程使用，368,416 字节，约 360 KiB）**：FIT 镜像，包含：
  - `kernel-1`：**LZMA** 压缩的 `Image`（type `kernel`、arch `riscv`、os `linux`、load/entry `0x80200000`、crc32 哈希）；官方 V1.1.4 U-Boot defconfig 为 `CONFIG_LZMA=y` 且 `# CONFIG_GZIP is not set`，V2 也有 LZMA，因此必须用 LZMA（与官方 `boot.sd` 的 `LZMA_Alone` 头 `5d 00 00 00 04 ff..` 一致，不能改成 gzip）；
  - `fdt-1`：`tools/duo64-v1.dtb`（flat_dt、sha256）；
  - `fdt-2`：`tools/duo64-v2.dtb`（flat_dt、sha256）；
  - `configurations/default = "config-cv1800b_milkv_duo_sd"`，另有 `config-cv1800b_milkv_duo_musl_riscv64_sd`。
  - 已用 U-Boot `dumpimage -l` 验证两个配置均能被解析；解压 `kernel-1` 的 LZMA 数据与本地 `Image`、解包 `fdt-1/2` 与 `tools/duo64-v1.dtb`/`duo64-v2.dtb` 逐字节一致。
- **`zig-out/duo64/boot-ncm.sd` / `boot-rndis.sd`**：按 `-Dduo-usb-net` 命名的同一 FIT 副本，便于同时保留两种 USB 网络模式。
- **`zig-out/duo64/Image`**：RISC-V Linux 风格平铺镜像：64 字节头位于 `0x80200000`，`code0 = 0x0400006f (jal x0,+64)`，`text_offset=0x200000`，`image_size=9634624`（约 9.19 MiB），覆盖所有段与补零 BSS，magic `"RISCV\0\0\0"` + `"RSC\x05"`，入口 `0x80200040`（含 4 MiB 根文件系统与 `sshd`/`scp`/`vela-top`/`vela-ed` 等用户程序）。
- **`zig-out/duo64/boot.scr`**：legacy U-Boot 脚本（`booti`）；**Duo 64M stock V1.1.4 U-Boot 禁用了 `CONFIG_CMD_BOOTI`、`CONFIG_LEGACY_IMAGE_FORMAT` 与 `CONFIG_CMD_SOURCE`**，因此该文件与 `Image` 不能用于 V1 stock U-Boot 的备用启动，仅适用于其他/自定义 U-Boot 或调试。
- **`zig-out/duo64/kernel.elf`**：同一内核 ELF（入口 `0x80200040`），用于 `bootelf` / GDB 调试。
- 链接基址仍为 `0x80200000`（`_entry=0x80200040`）。不能改成非页对齐基址：Zig 0.17-dev 的 LLD 在非页对齐 + `ReleaseSafe` + `--gc-sections` 下会丢失大 `.rodata`（ramdisk 被静默丢弃，内核缩到 ~1.4 MB 且根文件系统失效）。

### 2.3 官方流程烧录/启动步骤

1. 用官方 **Duo 64M RISC-V 镜像**（推荐 `milkv-duo-sd-v1.1.4.img`，或 V2 `milkv-duo-musl-riscv64-sd_v2.0.1.img`）烧录 microSD（> 1 GB）。CV1800B 无 ARM 核，不涉及 pin 35 的 RISC-V/ARM 启动切换。v1.1.0 Release 可直接使用整卡镜像 `vela-duo64-v1.1.0.img.zip`（持久化 p2，推荐）或 `vela-duo64-v1.1.0-ramdisk.img.zip`（保留官方 ext4 p2，回退 RAM），或下载 `vela-duo64-v1.1.0-boot.sd` 替换卡上 p1 的 `boot.sd`；步骤和校验见 [FLASHING.md](FLASHING.md)。整卡镜像使用已验证可启动的 `fip.bin`（SHA-256 `00efa063...`），与官方 V1.1.4 原版 `fip.bin` 不同。
2. 挂载 SD 卡 p1 FAT 分区，备份原有 `fip.bin` 与 `boot.sd`。
3. 用 `zig-out/duo64/boot.sd` 覆盖 p1 上的 `boot.sd`（**保留 `fip.bin` 与 p2 rootfs 不变**）。若使用 RNDIS 构建，将 `boot-rndis.sd` 重命名为 `boot.sd` 覆盖。
4. 插卡上电（USB-C 供电/数据；可选串口按上文接线）。stock U-Boot 应输出 `Using 'config-cv1800b_milkv_duo_sd'`（V1）或 V2 配置，并出现内核日志 `DWC2 NCM gadget initialized ...`、`sshd: listening on port 22 (user root, password auth)`、`init: starting sh`。官方 ext4 p2 不会被挂载：SDHCI 探测记录 `using RAM disk`（或启动日志里出现 `no compatible Vela filesystem`）；若事先写入合法持久 Vela FS 则会看到 `SDHCI: persistent Vela root on p2` 且 `df` 显示 `sd0`（当前测试卡已实机验证为此状态）。
5. 主机连接 USB-C 后按第 4 节获取 `192.168.42.x` 地址并 `ssh root@192.168.42.1`（密码 `milkv`）。

若自动启动异常，可在 U-Boot 串口命令行手动加载同一 FIT（`uImage_addr = 0x81400000` 来自官方 `cvi_board_memmap.h`；不要加载到内核目标地址 `0x80200000`）：

```text
mmc dev 0
fatload mmc 0:1 0x81400000 boot.sd
bootm 0x81400000#config-cv1800b_milkv_duo_sd            # V1 SDK
bootm 0x81400000#config-cv1800b_milkv_duo_musl_riscv64_sd  # V2 SDK
```

用 `mmc list` / `part list mmc 0` 确认设备与分区号。V1 stock U-Boot 没有 `booti`/legacy script（`CONFIG_CMD_BOOTI`、`CONFIG_LEGACY_IMAGE_FORMAT`、`CONFIG_CMD_SOURCE` 均未启用），无法用 `Image`/`boot.scr` 手动 `booti`；只能走 FIT `bootm`。

## 3. 内存边界（关键，避免破坏协处理器 RTOS）

CV1800B 的官方 DTB 与 SDK `memmap.py` 表明：

- DDR 物理范围为 `0x80000000..0x84000000`（64 MiB）；
- 低区 `0x80000000` 起由 OpenSBI/ATF/FSBL 使用（SDK memmap 以 512 KiB 预留；官方 DTB `memreserve` V1 为 512 KiB、V2 为 256 KiB；内核从 `0x80200000` 开始链接，不会覆盖）；
- kernel 可使用的内存节点为 `0x80000000..0x83f40000`（63.25 MiB）；
- 顶部 `0x83f40000..0x84000000`（`0xc0000`）是第二颗 C906L 的 FreeRTOS `fast_image` 区域，本系统**不得触碰**。

`kernel/platform.zig` 因此为 `duo64` 设置 `phy_stop = 0x83f40000`。启动日志会显示：

```text
[INFO ] kmem    | Claiming memory from 0x80b2f000 to 0x83f40000
[INFO ] kmem    | 13327 pages claimed
```

不要为了"多用 768 KiB"把 `phy_stop` 改成 `0x84000000`，否则页分配器可能覆盖协处理器 RTOS 区域并破坏系统稳定性。内核自身（`end=0x80b30340`，页对齐后从 `0x80b31000` 起分配）到 `phy_stop` 之间约有 52.06 MiB 空闲物理内存，足够 xv6 的进程、页表、socket 缓冲与 4 MiB ramfs（以 `free` 输出为准，进程运行后会减少）。

## 4. 串口控制台

- pin 16 = UART0 TX（接 USB-TTL 的 RX，白线）、pin 17 = UART0 RX（接 TX，绿线）、pin 18 = GND（黑线），3.3V TTL，115200 8N1，无流控。
- 上电预期输出：FSBL/OpenSBI/U-Boot 日志 → 内核 `[INFO ]` 日志（`kmem`, `vm`, `trap`, `ramdisk`, `net`, `DWC2 ... gadget initialized`）→ `sshd: listening on port 22 (user root, password auth)` → `init: starting sh`，提示符 `root@vela:/# `。
- 若内核无串口输出：先确认 U-Boot 能正常 `fatload` 到 `boot.sd` 且 `bootm` 找到 `config-cv1800b_milkv_duo_sd`（V1）或 V2 配置（`md.b 0x81400000 0x40` 应看到 FIT/FDT magic `d0 0d fe ed`）；再按 [DUO256.md](DUO256.md) 第 3 节检查 UART0 时钟/引脚复用（本内核不重写分频）。

## 5. USB 网络（默认 CDC-NCM + DHCP，可选 RNDIS）

Duo 64M 与 Duo 256M 的 USB 硬件寄存器布局一致：

- DWC2：`0x04340000`（DWC_otg 4.20a，设备模式，FIFO/slave 轮询）；
- USB2 PHY：top syscon `0x03000000 + 0x48`（bit1 VBUS_POWER 清 0，bit6 ID_OVERWRITE_EN、bit7 ID_OVERWRITE_MODE=device 置 1）；
- 时钟：`CLK_EN_1 (0x03002004)` bit28 AXI4_USB / bit29 APB_USB / bit30 USB_125M / bit31 USB_33K；`CLK_EN_2 (0x03002008)` bit0 USB_12M；`CLK_BYP_0 (0x03002030)` bit17/18 是旁路选择：**写 0** 选 FPLL 分频路径（FSBL `sys_switch_all_to_pll()` 将 BYPASS 寄存器清 0；FPLL 1500MHz /12 = 125MHz、/125 = 12MHz），写 1 会旁路到 25MHz 晶振导致 PHY 缺时钟；
- 复位：`RST_USB = 11`（bank0 bit11）、`RST_COMBO_PHY0 = 58`（bank1 bit26）。Linux `reset-simple.c` 对 `sophgo,cv1800b-reset` 使用 `reset_simple_active_low`，因此**写 0 断言、写 1 释放**（vendor `reset_c906l()` 也是先清 0 再置 1）；初始化时先清 0 断言约 1ms，再置 1 释放；
- DWC2 初始化补全：脉冲 `DCTL.PWRONPRGDONE`（置 1 约 10us 后清 0）；`DCTL.SFTDISCON` 保持到全局 NAK 清除后再延时 ≥3ms 才释放；EP2 激活/切换 alt 时用 `SETD0PID` 重置数据 toggle；bulk IN 数据长度为 `bulk_mps` 整数倍时追加 ZLP；NCM 通知端点（EP1 0x81，MPS 16，bInterval 高速 9 / 全速 32）从 `SET_CONFIGURATION` 起就发送 `USB_CDC_NOTIFY_SPEED_CHANGE` 与 `USB_CDC_NOTIFY_NETWORK_CONNECTION`（wValue=1）并在主机仍处于 alt 0 时周期性重发，主机切到数据接口 alt 1 后再发送一对通知——这样既覆盖 Linux `cdc_ncm` 的 `FLAG_LINK_INTR` 载波需求，也覆盖 macOS 等待链路通知才选择 alt 1 的行为。
- NCM 描述符/身份：设备 `bDeviceClass=0xEF/0x02/0x01`，`idVendor=0x0525`；NCM `idProduct=0xA4A1`，RNDIS `idProduct=0xA4A2`；`bmNetworkCapabilities=0x01`（`ETH_FILTER`，不支持 CRC 模式）；Ethernet 功能描述符 `iMACAddress` 字符串为主机侧地址 `02524E445302`，板端协议栈地址为 `02524E445301`（两者不可相同）。标准 `SET_INTERFACE` 使用 `bRequest=0x0B` 处理，`GET_INTERFACE` 使用 `0x0A`。

依据：主线 Linux `cv180x.dtsi`（CV1800B/SG2000 共用）、`phy-cv1800-usb2.c`、`clk-cv1800.c`、`reset-simple.c`、`include/dt-bindings/{clock,reset}/sophgo,cv1800.h`；官方 V1/V2 DTB 中 `usb@04340000` 互相兼容。固件/驱动版本差异：vendor DTB 的 `usb` 节点额外列出 `0x03006000`（长度 `0x58`）寄存器区，vendor U-Boot 在 `usb_utmi_rst` 标志置位时才会访问 `0x03006014`；主线 Linux 驱动与我们的驱动目前只使用 `syscon+0x48`、时钟门控与复位，不访问该区。若实机枚举失败，可把检查 `0x03006014`（UTMI reset 相关）作为排查项（未验证，勿盲写）。

网络协议与 Duo 256M 完全相同：

- 默认 CDC-NCM（官方 V1.1.2+ / V1.1.4 / V2.0.1 标准），USB 描述符按 Linux `f_ncm`，NTB16 无 CRC；`-Dduo-usb-net=rndis` 可构建 RNDIS；
- 板端固定 IP `192.168.42.1/24`，内核 UDP 67 DHCP 服务器分配 `192.168.42.2–.242`（按 MAC 确定性哈希、租期 1 h、不下发 router/DNS）；
- 主机：USB-C 连接后应枚举为 CDC-NCM 设备（Linux `cdc_ncm`/`cdc_ether`、macOS 原生、Windows 10+ 原生；旧 Windows 按官方文档装 NCM 驱动；RNDIS 由 `rndis_host`/Windows RNDIS 驱动绑定）；自动获取地址后：

```bash
ping 192.168.42.1
ssh root@192.168.42.1      # root / milkv
```

若主机未自动获取地址，可手动设置主机 USB 网卡为 `192.168.42.100/24`（无网关）再连接。

## 6. 实机验证结果与回归清单

### 6.1 已实机验证（2026-12-26，Milk-V Duo 64M + macOS 26.4 主机）

- [x] 官方基础镜像卡替换 `boot.sd` 后，stock U-Boot FIT 启动（V1 配置路径），内核与用户态运行；蓝灯约 1 Hz 心跳。
- [x] DWC2 USB 高速（480 Mbps）枚举：`vela NCM`，`idVendor=0x0525`、`idProduct=0xA4A1`、`bConfigurationValue=1`、`bDeviceClass=0xEF/0x02/0x01`。
- [x] macOS `AppleUSBNCMControl` / `AppleUSBNCMData` 绑定；标准 `SET_INTERFACE(1,1)` 成功（历史 bug 已修复）；`IOUSBHostInterface@1` 处于 `bAlternateSetting=1, bNumEndpoints=2`；`IOLinkStatus=3` 且 `status: active`。
- [x] EP1 `SPEED_CHANGE` + `NETWORK_CONNECTION(wValue=1)` 通知，`CDC-NCM` DHCP 服务器自动分配 `192.168.42.x`（实测 macOS 获得 `192.168.42.101`）；主机与板端 MAC 分离（主机 `02:52:4e:44:53:02`，板端 `02:52:4e:44:53:01`）。
- [x] `ssh root@192.168.42.1`（密码 `milkv`）登录并执行 shell 命令；pty 输出 CRLF 修复由 `user/sshlib.zig` 单测与 QEMU 端到端测试覆盖（v1.0.0 实机镜像包含该构建）。
- [x] 过程中修复并回归：T-Head 叶子 PTE 属性位屏蔽（`paFromPte`/`pteFromPa`）解决首次用户态 `exec` 时物理页地址带高位导致的 panic；`SET_INTERFACE` 使用 `bRequest 0x0B` 解决 macOS 数据接口长期停留在 alt 0；`wMaxSegmentSize=1514`；可选 NCM 请求（multicast/network address）不再 STALL。

### 6.2 尚未实机验证 / 建议继续检查

1. **官方 V2.0.1 基础卡**：`boot.sd` 内含 V2 配置 `config-cv1800b_milkv_duo_musl_riscv64_sd` 与 `tools/duo64-v2.dtb`，已通过 FIT/DTB/LZMA 校验，但未在 V2 官方卡的实机上单独启动验证。
2. **UART0 控制台**：pin16/17/18 115200 8N1；本次未接串口验证。
3. **RNDIS（可选）**：`-Dduo-usb-net=rndis` 构建产物已编译和单测，未做主机实机枚举与数据链路测试。
4. **Linux/Windows 主机**：本次只验证 macOS 原生 NCM；Linux `cdc_ncm`/Windows 10+ 内置 NCM 未在本次实机覆盖。
5. **内存边界观测**：v1.0.0 实机 `kmem` 日志显示 `to 0x83f40000`、默认 NCM 为 `13495 pages claimed`（RNDIS 为 `13494`）；上电运行正常，但未接串口读取日志/未单独验证对 C906L RTOS 的影响。v1.1.0 构建因文件系统缓存/日志、SDHCI 与预置设备节点略增，实机 `free` 显示总页数 `13327`（约 52.06 MiB）。
6. **USB 热插拔/重枚举**：插入后枚举正常；反复拔插下的 `USBRST` 状态复位仍需更多回归。
7. **RNDIS/其他接口**：若发现异常，按 [DUO256.md](DUO256.md) 第 6 节用 `-Dlog-level=debug` 增加日志，并在 Issue 中附主机系统、USB 描述符与抓包信息。
8. **SDHCI 持久化 p2（已实机验证，2026-12-27）**：在 Duo 64M + 31.3 GB SD 卡上验证 `SDHCI: persistent Vela root on p2`、`df` 显示 `sd0`（786432 块/4096 inode）、首次只读启动不写卡、写入 `/persist*.txt` 后拔插电源仍存在、删除后空间回收，以及 `usertests writebig` 600 块双级间接文件读写/删除无块泄漏。实机调试中发现并修复了 `probePartition2` 误将 32 字节超级块跨两个扇区拼接的 bug（正确位置为 `p2+2` 扇区开头）。Duo 256M 与真实串口日志仍待验证。
9. **文件系统 v2**：QEMU 已覆盖 68B `dinode`/15 IPB、双级间接、128 块日志、事务串行化与 768 MiB 镜像生成；Duo 64M 实机已验证 SD 卡上的首个写事务、文件写删、断电持久化与大文件回收。

## 7. 调试与 QEMU 替代验证

- `PLATFORM=qemu-ramdisk tools/test-qemu.sh`：覆盖 S-mode/OpenSBI/SBI 定时器/轮询控制台/内嵌 ramdisk/virtio-net/SSH/DHCP 单元路径（与 Duo 共享软件路径，但不覆盖 DWC2/CV1800B 硬件）。
- `zig test kernel/net/ncm.zig`、`rndis.zig`、`dhcp.zig`、`kernel/fs/sdprobe.zig`：协议与 SD 文件系统探测单元测试。
- `zig build duo-image -Dplatform=duo64 -Doptimize=ReleaseSafe` 后检查（`--compression lzma` 为默认；若 FIT 内出现 `gzip`，V1 U-Boot 会因 `CONFIG_GZIP` 未启用而失败）：
  - `readelf -h zig-out/duo64/kernel.elf` 入口 `0x80200040`；
  - `llvm-nm -n zig-out/duo64/kernel.elf | grep -E ' (end|etext)$'`：`end=0x80b30340`、`etext=0x80220000`，应远低于 `0x83f40000`；
  - `dumpimage -l zig-out/duo64/boot.sd` 应显示默认配置 `config-cv1800b_milkv_duo_sd`、第二配置 `config-cv1800b_milkv_duo_musl_riscv64_sd`、`kernel-1`（Compression: lzma compressed）、`fdt-1`、`fdt-2`。
- 硬件日志：`-Dlog-level=debug` 打开 `net`/DHCP 调试日志；DWC2 可在 `kernel/driver/dwc2_rndis.zig` 临时加 `log.debug`。
- 若需调整板级参数：`kernel/platform.zig` 中 `phy_stop`、`duo_usb_net`、`net_ip/net_mask/net_mac`；USB PHY/时钟/复位集中在 `dwc2_rndis.zig` 的 `phyClockResetInit()`。

## 8. 已知限制

- 默认构建与 `-ramdisk` 镜像的根文件系统在 RAM 中，重启丢失；v1.1.0 Duo 64M 持久化整卡镜像预置 768 MiB SDHCI p2 根盘（4096 inode、单文件上限约 64 MiB，已在 Duo 64M 实机验证；Duo 256M 待验证）；持久化 p2 无加密/权限隔离/fsck，挂载期间拔卡/介质错误会 panic；官方 ext4 p2 在 `-ramdisk` 与 Duo 256M 镜像中保留但不挂载、不改写。
- 仅使用主 C906 核与 UART0/DWC2/SDHCI；不管理/不启动第二颗 C906L、8051、TPU、摄像头、网口 PHY 等外设。第二颗 C906L 只保留而不占用。
- 64M 机型内存较小：内嵌 4 MiB ramfs（.bss 可写副本）+ 内核约 9.2 MiB 镜像，页分配器初始约 52.06 MiB；不适合运行大量进程/大文件缓存。SDHCI 持久化时数据在卡上，但文件系统缓存仍占少量 RAM（160 个 1 KiB 缓冲）。
- 已实机验证启动、LED 心跳、DWC2 CDC-NCM 枚举、NCM 控制/通知、DHCP、SSH 登录（macOS 主机）及 SDHCI p2 持久根盘（首启只读、写删、断电持久化、`usertests writebig` 回收）；串口 UART0、RNDIS、Linux/Windows 主机、V2 官方基础卡与 Duo 256M 尚未实机验证，首次使用请按第 6 节检查。
- SSH 安全边界（固定演示主机密钥、公开默认密码 `milkv`、无硬件熵源、6-worker 有界并发池与无握手超时等）见 [SECURITY.md](../SECURITY.md)，本系统仅用于教学/实验与可信网络调试；不要暴露到不可信网络。
