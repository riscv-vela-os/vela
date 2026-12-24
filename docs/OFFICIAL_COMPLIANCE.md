# 对照 Milk-V Duo 256M 官方文档的合规性排查

排查日期：2026-12-24。依据以下官方资料：

- Milk-V 官方文档 Duo 256M：<https://milkv.io/docs/duo/getting-started/duo256m>
- Milk-V 官方文档 Start Up（microSD 启动）：<https://milkv.io/docs/duo/getting-started/boot>
- Milk-V 官方文档 Setting Up（USB 网络、串口）：<https://milkv.io/docs/duo/getting-started/setup>
- Milk-V 官方文档 Resource Download（镜像说明、默认密码、登录方式）：<https://milkv.io/docs/duo/getting-started/download>
- `milkv-duo/duo-buildroot-sdk-v2` v2.0.1 官方镜像 `milkv-duo256m-musl-riscv64-sd_v2.0.1.img` 及其中的 `fip.bin`、`boot.sd`、`device/milkv-duo256m-musl-riscv64-sd/genimage.cfg`、`device/generic/rootfs_overlay/duo256m/mnt/system/usb-ncm.sh`、`usb-rndis.sh`
- 主线 Linux `arch/riscv/boot/dts/sophgo/sg2002.dtsi`、`cv180x.dtsi`、`drivers/usb/gadget/function/f_ncm.c`、`drivers/net/usb/cdc_ncm.c`、`drivers/phy/sophgo/phy-cv1800-usb2.c`、`drivers/clk/sophgo/clk-cv1800.c`、`drivers/reset/reset-simple.c`

## 1. 逐项对照

| 项目 | 官方标准 / 文档描述 | 本项目处理 | 状态 |
|---|---|---|---|
| 目标镜像/核心 | Duo 256M (SG2002) 使用 SDK v2 RISC-V 镜像（`milkv-duo256m-musl-riscv64-sd`），默认从 RISC-V 核（C906）启动；短接 pin 35 (Boot-Switch) 到 GND 会切到 ARM Cortex-A53，启动日志首字符 `C.` 表示 RISC-V、`B.` 表示 ARM | 仅支持 RISC-V C906 主核（hart 0）；要求 pin 35 保持断开（默认 RISC-V，日志以 `C.` 开头） | 符合（文档已注明） |
| 启动介质 | microSD 卡 > 1 GB；官方镜像分区：p1 FAT32 128 MB boot（可启动，含 `fip.bin`、`boot.sd`），p2 ext4 rootfs（可扩展） | 以官方 Duo 256M RISC-V SD 卡为基础，不替换 `fip.bin` 和 rootfs；只替换 p1 FAT 中的 `boot.sd`（原文件备份） | 符合 |
| 引导链 | BootROM → `fip.bin` 中的 FSBL → OpenSBI → U-Boot；U-Boot 默认 `bootcmd=run sdboot`，从 FAT 加载 `boot.sd`，执行 `bootm`，FIT 配置名为 `config-sg2002_milkv_duo256m_musl_riscv64_sd` | `zig build duo-image` 生成 `boot.sd` FIT 镜像：配置名 `config-sg2002_milkv_duo256m_musl_riscv64_sd`，kernel 类型 `kernel/riscv/linux`，gzip 压缩，`load/entry=0x80200000`，crc32 校验；FDT 类型 `flat_dt`，sha256 校验；另有单配置 `default` | 已对齐（FIT 已用 U-Boot `dumpimage -l` 与解包校验） |
| 内核镜像格式 | 官方 FIT 内为 Linux Image，load/entry 0x80200000 | 我们的 `Image` 在 0x80200000 放 64 字节 RISC-V Image 头（`code0 = jal x0,+64`、magic `RISCV\0\0\0` + `RSC\x05`、`text_offset=0x200000`、`image_size`），`_entry` 位于 0x80200040，BSS 以 0 补齐并包含在 `image_size` 内 | 符合 |
| device tree | U-Boot `bootm` 需要合法 FDT 并做 fixup | FIT 内置官方 v2.0.1 `boot.sd` 中提取的 Duo 256M DTB（`tools/duo256m.dtb`）；内核当前不解析 FDT，板级参数编译期确定 | 满足 U-Boot 要求（DTB 仅用于 bootm/FDT 传递） |
| 备用启动方式 | 串口中断 U-Boot 可手动 `load`/`booti`/`bootelf` | 继续提供 `Image`、`boot.scr`（`booti 0x80200000 ${fdtcontroladdr}`）与 `kernel.elf`，供旧版 U-Boot（v1）或手工调试 | 额外兼容 |
| 串口控制台 | UART0 调试串口引脚：pin 16 TX（白线）、pin 17 RX（绿线）、pin 18 GND（黑线），3.3V TTL；115200 8N1，无流控；另有 pin 8/13/18/23/28/33/38 等 GND | 驱动 `0x04140000` Synopsys DesignWare APB UART（32 位寄存器、步长 4），保留 FSBL/U-Boot 的 115200 配置；文档已核对引脚定义 | 已对齐（硬件串口待实机验证） |
| 默认 USB 网络功能 | V1.1.2 起官方镜像默认 **CDC-NCM + DHCP**；RNDIS 仅用于 V1.1.2 之前的旧固件 | 默认 `-Dduo-usb-net=ncm`：CDC-NCM gadget（IAD 02/0D/00、控制接口 02/0D/00、Header/Union/Ethernet/NCM 功能描述符、数据接口 altsetting 0/1、bulk MPS 512/64、16 字节中断通知端点、NTB16 无 CRC、NCM 类控制请求）。`-Dduo-usb-net=rndis` 可切换为原 RNDIS gadget | 已对齐（NCM 硬件路径待实机验证） |
| USB 网卡 IP / DHCP | 官方 `usb-ncm.sh`/`usb-rndis.sh`：`ifconfig usb0 192.168.42.1`；dnsmasq 配置 `interface=usb0`、`dhcp-range=192.168.42.2,192.168.42.242,1h`、`dhcp-option=3`、`dhcp-option=6`（不下发路由器/DNS）；主机自动获得 192.168.42.x，`ssh root@192.168.42.1` | 板端 IP 改为 `192.168.42.1/24`；内核内置 DHCP 服务器（UDP 67/68）：DISCOVER→OFFER、REQUEST→ACK/NAK、INFORM→ACK；地址池 `.2–.242`，租期 3600 s，续租 1800 s，广播地址 192.168.42.255，不下发 option 3/6；主机免手工配置 IP | 已对齐（DHCP 协议有单元测试；QEMU slirp 中已观察到 DISCOVER 被正确处理并生成 300 字节 OFFER，但 slirp `hostfwd` 不回传广播 OFFER，故端到端 DHCP 仅能在真实 RNDIS/NCM 链路验证） |
| 默认登录凭据 | 官方镜像：`root`，密码 `milkv`，SSH 默认开启 | `sshd` 默认用户 `root`、密码改为 `milkv`；监听 TCP 22 | 已对齐 |
| 主机侧免驱性 | CDC-NCM 在 Linux、macOS、Windows 10+ 免驱；旧 Windows 需手动装 NCM 驱动；RNDIS 在 Windows 需 RNDIS 驱动 | 默认 NCM，描述符与 Linux `f_ncm` 一致；RNDIS 构建保留；文档分别说明 | 已对齐（真实主机枚举待实机验证） |
| 硬件接口/内存 | SG2002：256 MiB DRAM @ `0x80000000`；PLIC `0x70000000`；CLINT `0x74000000` (25 MHz)；USB OTG `0x04340000`；USB PHY syscon `0x03000048`；UART0 `0x04140000` | 内核管理低 128 MiB（`0x80000000–0x88000000`）；DWC2/PHY/时钟/复位依据主线 Linux 和 TRM 地址实现；SBI TIME 定时器 25 MHz/10 ms tick | 已对齐（DWC2/时钟/复位仍需实机验证） |
| 登录后常用命令/Shell | 官方文档未规定本系统侧命令；作为可交互系统应具备基本进程/内存/文件系统查看与 shell 体验 | 新增 `top`、`ps`、`free`、`df`、`uname`、`uptime`、`sleep`、`clear`、`touch`、`cp`、`whoami`、`hostname`；shell 提示符 `root@vela:<cwd>#`、`pwd`/`cd`/`history`/`help`/`exit`/`clear` 内建、历史扩展 `!!`/`!N`、任意目录下按根目录查找命令；`printf` 支持宽度/对齐/精度 | 已完成（QEMU 端到端测试通过） |

## 2. 与官方镜像的已知差异（有意为之）

1. **不运行 Linux / Buildroot rootfs**：本系统是独立 xv6 风格内核，不挂载官方 p2 ext4 rootfs；根文件系统为内嵌 4 MiB xv6 FS（掉电丢失）。官方 `fip.bin`（FSBL/OpenSBI/U-Boot）与 p2 分区不被修改但 p2 在本系统中不使用。
2. **不实现官方 `boot.sd` 的 Linux 内核**：我们替换 `boot.sd` 为可被同一 U-Boot `sdboot` 流程加载的 FIT 镜像；FIT 的配置名、架构、OS、加载/入口地址、压缩、哈希格式均满足 U-Boot `bootm`。
3. **默认密码与主机密钥**：密码与官方一致为 `milkv`，但 SSH 主机密钥为固定演示密钥、不持久化；不是生产级安全配置。`sshd` 的加固与威胁边界见 [SECURITY.md](SECURITY.md)。
4. **USB 网络默认 NCM，RNDIS 可选**：官方 V1.1.2+ 默认 NCM；为兼容最初需求，仍可通过 `-Dduo-usb-net=rndis` 构建 RNDIS gadget。两种模式均使用 `192.168.42.1` + DHCP。
5. **不是官方镜像的完整替代**：不包含蓝牙/WiFi/摄像头/TPU/以太网 PHY/8051 小核/700 MHz 副核/ARM 核支持；只使用主 C906 RISC-V 核、UART0、USB-C gadget、DRAM。
6. **`boot.scr` 不是官方默认自动启动方式**：官方 U-Boot `sdboot` 加载 `boot.sd`；`boot.scr` 仅用于手动介入或旧版 U-Boot。

## 3. 实机验证清单（按官方文档步骤）

1. 使用官方 `milkv-duo256m-musl-riscv64-sd_v2.0.1.img`（或更新 V2 RISC-V 镜像）烧录 microSD（>1 GB）；确认未短接 pin 35（Boot-Switch），串口日志首字符 `C.`。
2. 备份卡 p1 FAT 分区原有 `fip.bin` 与 `boot.sd`；用 `zig-out/duo/boot.sd` 覆盖 `boot.sd`（保留 `fip.bin`）。
3. 连接串口：pin 16→USB-TTL RX?（按官方接线：Duo TX pin16 → 串口线白线 RX；Duo RX pin17 → 绿线 TX；pin18 GND → 黑线 GND），115200 8N1；应看到官方 U-Boot 日志后出现内核 `[INFO ]` 日志和 `sshd: listening ...`。
4. 通过 USB-C 接主机：应枚举为 CDC-NCM 设备（`lsusb` 可见 `0525:a4a2`，`dmesg` 出现 `cdc_ncm`/`cdc_ether` 绑定）；主机自动获得 `192.168.42.x` 地址，`ping 192.168.42.1` 正常。
5. `ssh root@192.168.42.1`，密码 `milkv`；运行 `top`、`ps`、`free`、`df`、`ifconfig` 不存在（用 `uname -a; uptime`）等验证。
6. 如需 RNDIS：使用 `zig build duo-image -Dplatform=duo256 -Doptimize=ReleaseSafe -Dduo-usb-net=rndis`，将生成的 `boot-rndis.sd` 重命名为 `boot.sd` 覆盖；Windows 按官方 RNDIS 驱动文档安装驱动；Linux `rndis_host` 自动绑定。
7. 参考 [DUO256.md](DUO256.md) 第 5 节进一步排查 DWC2 寄存器/端点/时钟问题。
