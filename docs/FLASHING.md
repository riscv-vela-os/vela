# 烧录与首次连接指南（Milk-V Duo 64M / Duo 256M）

本文对应 [Vela Releases](https://github.com/riscv-vela-os/vela/releases) 中的 **v1.0.0** 预构建镜像，说明如何下载、校验、烧录到 microSD 卡、启动并通过 USB-C 登录。硬件、内存布局与调试细节见 [DUO64.md](DUO64.md)、[DUO256.md](DUO256.md)；安全边界见 [SECURITY.md](../SECURITY.md)。

> **`main` 开发分支新增功能（尚未包含在 v1.0.0 预构建资产中，v1.0.0 Release 资产保持不变）**：可选 SDHCI p2 持久化根文件系统（需要你先运行 `zig build mkfs user` 与 `tools/make_persistent_sd.py` 生成替换 p2 的整卡镜像；已在 Duo 64M 实机验证，Duo 256M 尚待验证）、Duo 256M 254 MiB 内存扩展与文件系统 v2（单文件最大约 64 MiB）；内核 PTY/回环 TCP/非阻塞管道、SSH rekey/`ssh -L -R` 端口转发/SFTP/legacy SCP、新版 bash 风格 shell 行编辑与语法，以及默认携带的 `vela-top`/`vela-ed` 原生工具。这些新 SSH/shell/工具功能仅在 QEMU/主机验证，尚未在 Duo 实机验证，也不能从 v1.0.0 预构建镜像获得。v1.0.0 镜像的 p2 仍为官方 ext4，启动时 SDHCI 校验会安全回退到 RAM 根文件系统。持久化步骤、安全注意与首次实机验证清单见 [PERSISTENT_SD.md](PERSISTENT_SD.md)。

> **安全提示（请先阅读）**
>
> - 预构建镜像仅用于 **教学、实验与可信 USB 直连调试**，默认 SSH 账号为 `root`、密码为 `milkv`，SSH 主机密钥是源码中公开的固定演示密钥，且没有硬件随机数发生器。
> - **不要**把板端 USB 网卡桥接到局域网/公网，也不要在共享或不可信主机上长期运行 SSHD。
> - 如需用于共享环境，请修改 `user/sshd.zig` 中的 `sshd_password` 与 `user/sshlib.zig` 中的 `HOST_KEY_SEED` 后自行重新构建，详见 [SECURITY.md](../SECURITY.md)。
> - 烧录会**清空** microSD 卡；请确认目标设备是读卡器对应的整块磁盘，而不是系统盘或某个分区。

## 1. 选择正确的产物

不同型号的镜像**不能混用**（SoC、内存和启动配置不同）：

| 开发板 | SoC | 整卡镜像（推荐） | 解压后的文件 | 仅替换 `boot.sd` 用 |
|---|---|---|---|---|
| Milk-V Duo 64M | CV1800B | `vela-duo64-v1.0.0.img.zip` | `vela-duo64-v1.0.0.img` | `vela-duo64-v1.0.0-boot.sd` |
| Milk-V Duo 256M | SG2002 | `vela-duo256m-v1.0.0.img.zip` | `vela-duo256m-v1.0.0.img` | `vela-duo256m-v1.0.0-boot.sd` |

同时下载 `SHA256SUMS` 用于完整性校验。

- 整卡镜像基于对应型号的 **官方镜像** 制作，只替换了启动分区 p1 中的 `boot.sd`；官方 `fip.bin` 与 p2 rootfs 保持不变（p2 在本系统中不挂载）：
  - Duo 64M：官方 `milkv-duo-sd-v1.1.4.img`（V1.1.4）；
  - Duo 256M：官方 `milkv-duo256m-musl-riscv64-sd_v2.0.1.img`（V2.0.1，RISC-V）。
- `boot.sd` 是 U-Boot FIT 镜像（LZMA 压缩内核 + 官方 DTB），供已经烧好官方镜像的 SD 卡单独替换。
- 如果只需要默认的 **CDC-NCM + DHCP** 网络，使用上述镜像即可；RNDIS 为可选构建（`-Dduo-usb-net=rndis`），未作为 v1.0.0 预构建资产发布，也不是官方推荐模式。

## 2. 校验下载文件

在存放下载文件的目录运行：

```bash
# Linux
sha256sum -c SHA256SUMS

# macOS
shasum -a 256 -c SHA256SUMS
```

如果只下载了其中一个文件，可只校验对应行，例如：

```bash
# Linux
grep 'vela-duo64-v1.0.0.img.zip' SHA256SUMS | sha256sum -c -
# macOS
grep 'vela-duo64-v1.0.0.img.zip' SHA256SUMS | shasum -a 256 -c -
```

Windows 可用 PowerShell 计算并手工比对：

```powershell
Get-FileHash .\vela-duo64-v1.0.0.img.zip -Algorithm SHA256
```

校验失败或大小写/文件名不匹配时不要烧录。`SHA256SUMS` 里的哈希与 GitHub Release 页面说明一致。

## 3. 方法 A：烧录整卡镜像（推荐）

准备：

- microSD 卡（≥ 1 GB；建议 4 GB 或更大），镜像解压后约 896 MiB；
- USB 读卡器；
- 支持**数据传输**的 USB-C 线（仅充电线无法识别 USB 网卡）。

先解压得到 `.img`：

```bash
unzip vela-duo64-v1.0.0.img.zip        # Duo 64M
# 或
unzip vela-duo256m-v1.0.0.img.zip      # Duo 256M
```

### 3.1 图形化工具（Windows / macOS / Linux）

可使用 [balenaEtcher](https://etcher.balena.io/)、Raspberry Pi Imager（选择自定义镜像）或 Rufus（Windows，选择解压后的 `.img`）：

1. 选择下载的 `.img`（或 `.img.zip`，若工具支持直接解压）；
2. 选择**读卡器对应的 microSD 卡**，确认容量与盘符无误；
3. 开始写入并等待校验/完成；
4. 安全弹出读卡器。

### 3.2 Linux 命令行

先用 `lsblk` 找到整块 SD 卡设备（示例为 `/dev/sdX`，**不是** `/dev/sdX1`）：

```bash
lsblk -o NAME,SIZE,MODEL,TRAN,MOUNTPOINTS
```

确认无误后写入（会清空整张卡）：

```bash
sudo umount /dev/sdX?* 2>/dev/null || true
sudo dd if=vela-duo64-v1.0.0.img of=/dev/sdX bs=4M status=progress conv=fsync
sync
```

写入完成后重新插拔或用 `lsblk` 确认分区出现，再安全移除。若误把系统盘当成 `/dev/sdX` 会永久丢失数据，请务必先核对 `lsblk` 输出。

### 3.3 macOS 命令行

用 `diskutil list` 找到 SD 卡的整盘设备（示例为 `/dev/diskN`，**不是** `/dev/diskN s1`）：

```bash
diskutil list
diskutil unmountDisk /dev/diskN
sudo dd if=vela-duo64-v1.0.0.img of=/dev/rdiskN bs=4m
sync
diskutil eject /dev/diskN
```

`/dev/rdiskN` 是 macOS 的原始块设备，通常比 `/dev/diskN` 快；部分环境需要先 `sudo` 运行 `diskutil`。写入完成后系统可能提示“此电脑不能读取插入的磁盘”，属于正常现象（Linux 分区），点“忽略/推出”即可。

Windows 下如不用 Etcher/Rufus，也可用 Win32DiskImager 选择解压后的 `.img` 和正确的 SD 卡盘符；不要写入硬盘分区。

## 4. 方法 B：在已有官方 SD 卡上只替换 `boot.sd`（进阶）

适合已经用官方镜像启动过、只想更新 Vela 内核的情况。**保留卡上的 `fip.bin` 不变**。

1. 先用对应官方镜像烧卡：Duo 64M 用 V1.1.4（推荐），Duo 256M 用 V2.0.1 RISC-V 镜像（**不要用 ARM64 镜像**，Duo 256M 需保持 pin 35 断开）。
2. 将 SD 卡的 **第一个 FAT32 分区（p1）** 挂载到电脑（Windows 通常自动出现为 `boot` 盘；macOS 在 `/Volumes/boot`；Linux 用 `lsblk` 找到 `p1` 后挂载）。
3. 备份原 `boot.sd`（以及 `fip.bin`），把下载的对应 `boot.sd` 复制为分区根目录的 `boot.sd`（v1.0.0 文件约 177–196 KiB；`main` 新构建约 338–357 KiB（新增内置工具与 scp））：

```bash
# 以 p1 挂载在 /mnt/boot 为例
cp -a /mnt/boot/boot.sd /mnt/boot/boot.sd.official.bak
cp /path/to/vela-duo64-v1.0.0-boot.sd /mnt/boot/boot.sd   # Duo 64M
# 或
cp /path/to/vela-duo256m-v1.0.0-boot.sd /mnt/boot/boot.sd # Duo 256M
sync
```

macOS 下挂载后可直接用 `cp` 到 `/Volumes/boot/boot.sd`，完成后 `diskutil eject /dev/diskN`；Windows 下在资源管理器中复制覆盖后“安全删除硬件”。

确认 p1 根目录仍有 `fip.bin` 和 `boot.sd`，且 `boot.sd` 为 FIT 镜像（约 177–200 KiB，取决于版本）。如果替换后无法启动，把 `boot.sd.official.bak` 改回 `boot.sd` 即可恢复官方系统。

> **Duo 256M 注意**：必须在 RISC-V 模式下启动。若 pin 35（Boot-Switch）短接到 GND，SoC 会切到 Cortex-A53，本镜像无法启动；保持 pin 35 断开。

## 5. 启动与连接

1. 将 microSD 卡插入开发板，用 USB-C 线连接到主机（同时供电和 USB 数据；建议直接连接主机 USB 口，或使用带数据功能、供电正常的 USB Hub）。
2. 上电后蓝色 LED 应持续约 1 Hz 闪烁；根文件系统在 RAM 中，**重启后修改的文件会丢失**。
3. 主机应枚举到一个 USB CDC-NCM 网卡：
   - USB VID:PID：`0525:a4a1`，产品字符串 `vela NCM`；
   - 主机接口 MAC 为 `02:52:4e:44:53:02`，板端 MAC 为 `02:52:4e:44:53:01`；
   - 主机通过板端 DHCP 服务器获得 `192.168.42.2–192.168.42.242` 地址，板端地址固定为 `192.168.42.1/24`；
   - 系统不会给主机下发默认路由或 DNS（DHCP option 3/6 为空）。
4. 检查并登录：

```bash
ping 192.168.42.1
ssh root@192.168.42.1
# 密码: milkv
```

Linux 上接口通常显示为 `usb0` 或 `enx...`；可用 `ip -br link`、`ip -br addr`、`dmesg | tail` 检查 `cdc_ncm`/`cdc_ether` 是否绑定。首次 `ssh` 会提示未知主机密钥，确认指纹后输入 `yes`。如果在别的镜像/主机上保存过不同的密钥，可用 `ssh-keygen -R 192.168.42.1` 清除旧记录。

### macOS 提示

- 在“系统设置 → 网络”中应出现 USB 以太网服务（接口名可能是 `en5`/`en6` 等，以 `ifconfig -a` 和 `networksetup -listallhardwareports` 为准）。
- 用 `ifconfig enX` 确认 `status: active`、`inet 192.168.x.x`；用 `route -n get 192.168.42.1` 确认 `interface: enX`。如果 VPN/虚拟网卡（如 `utun0`）的 `128.0.0.0/1` 路由抢走了流量，先断开 VPN 或确认存在 `192.168.42.0/24` 的直连路由。
- 如未自动获取地址，可手动配置（不要把板端设为默认路由）：

```bash
sudo ifconfig enX inet 192.168.42.100 netmask 255.255.255.0 up
ssh root@192.168.42.1
```

### Linux / Windows 提示

Linux 若未自动获取地址：

```bash
sudo ip link set usb0 up
sudo ip addr add 192.168.42.100/24 dev usb0
ssh root@192.168.42.1
```

Windows 10/11 自带 NCM 驱动；在“网络连接”中确认 USB NCM 网卡已启用并获取 IPv4 地址。若没有自动获取，可手动配置 IPv4 `192.168.42.100/24`（网关留空）。不要为这个 USB 网卡配置默认网关。

登录后可尝试：

```bash
ls
ps
free
df
uname -a
uptime
top -n 1
exit
```

交互式 SSH 会话（pty）中命令输出使用 `\r\n` 换行；非交互 `ssh root@192.168.42.1 'command'` 仍使用 `\n`，便于脚本处理。

## 6. 可选：串口控制台

需要查看启动日志或排查启动问题时，可接 3.3V USB-TTL 串口（**不要接 5V**）：

- pin 16 = UART0 TX（接 USB-TTL 的 RX，常见白线）
- pin 17 = UART0 RX（接 USB-TTL 的 TX，常见绿线）
- pin 18 = GND（接 GND，常见黑线）
- 参数：115200 8N1，无流控

串口不是日常使用的必要条件；网络正常时直接 SSH 即可。

## 7. 故障排查

| 现象 | 检查/处理 |
|---|---|
| 插卡上电无反应、蓝灯不闪 | 确认镜像型号与开发板一致（Duo 64M 不能用 Duo 256M 镜像，反之亦然）；确认卡已正确解压并写入整卡镜像；重新烧录并尝试官方镜像验证卡和供电 |
| 主机完全看不到 USB 设备 | 换支持数据的 USB-C 线；直接插主机 USB 口；确认板端 USB-C 口是数据口；看蓝灯是否闪烁；Linux 看 `dmesg`，macOS 看 `system_profiler SPUSBDataType` 是否出现 `vela NCM` |
| 看到 `vela NCM` 但网卡没有 IP / `inactive` | 等几秒让 DHCP 完成；检查系统网络服务已启用；可先手动配 `192.168.42.100/24`；查看是否被 VPN/虚拟网卡路由抢占；macOS 可在“系统设置 → 网络”中检查 USB 以太网服务 |
| `ping 192.168.42.1` 不通 | 确认主机接口处于 `UP` 且有 `192.168.42.x` 地址、路由 `192.168.42.0/24` 指向该 USB 接口；确认没有把 USB 网卡桥接到其他网络；尝试 `sudo tcpdump -i enX -n`（macOS）或 `sudo tcpdump -i usb0 -n`（Linux）观察 ARP/ICMP |
| SSH 连接被拒绝/超时 | 先确认能 `ping 192.168.42.1`；确认密码为 `milkv`；v1.0.0 的 `sshd` 单连接串行，若已有空闲 SSH 会话需退出；`main` 新构建为 6-worker 并发池，若 6 个空闲/慢速会话占满 worker 也会阻塞后续连接；确认连接的是板端而不仅是同名 VPN 路由 |
| 登录后 `ls` 输出错位/阶梯状 | 使用 v1.0.0 或更新镜像（已修复 pty 的 LF→CRLF 输出）；旧诊断镜像没有该修复 |
| Duo 256M 黑屏/蓝灯不闪 | 确认 pin 35 未短接 GND（必须 RISC-V 启动），使用的是 RISC-V 版官方基础镜像或本 Release 的 `duo256m` 镜像 |
| 忘记改过的文件 | 根文件系统在 RAM，重新上电即恢复默认内容 |

如果仍无法定位，请在 GitHub Issue 中提供：开发板型号、主机系统、完整烧录文件名、是否使用 USB Hub/转接器、主机 `dmesg`/系统报告、以及（若有串口）启动日志。**不要公开上传包含个人数据或未打码的网络抓包**。

## 8. 验证状态与已知限制（v1.0.0）

- **Milk-V Duo 64M（CV1800B）**：已在实机验证启动（stock U-Boot FIT）、蓝色 LED 心跳、CDC-NCM 枚举（macOS）、DHCP 自动分配（macOS 获得 `192.168.42.x`）、SSH 登录与命令执行、NCM 数据收发。最新的 pty CRLF 修复通过 QEMU 端到端测试与单元测试；串口、Linux/Windows 主机与 RNDIS 未在本次实机验证中覆盖。
- **Milk-V Duo 256M（SG2002）**：**尚未在 Duo 256M 实机上验证**。与 Duo 64M 共用内核、DWC2/USB-NCM、DHCP 与 SSH 实现，构建产物已通过 FIT/LZMA/DTB/整卡镜像结构与启动分区校验；首次在 256M 上使用前建议先备份原卡，并保留官方 `boot.sd` 以便恢复。
- 根文件系统默认在 RAM，掉电丢失；v1.0.0 无 SDHCI 驱动、不挂载官方 p2 rootfs；`main` 新增的可选 SDHCI p2 持久根盘（768 MiB）需显式生成镜像，已在 Duo 64M 实机验证（Duo 256M 待验证），详见 [PERSISTENT_SD.md](PERSISTENT_SD.md)。不支持 Wi-Fi/蓝牙/摄像头/TPU/以太网口/副核。
- v1.0.0 的 SSH 为演示级子集：固定主机密钥、默认公开密码、无硬件 RNG、无 rekey/SCP/SFTP/端口转发、单连接串行，详见 [SECURITY.md](../SECURITY.md)。`main` 开发分支新增 6-worker 并发池、rekey/端口转发/SFTP/legacy SCP 与 PTY shell，但仍是固定主机密钥/公开密码/无硬件 RNG，且新功能尚未实机验证、未包含在 v1.0.0 资产中。
- 本项目的许可证与第三方 DTB/官方基础镜像来源见仓库 [LICENSE](../LICENSE) 与 [README 致谢](../README.md#9-致谢与许可)。
