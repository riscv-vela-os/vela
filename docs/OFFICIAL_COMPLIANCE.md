# 对照 Milk-V Duo（64M / 256M）官方文档的合规性排查

排查日期：2026-12-24（Duo 64M 补充：2026-12-25；实机验证更新：2026-12-26/27；v1.1.0 发布更新：2026-12-27）。

> **实机验证更新（2026-12-26/27）**：Milk-V Duo 64M（CV1800B）已实机验证 FIT 启动、蓝灯心跳、macOS CDC-NCM 枚举（`0525:a4a1`）、NCM 控制/通知、DHCP、SSH 登录/exec、`vela-httpd` 基础端点与 **SDHCI p2 持久根盘**（读写、断电持久化、`usertests writebig` 回收）；Linux/Windows 主机、串口、RNDIS、PTY/行编辑、SSH rekey/SFTP/SCP/转发、`vela-top`/`vela-ed` 交互及 Milk-V Duo 256M（SG2002）尚未实机验证。发布镜像与烧录说明见 [FLASHING.md](FLASHING.md) 与 GitHub Releases。
>
> **v1.1.0 发布内容**：Duo 64M 持久化整卡镜像（p2 预置 Vela 768 MiB 持久 FS）与保留官方 ext4 p2 的 `-ramdisk` 镜像；Duo 256M 整卡镜像（基于官方 V2.0.1，保留官方 fip/p2）；SDHCI p2 持久根文件系统（`tools/make_persistent_sd.py`，挂载前校验 MBR/超级块/日志/位图/根 inode/根目录，失败回退 RAM 盘；**Duo 64M 已实机验证，Duo 256M 待验证**）；Duo 256M `phy_stop=0x8fe00000` 扩展到 254 MiB 边界（顶部 2 MiB `fast_image` 保留，待实机验证）；文件系统 v2（68B dinode、双级间接单文件约 64 MiB、128 块日志、串行化写事务，QEMU/Duo64 实机已覆盖）。详见 [PERSISTENT_SD.md](PERSISTENT_SD.md)。

依据以下官方资料：

- Milk-V 官方文档 Duo（CV1800B / 64M）：<https://milkv.io/docs/duo/getting-started/duo>、<https://milkv.io/docs/duo/getting-started/wiringx>、Overview <https://milkv.io/docs/duo/overview>
- Milk-V 官方文档 Duo 256M：<https://milkv.io/docs/duo/getting-started/duo256m>
- Milk-V 官方文档 Start Up（microSD 启动）：<https://milkv.io/docs/duo/getting-started/boot>
- Milk-V 官方文档 Setting Up（USB 网络、串口）：<https://milkv.io/docs/duo/getting-started/setup>
- Milk-V 官方文档 Resource Download（镜像说明、默认密码、登录方式）：<https://milkv.io/docs/duo/getting-started/download>
- `milkv-duo/duo-buildroot-sdk-v2` v2.0.1 官方镜像 `milkv-duo256m-musl-riscv64-sd_v2.0.1.img`、`milkv-duo-musl-riscv64-sd_v2.0.1.img`（Duo 64M V2）及其中 `boot.sd`；`milkv-duo/duo-buildroot-sdk` v1.1.4 官方镜像 `milkv-duo-sd-v1.1.4.img`（Duo 64M V1，官方推荐）及其中 `boot.sd`
- vendor U-Boot `u-boot-2021.10/include/configs/cv180x-asic.h`、defconfig（`cvitek_cv1800b_milkv_duo_sd_defconfig`、`cvitek_cv1800b_milkv_duo_musl_riscv64_sd_defconfig`、`cvitek_sg2002_milkv_duo256m_musl_riscv64_sd_defconfig`）：确认 V1 `CONFIG_LZMA=y`、`# CONFIG_GZIP is not set`、`# CONFIG_CMD_BOOTI is not set`、`# CONFIG_LEGACY_IMAGE_FORMAT is not set`、`# CONFIG_CMD_SOURCE is not set`、`CONFIG_SYS_BOOTM_LEN=(64<<20)`、`bootcmd=run sdboot`（`fatload mmc 0 ${uImage_addr} boot.sd; bootm ${uImage_addr}#config-${FDT_NO}`，`uImage_addr=0x81400000`）
- 主线 Linux `arch/riscv/boot/dts/sophgo/cv1800b.dtsi`、`cv180x.dtsi`、`cv180x-cpus.dtsi`、`sg2002.dtsi`、`drivers/usb/gadget/function/f_ncm.c`、`drivers/net/usb/cdc_ncm.c`、`drivers/phy/sophgo/phy-cv1800-usb2.c`、`drivers/clk/sophgo/clk-cv1800.c`、`drivers/reset/reset-simple.c`、`drivers/usb/dwc2/params.c`、`include/dt-bindings/reset/sophgo,cv1800.h`

## 1. 逐项对照

| 项目 | 官方标准 / 文档描述 | 本项目处理 | 状态 |
|---|---|---|---|
| 目标镜像/核心 | Duo 256M (SG2002) 使用 SDK v2 RISC-V 镜像（`milkv-duo256m-musl-riscv64-sd`），默认从 RISC-V 核（C906）启动；短接 pin 35 (Boot-Switch) 到 GND 会切到 ARM Cortex-A53，启动日志首字符 `C.` 表示 RISC-V、`B.` 表示 ARM | 仅支持 RISC-V C906 主核（hart 0）；要求 pin 35 保持断开（默认 RISC-V，日志以 `C.` 开头） | 符合（文档已注明） |
| 启动介质 | microSD 卡 > 1 GB；官方镜像分区：p1 FAT32 128 MB boot（可启动，含 `fip.bin`、`boot.sd`），p2 ext4 rootfs（可扩展） | Duo 256M 与 Duo 64M `-ramdisk` 整卡镜像以官方镜像为基础，不替换 `fip.bin` 和 rootfs（Duo 64M 使用已验证可启动的 `fip.bin` 变体），只替换 p1 FAT 中的 `boot.sd`；Duo 64M 默认持久化整卡镜像会把 p2 替换为 Vela 768 MiB 持久 FS（显式可选资产，MBR/p1 保持） | 符合 |
| 引导链 | BootROM → `fip.bin` 中的 FSBL → OpenSBI → U-Boot；U-Boot 默认 `bootcmd=run sdboot`，从 FAT 加载 `boot.sd` 到 `0x81400000`，执行 `bootm ${uImage_addr}#config-sg2002_milkv_duo256m_musl_riscv64_sd` | `zig build duo-image` 生成 `boot.sd` FIT 镜像：配置名 `config-sg2002_milkv_duo256m_musl_riscv64_sd`，kernel 类型 `kernel/riscv/linux`，**LZMA** 压缩（与官方镜像一致），`load/entry=0x80200000`，crc32 校验；FDT 类型 `flat_dt`，sha256 校验；默认配置名正确；`CONFIG_SYS_BOOTM_LEN=64 MiB` 足以容纳 8.95 MB 内核 | 已对齐（FIT 已用 U-Boot `dumpimage -l`、LZMA 解压与解包校验） |
| 内核镜像格式 | 官方 FIT 内为 Linux Image，load/entry 0x80200000 | 我们的 `Image` 在 0x80200000 放 64 字节 RISC-V Image 头（`code0 = jal x0,+64`、magic `RISCV\0\0\0` + `RSC\x05`、`text_offset=0x200000`、`image_size`），`_entry` 位于 0x80200040，BSS 以 0 补齐并包含在 `image_size` 内 | 符合 |
| device tree | U-Boot `bootm` 需要合法 FDT 并做 fixup | FIT 内置官方 v2.0.1 `boot.sd` 中提取的 Duo 256M DTB（`tools/duo256m.dtb`）；内核当前不解析 FDT，板级参数编译期确定 | 满足 U-Boot 要求（DTB 仅用于 bootm/FDT 传递） |
| 备用启动方式 | 串口中断 U-Boot 可手动 `fatload ... boot.sd; bootm ${uImage_addr}#config-...`（V1 Duo 64M 禁用 `booti`/legacy script） | 手动备用走同一 FIT：`fatload mmc 0:1 0x81400000 boot.sd; bootm 0x81400000#config-...`；另提供 `Image`/`boot.scr`/`kernel.elf` 仅供支持对应命令的其他/自定义 U-Boot 或调试 | 已对齐 |
| 串口控制台 | UART0 调试串口引脚：pin 16 TX（白线）、pin 17 RX（绿线）、pin 18 GND（黑线），3.3V TTL；115200 8N1，无流控；另有 pin 8/13/18/23/28/33/38 等 GND | 驱动 `0x04140000` Synopsys DesignWare APB UART（32 位寄存器、步长 4），保留 FSBL/U-Boot 的 115200 配置；文档已核对引脚定义 | 已对齐（硬件串口待实机验证） |
| 默认 USB 网络功能 | V1.1.2 起官方镜像默认 **CDC-NCM + DHCP**；RNDIS 仅用于 V1.1.2 之前的旧固件 | 默认 `-Dduo-usb-net=ncm`：CDC-NCM gadget（VID:PID `0525:a4a1`；IAD 02/0D/00、控制接口 02/0D/00、Header/Union/Ethernet/NCM 功能描述符、`bmNetworkCapabilities=0x01`、数据接口 altsetting 0/1、bulk MPS 512/64、16 字节中断通知端点 32ms（HS bInterval 9 / FS 32）、NTB16 无 CRC、NCM 类控制请求）；`SET_INTERFACE` 使用标准请求号 `0x0B`，配置后及 alt 0 期间周期发送 EP1 `SPEED_CHANGE` + `NETWORK_CONNECTION(wValue=1)`，alt 1 后再发送；iMACAddress 使用与板端不同的主机 MAC；bulk IN 整数倍 MPS 时补 ZLP；配置/切换 alt 时重置 D0PID。`-Dduo-usb-net=rndis` 可切换为 `0525:a4a2` RNDIS gadget。USB PHY 时钟先清 `CLK_BYP_0` bit17/18（FPLL 分频 125/12MHz）、复位按 active-low 先清后置、补 `PWRONPRGDONE` 与 3ms 软断开 | 已对齐；Duo 64M + macOS 已实机验证，Duo 256M/RNDIS/其他主机待实机验证 |
| USB 网卡 IP / DHCP | 官方 `usb-ncm.sh`/`usb-rndis.sh`：`ifconfig usb0 192.168.42.1`；dnsmasq 配置 `interface=usb0`、`dhcp-range=192.168.42.2,192.168.42.242,1h`、`dhcp-option=3`、`dhcp-option=6`（不下发路由器/DNS）；主机自动获得 192.168.42.x，`ssh root@192.168.42.1` | 板端 IP 改为 `192.168.42.1/24`；内核内置 DHCP 服务器（UDP 67/68）：DISCOVER→OFFER、REQUEST→ACK/NAK、INFORM→ACK；地址池 `.2–.242`，租期 3600 s，续租 1800 s，广播地址 192.168.42.255，不下发 option 3/6；主机免手工配置 IP | 已对齐（DHCP 协议有单元测试；QEMU slirp 中已观察到 DISCOVER 被正确处理并生成 300 字节 OFFER，但 slirp `hostfwd` 不回传广播 OFFER，故端到端 DHCP 仅能在真实 RNDIS/NCM 链路验证） |
| 默认登录凭据 | 官方镜像：`root`，密码 `milkv`，SSH 默认开启 | `sshd` 默认用户 `root`、密码改为 `milkv`；监听 TCP 22 | 已对齐 |
| 主机侧免驱性 | CDC-NCM 在 Linux、macOS、Windows 10+ 免驱；旧 Windows 需手动装 NCM 驱动；RNDIS 在 Windows 需 RNDIS 驱动 | 默认 NCM，描述符与 Linux `f_ncm` 一致；RNDIS 构建保留；文档分别说明 | 已对齐（真实主机枚举待实机验证） |
| 硬件接口/内存 | SG2002：256 MiB DRAM @ `0x80000000`，官方 DTB `memory@80000000` 为 `0x80000000–0x8fe00000`（254 MiB），顶部 `0x8fe00000–0x90000000`（2 MiB）为 `fast_image`；PLIC `0x70000000`；CLINT `0x74000000` (25 MHz)；USB OTG `0x04340000`；SDHCI `0x04310000`（`cvitek,cv181x-sd`）；USB PHY syscon `0x03000048`；UART0 `0x04140000` | 内核 `phy_stop=0x8fe00000`（管理到 0x8fe00000，保留顶部 2 MiB `fast_image`；`end=0x80b30338`，初始 62,159 页约 242.81 MiB（v1.0.0 为 62,289 页））；DWC2/PHY/时钟/复位依据主线 Linux 和 TRM 地址实现；SDHCI PIO 依据 vendor CV181x 序列与 SDHCI 规范；SBI TIME 定时器 25 MHz/10 ms tick | 已对齐（Duo 256M 内存扩展、DWC2/时钟/复位与 SDHCI 仍需实机验证） |
| 登录后常用命令/Shell | 官方文档未规定本系统侧命令；作为可交互系统应具备基本进程/内存/文件系统查看与 shell 体验 | 新增 `top`、`ps`、`free`、`df`、`uname`、`uptime`、`sleep`、`clear`、`touch`、`cp`、`whoami`、`hostname`；shell 提示符 `root@vela:<cwd>#`、`pwd`/`cd`/`history`/`help`/`exit`/`clear` 内建、历史扩展 `!!`/`!N`、任意目录下按根目录查找命令；`printf` 支持宽度/对齐/精度 | 已完成（QEMU 端到端测试通过） |

## 1.1 Milk-V Duo 64M（CV1800B）专项对照

| 项目 | 官方标准 / 资料 | 本项目处理 | 状态 |
|---|---|---|---|
| SoC / CPU / 内存 | CV1800B：C906@1GHz + C906L@700MHz（RTOS），64 MiB SIP DRAM，无 ARM 核 | 只使用主 C906（hart 0）；`max_cpus=1`、`-Dplatform=duo64` | 符合 |
| 内存边界 | 官方 DTB `memory@80000000` 为 `0x80000000..0x83f40000`（63.25 MiB）；顶部 `0x83f40000..0x84000000`（`0xc0000`）为 C906L FreeRTOS `fast_image`；`0x80000000` 起 512 KiB 为 OpenSBI 保留 | `phy_stop=0x83f40000`，页分配器仅管理内核 `end=0x80b30340` 到 `0x83f40000`（初始 13,327 页，约 52.06 MiB；v1.0.0 为 13,457 页）；绝不触碰 FreeRTOS/OpenSBI 区 | 已对齐（实机内存/RTOS 共存待验证） |
| 推荐镜像 | 官方文档建议 Duo 64M 使用 V1 SDK（`milkv-duo-sd-v1.1.4.img`）；V2 SDK 也有 `milkv-duo-musl-riscv64-sd_v2.0.x.img` | 同时支持 V1 与 V2：FIT `boot.sd` 内含 V1/V2 两个配置和各自官方 DTB（`tools/duo64-v1.dtb`、`tools/duo64-v2.dtb`） | 已对齐（FIT 已用 `dumpimage -l` 与解包内容验证） |
| FIT 配置名 | V1：`config-cv1800b_milkv_duo_sd`；V2：`config-cv1800b_milkv_duo_musl_riscv64_sd`；V1 U-Boot `CONFIG_LZMA=y`、`# CONFIG_GZIP is not set` | 两个配置同时存在于 `zig-out/duo64/boot.sd`，`default` 为 V1 配置名；共用 **LZMA** `kernel-1`（`LZMA_Alone` 头与官方镜像一致，V1/V2 均可解压），`load/entry=0x80200000`，CRC32/SHA-256 哈希 | 已对齐（LZMA 解压与 DTB 校验通过） |
| 启动分区/链 | SD >1 GB；p1 FAT32 128 MiB（`fip.bin` + `boot.sd`），p2 ext4 768 MiB；BootROM→FSBL→OpenSBI→U-Boot `sdboot`：`fatload mmc 0 0x81400000 boot.sd; bootm 0x81400000#config-...` | v1.1.0 提供：Duo 64M 持久化整卡镜像（p2 为 Vela 768 MiB 持久 FS；使用已验证 `fip.bin` + 新 `boot.sd`）、Duo 64M `-ramdisk` 与 Duo 256M 整卡镜像（保留官方 p2，仅替换 p1 `boot.sd`）；`Image`/`boot.scr`/`kernel.elf` 作手动备用。`tools/make_persistent_sd.py --base ... --out ...` 可在自定义新镜像中只替换 p2（MBR/p1 不变） | 符合（持久化 p2 为显式可选功能/镜像；Duo 64M 已实机验证，Duo 256M 待验证） |
| 串口 | UART0 pin16 TX / pin17 RX / pin18 GND，3.3V TTL，115200 8N1；DW-APB UART（32 位、步长 4） | 与 Duo 256M 共用 `uart.zig`、`0x04140000`、poll 模式、不重写分频 | 已对齐（实机串口待验证） |
| USB 网络 | 官方 V1.1.2+ 默认 CDC-NCM + DHCP；板端 `192.168.42.1/24`，DHCP `.2–.242`，`ssh root@192.168.42.1`（密码 `milkv`）；可选旧 RNDIS | 默认 `-Dduo-usb-net=ncm`，保留 `-Dduo-usb-net=rndis`；复用 DWC2（`0x04340000`）、USB2 PHY（`syscon+0x48`）、`clk-cv1800`/`cv18xx-reset`（清 bypass、active-low 复位）序列、NCM 通知/ZLP/D0PID、同一 DHCP 与 SSH 实现；DHCP UDP 校验和按实际目的 IP（含广播）验证 | 已对齐；CV1800B + macOS NCM/DHCP/SSH 已实机验证（RNDIS/Linux/Windows/串口待验证） |
| 内核镜像 | U-Boot `bootm` FIT，FDT `flat_dt`，kernel `load/entry=0x80200000` | 与 Duo 256M 同格式的 64 字节头 `Image`（`jal +64` 到 `0x80200040`）；0x80200000 对齐基址（规避 Zig LLD 非对齐丢 `.rodata`） | 符合 |

> Duo 64M 与 Duo 256M 的已知差异（不运行官方 Linux rootfs、默认密码/固定演示主机密钥、RNDIS 可选、无硬件验证等）同第 2 节；专门排查清单见 [DUO64.md](DUO64.md)。

## 2. 与官方镜像的已知差异（有意为之）

1. **不运行 Linux / Buildroot rootfs**：本系统是独立 xv6 风格内核，不挂载官方 p2 ext4 rootfs；默认构建/RAM 镜像/Duo 256M 镜像的根文件系统为内嵌 4 MiB xv6 FS（掉电丢失），官方 ext4 p2 不修改、不使用（校验失败时回退 RAM 盘）。v1.1.0 Duo 64M 持久化整卡镜像使用已验证可启动的 `fip.bin` 并将 p2 预置为 Vela 768 MiB 持久 FS（不保留 Linux rootfs）；也可用 `tools/make_persistent_sd.py --base ... --out ...` 显式生成自定义持久镜像（PIO SDHCI 已在 Duo 64M 实机验证，Duo 256M 待验证）。
2. **不实现官方 `boot.sd` 的 Linux 内核**：我们替换 `boot.sd` 为可被同一 U-Boot `sdboot` 流程加载的 FIT 镜像；FIT 的配置名、架构、OS、加载/入口地址、压缩、哈希格式均满足 U-Boot `bootm`。
3. **默认密码与主机密钥**：密码与官方一致为 `milkv`，但 SSH 主机密钥为固定演示密钥、不持久化；不是生产级安全配置。`sshd` 的加固与威胁边界见 [SECURITY.md](../SECURITY.md)。
4. **USB 网络默认 NCM，RNDIS 可选**：官方 V1.1.2+ 默认 NCM；为兼容最初需求，仍可通过 `-Dduo-usb-net=rndis` 构建 RNDIS gadget。两种模式均使用 `192.168.42.1` + DHCP。
5. **不是官方镜像的完整替代**：不包含蓝牙/WiFi/摄像头/TPU/以太网 PHY/8051 小核/C906L FreeRTOS 副核/ARM 核支持；只使用主 C906 RISC-V 核、UART0、USB-C gadget、DRAM、可选 SDHCI。Duo 64M 的 `fast_image`/C906L 区域与 Duo 256M 顶部 2 MiB `fast_image` 在内存上被完整保留但不启动/不通信。
6. **`boot.scr` 不是官方默认自动启动方式**：官方 U-Boot `sdboot` 加载 `boot.sd`；`boot.scr` 仅用于手动介入或旧版 U-Boot。

## 3. 实机验证清单（按官方文档步骤）

### 3.1 Duo 64M（CV1800B）

1. 使用官方 V1 镜像 `milkv-duo-sd-v1.1.4.img`（推荐）或 V2 镜像 `milkv-duo-musl-riscv64-sd_v2.0.1.img` 烧录 microSD（>1 GB）。
2. 备份卡 p1 FAT 分区原有 `fip.bin` 与 `boot.sd`；用 `zig-out/duo64/boot.sd`（LZMA FIT）覆盖 `boot.sd`（保留 `fip.bin`；v1.1.0 Duo64 整卡镜像使用已验证可启动的 `fip.bin` SHA-256 `00efa063...`）；手动备用用 `fatload mmc 0:1 0x81400000 boot.sd; bootm 0x81400000#config-cv1800b_milkv_duo_sd`（V1）或 `#config-cv1800b_milkv_duo_musl_riscv64_sd`（V2）。
3. 连接串口（pin16 TX 白线 / pin17 RX 绿线 / pin18 GND 黑线），115200 8N1；观察 U-Boot `Using 'config-cv1800b_milkv_duo_sd'`（V1）或 V2 配置、内核 `Claiming memory ... to 0x83f40000`、`13327 pages claimed`（v1.0.0 为 13495；v1.1.0 因文件系统缓存/日志、SDHCI 与内置工具略减）、`DWC2 NCM gadget initialized`、`sshd: listening ...`；并查看 SDHCI 回退/持久化日志。
4. 通过 USB-C 接主机：已实机验证枚举为 CDC-NCM 设备（`0525:a4a1`，macOS 原生命名 `vela NCM`）；主机自动获得 `192.168.42.x`（实测 `.101`），`ssh root@192.168.42.1`（密码 `milkv`）正常。
5. `ssh root@192.168.42.1`，密码 `milkv`；运行 `top`、`ps`、`free`、`df`、`uname -a`、`uptime`；确认 `free` 总物理页约 13,327 页（约 52.06 MiB；v1.0.0 为 13,495 页），未破坏 C906L RTOS 区；`df` 默认应为 `ramfs`（官方 ext4 p2 被安全回退），若用持久化镜像则为 `sd0`。
6. 如需 RNDIS：`zig build duo-image -Dplatform=duo64 -Doptimize=ReleaseSafe -Dduo-usb-net=rndis`，将 `boot-rndis.sd` 重命名为 `boot.sd` 覆盖；Windows 按官方 RNDIS 文档装驱动，Linux 由 `rndis_host` 绑定。
7. 参考 [DUO64.md](DUO64.md) 第 5/6 节排查 CV1800B 内存边界、USB PHY/时钟/复位与端点问题。

### 3.2 Duo 256M（SG2002）

1. 使用官方 `milkv-duo256m-musl-riscv64-sd_v2.0.1.img`（或更新 V2 RISC-V 镜像）烧录 microSD（>1 GB）；确认未短接 pin 35（Boot-Switch），串口日志首字符 `C.`。
2. 备份卡 p1 FAT 分区原有 `fip.bin` 与 `boot.sd`；用 `zig-out/duo256/boot.sd`（LZMA FIT）覆盖 `boot.sd`（保留 `fip.bin`）；手动备用用 `fatload mmc 0:1 0x81400000 boot.sd; bootm 0x81400000#config-sg2002_milkv_duo256m_musl_riscv64_sd`。
3. 连接串口（pin16 TX 白线 / pin17 RX 绿线 / pin18 GND 黑线），115200 8N1；应看到官方 U-Boot 日志后出现内核 `[INFO ]` 日志和 `sshd: listening ...`。
4. 通过 USB-C 接主机：应枚举为 CDC-NCM 设备（`0525:a4a1`，Linux 预期 `dmesg` 出现 `cdc_ncm`/`cdc_ether` 绑定；Duo 64M 已在 macOS 实测 `vela NCM`）；主机自动获得 `192.168.42.x` 地址，`ping 192.168.42.1`/`ssh root@192.168.42.1` 正常（256M 待实机确认）。
5. `ssh root@192.168.42.1`，密码 `milkv`；运行 `top`、`ps`、`free`、`df`、`ifconfig` 不存在（用 `uname -a; uptime`）等验证。
6. 如需 RNDIS：使用 `zig build duo-image -Dplatform=duo256 -Doptimize=ReleaseSafe -Dduo-usb-net=rndis`，将生成的 `boot-rndis.sd` 重命名为 `boot.sd` 覆盖；Windows 按官方 RNDIS 驱动文档安装驱动；Linux `rndis_host` 自动绑定。
7. 参考 [DUO256.md](DUO256.md) 第 5 节进一步排查 DWC2 寄存器/端点/时钟问题。
