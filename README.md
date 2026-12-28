# Vela：面向 Milk-V Duo / Duo 256M 的 RISC-V 操作系统

> 代码仓库：<https://github.com/riscv-vela-os/vela> · 安全说明：[SECURITY.md](SECURITY.md)
>
> 同组织生态工具（已原生移植并默认打包进 Vela 系统）：<https://github.com/riscv-vela-os/vela-top>（Zig btop 风格监控器）· <https://github.com/riscv-vela-os/vela-ed>（Zig Vim 风格模态编辑器）· <https://github.com/riscv-vela-os/vela-lang>（VelaLang 语言与原生编译器 `velac`）

用 Zig 实现的、基于 [xv6-riscv](https://github.com/mit-pdos/xv6-riscv) 架构的单内核操作系统：

- **目标平台**：Milk-V Duo（Sophgo CV1800B，T-Head C906 RV64GC，64 MiB DRAM）、Milk-V Duo 256M（SG2002，C906 RV64GC，256 MiB DRAM，管理 254 MiB）+ QEMU `virt`（自动化测试与开发）
- **内核**：Zig 编写（S-mode 启动 / M-mode 测试启动、Sv39 虚拟内存、进程调度、陷阱、PLIC/SBI 定时器、日志文件系统、PTY/终端行规程、管道/设备（含 `/dev/null`）/套接字文件、`rename`/`lseek`、系统信息统计）
- **存储**：默认构建内嵌 4 MiB 可写 RAM 盘（掉电丢失）；**SDHCI PIO 驱动 + microSD p2 持久根文件系统**（768 MiB、4096 inode、双级间接最大单文件约 64 MiB）已在 v1.1.0 Duo 64M 整卡镜像中启用并实机验证，也可用 `tools/make_persistent_sd.py` 显式生成自定义镜像（探测失败自动回退 RAM 盘，详见 [docs/PERSISTENT_SD.md](docs/PERSISTENT_SD.md)）
- **网络**：内核内置精简 TCP/IP（Ethernet/ARP/IPv4/ICMP/UDP、TCP 服务端与主动连接、`127/8` 回环、半关闭 `shutdown(SHUT_WR)`、DHCP 服务端）+ socket/`poll`/`connect`/`shutdown` 系统调用；管道为单页内 3840 字节环形缓冲
- **SSH**：用户态 `sshd`（`user/sshd.zig` + `user/sshlib.zig`），支持 OpenSSH 客户端密码登录、`exec` 与交互式 `pty` 会话、客户端/服务端触发 rekey（服务端阈值 1 MiB）、TCP 端口转发（`ssh -L` / `ssh -R`）、SFTP v3 子系统（现代 OpenSSH `scp` 默认路径及 `sftp` 批处理）与 legacy SCP（`scp -O`，远程端由内置 `/scp` 实现）
- **USB 网络（Duo 64M / Duo 256M）**：默认 **CDC-NCM + DHCP**（与官方 V1.1.2+ 镜像一致），可选 `-Dduo-usb-net=rndis` 构建 RNDIS；板端 IP 均为 `192.168.42.1`，主机自动获取 `192.168.42.x`
- **常用命令与 Shell**：`top`、`ps`、`free`、`df`、`uname`、`uptime`、`sleep`、`clear`、`touch`、`cp`、`scp`、`whoami`、`hostname` 等；交互式 shell 在 SSH PTY 下提供 bash 风格行编辑（方向键/Home/End/Ctrl-A/E/U/K/W、Delete、UTF-8 删除）、Tab 补全、上下键与 `!!`/`!N` 历史、别名、引号/转义/`$VAR`/`${VAR}`/`$?`/`$$`/`~` 展开、`;`/`&&`/`||`/`|`/`&`/`()`、`<`/`>`/`>>`/`2>`/`2>>`/`2>&1` 重定向与内建命令；串口/管道非 PTY 时回退行模式并保留 `root@vela:<cwd># ` 提示符
- **默认携带的原生工具**：`vela-top`（原生系统监控 TUI，读取 `meminfo`/`procinfo`/`fsinfo`，支持 `--once`/`--no-color`/`--delay`/`--iterations` 与交互按键）和 `vela-ed`（原生 Vim 风格模态文本编辑器，支持 `:w`/`:wq`/`:q` 等核心编辑与 `rename` 原子保存）；二者均为 Zig `ReleaseSafe`、stripped、软件浮点目标（内核不保存用户 FPU 状态），用户栈仍为 3 页
- **VelaLang 与自带编译器 `velac`**：Vela 默认 `fs.img` 内置 `/velac`（Zig 编写、软浮点、无 libc 的 freestanding 原生编译器，源码随仓库 vendoring 在 `lang/velac/`）与 `/hello.vl`、`/fib.vl`、`/copy.vl`、`/langtest.vl` 示例；在 Vela shell 内可直接 `velac hello.vl -o hello && ./hello` 编译运行。语言为强类型 C 风格，直接生成 RV64IM 静态 ELF（自带运行时与边界/除零/移位检查），仓库：<https://github.com/riscv-vela-os/vela-lang>
- **原生 HTTP 示例**：`vela-httpd`（`user/vela-httpd.zig`，无 libc/无堆、poll 单进程、4 客户端上限与超时；提供 `/`、`/health`、`/api/status`、`/favicon.ico`；`zig build httpd` 构建，也包含在 Duo 64M 持久化 p2 整卡镜像中，默认不自动启动且无认证/TLS）
- **默认凭据**：用户名 `root`，密码 `milkv`（与官方 Milk-V 镜像默认密码一致；在 `user/sshd.zig` 中修改）
- **项目名称**：**Vela**（代码/主机名/命令标识统一使用小写 `vela`）

> ⚠️ **安全提示**：这是教学/实验性质的操作系统。SSH 主机密钥是编译进内核的固定演示密钥，默认密码 `milkv` 公开且静态写入镜像；虽已支持 rekey、端口转发、SFTP/legacy SCP 与 PTY shell，仍**没有**硬件 RNG、用户隔离/chroot、X11/agent 或多用户认证，且端口转发监听所有接口、SFTP/SCP 以 root 直接读写根文件系统；`sshd` 采用 6 个 worker 的有界并发池（每个连接仍只支持一个 session 通道，6 个空闲/慢速会话即可占满连接池）。启用了 Zig `ReleaseSafe` 运行时边界检查、常量时间密码/MAC 比较、单连接认证失败 6 次后断开；worker 崩溃由父进程自动重启，但仍**请勿暴露到不可信网络**。详见 [SECURITY.md](SECURITY.md) 与 [限制与安全](#限制与安全)。
>
> Vela 是一个独立实现、基于 xv6 架构与接口的操作系统；硬件细节与验证清单见 [docs/DUO64.md](docs/DUO64.md)、[docs/DUO256.md](docs/DUO256.md)，对照官方文档的逐项合规排查见 [docs/OFFICIAL_COMPLIANCE.md](docs/OFFICIAL_COMPLIANCE.md)。

---

## 发布版下载与烧录（v1.1.0）

预构建镜像发布在 [GitHub Releases](https://github.com/riscv-vela-os/vela/releases)。**完整的校验、烧录、首次连接与故障排查说明见 [docs/FLASHING.md](docs/FLASHING.md)**。

| 开发板 | SoC | 整卡镜像（解压后写入 microSD） | 说明 |
|---|---|---|---|
| Milk-V Duo 64M | CV1800B | `vela-duo64-v1.1.0.img.zip` | **推荐**：预置 768 MiB 持久化 p2 根盘（**Duo 64M 实机验证**） |
| Milk-V Duo 64M | CV1800B | `vela-duo64-v1.1.0-ramdisk.img.zip` | 保留官方 ext4 p2；根盘回退内嵌 RAM（掉电丢失） |
| Milk-V Duo 256M | SG2002 | `vela-duo256m-v1.1.0.img.zip` | 保留官方 ext4 p2；根盘回退 RAM（Duo 256M 尚未实机验证） |

仅更新已有卡 p1 的 `boot.sd`：`vela-duo64-v1.1.0-boot.sd`、`vela-duo256m-v1.1.0-boot.sd`。同时下载 `SHA256SUMS` 校验全部资产。

- `vela-duo64-v1.1.0.img.zip`（解压得到 `vela-duo64-v1.1.0.img`）：基于官方 `milkv-duo-sd-v1.1.4.img` 分区布局；p1 使用已验证可启动的 `fip.bin`（SHA-256 `00efa0634cf887aa77fc1e35be8b732902f4778c57ac3e5b9cc92dc798469680`）与 v1.1.0 ReleaseSafe `boot.sd`；p2 写入 768 MiB Vela 文件系统（786432 块、4096 inode、单文件上限约 64 MiB，预建 `/console`、`/dev`、`/dev/null`，包含 `sshd`、`scp`、`vela-top`、`vela-ed`、`vela-httpd` 等）。首次启动只读不写卡；之后对根文件系统的修改断电保留。**该镜像会替换官方 ext4 p2，不再保留官方 Linux rootfs**。
- `vela-duo64-v1.1.0-ramdisk.img.zip`（解压得到 `vela-duo64-v1.1.0-ramdisk.img`）：保留官方 V1.1.4 ext4 p2 与已验证的 `fip.bin`，仅替换 p1 `boot.sd`；SDHCI 探测发现 p2 不是 Vela FS 后安全回退内嵌 4 MiB RAM 根盘（掉电丢失修改）。
- `vela-duo256m-v1.1.0.img.zip`（解压得到 `vela-duo256m-v1.1.0.img`）：基于官方 `milkv-duo256m-musl-riscv64-sd_v2.0.1.img`，保留官方 `fip.bin` 与 ext4 p2，仅替换 p1 `boot.sd`；根盘回退内嵌 4 MiB RAM 盘。Duo 256M 尚未实机验证，首次使用请保留原卡/原镜像。
- `boot.sd` 为 U-Boot FIT 镜像（LZMA 内核 + 官方 DTB）：Duo 64M 为 368,416 字节（含 V1/V2 双配置），Duo 256M 为 348,680 字节。单独替换 `boot.sd` 时请保留 `fip.bin`；Duo 64M v1.1.0 整卡镜像验证组合为 `boot.sd`（SHA-256 `04bb5a43...`）+ `fip.bin`（`00efa063...`），若已有卡上 `fip.bin` 不同，建议优先烧录整卡镜像。
- 下载 `SHA256SUMS` 后先校验再烧录：`sha256sum -c SHA256SUMS`（macOS：`shasum -a 256 -c SHA256SUMS`）。
- **Duo 64M 与 Duo 256M 镜像不可混用**；Duo 256M 必须保持 pin 35 断开以 RISC-V 核启动。
- 启动后主机通过 USB CDC-NCM 获得 `192.168.42.x`，板端地址 `192.168.42.1`，默认登录 `ssh root@192.168.42.1`，密码 `milkv`。可用 `df` 确认根盘：`sd0` 表示持久化 p2，`ramfs` 表示内嵌 RAM 回退（4096 块/200 inode）。
- **安全警告**：镜像含公开默认密码、固定演示 SSH 主机密钥且无硬件 RNG，仅适用于可信 USB 直连的教学/调试；不要将 USB 网卡桥接到局域网/公网，详见 [docs/FLASHING.md](docs/FLASHING.md) 与 [SECURITY.md](SECURITY.md)。持久化 p2 无加密/权限隔离/fsck；`vela-httpd` 无认证/TLS 且默认不自动启动，启动前请评估可信网络。
- **验证状态**：Duo 64M 已在实机验证启动、LED 心跳、CDC-NCM/DHCP、SSH 执行、`vela-httpd`、SDHCI 持久根盘（读写、断电持久化、`usertests writebig` 回收）；Duo 256M 尚未实机验证。其余新 SSH/Shell/工具功能主要在 QEMU/主机回归中验证（详见 [docs/DUO64.md](docs/DUO64.md) 与第 7 节）。

### v1.1.0 主要更新（相对 v1.0.0；`v1.0.0` Release 资产保持不变）

- **持久化 SD 根盘**：SDHCI PIO 驱动探测 MBR 分区 2 中的 Vela FS，支持 768 MiB p2、4096 inode、双级间接单文件约 64 MiB；挂载前校验 MBR/超级块/日志头/元数据位图/根 inode/根目录首块，异常自动回退 RAM 盘；日志恢复与写事务加固；`tools/make_persistent_sd.py` 可生成独立 FS 或保留 MBR/p1 只替换 p2 的整卡镜像（预建 `/console`、`/dev`、`/dev/null`，首启只读）。
- **文件系统 v2**：68 字节 dinode（15 inodes/block）、双级间接、128 块日志/160 块缓存、写事务串行化；修复实机发现的超级块单扇区解析 bug，新增 MBR/p2/日志/位图/根 inode/根目录校验与 `usertests bigdisk` 9000 块跨位图回收测试。
- **SSH/并发与传输**：6-worker 有界并发 `sshd`（父进程监督补建）、客户端/服务端 rekey、SFTP v3（现代 `scp`/`sftp`）、legacy SCP（`scp -O`，含递归）、`ssh -L`/`-R` 端口转发、PTY 交互与 CRLF 修复；内核 socket 表/文件表/inode 缓存扩容。
- **Shell、内核与工具**：bash 风格行编辑/补全/历史/别名/语法/重定向、`/dev/null`、PTY/termios、回环 TCP/`connect`/`shutdown(SHUT_WR)`、`rename`/`lseek`；默认打包 `vela-top`、`vela-ed`；新增原生 `vela-httpd` 示例（`zig build httpd`，也包含在 Duo64 持久化 p2 镜像）。
- **内存/平台**：Duo 256M 页分配器支持到官方 DTB 的 254 MiB 边界（顶部 2 MiB `fast_image` 保留）；Duo 64M 保持 `0x83f40000` 边界。
- **修复/加固**：修复实机超级块读取、SDHCI R1 错误检查与 PHY 位、日志头越界/重复块防护、元数据位图完整性、根 inode/根目录校验、`mkfs` 耗尽边界；SSH 协议边界校验与 `ReleaseSafe` 构建保持启用。

---

## 1. 快速开始（QEMU，已完整验证）

### 依赖

- Zig `0.17.0-dev.1099`（本项目在该版本上开发和验证）
- `qemu-system-riscv64` 8.2+（QEMU `virt` 机器）
- `python3`、`perl`、`openssh-client`
- Linux 主机（脚本使用 bash；其他环境可手动执行等价命令）

### 构建并启动

```bash
zig build mkfs user image initcode kernel   # 构建 mkfs、用户程序（sshd/scp/vela-top/vela-ed/velac 等）、fs.img、内核
zig build qemu                              # 启动 QEMU，串口是当前终端
```

在另一个终端连接 SSH（第一次会提示未知主机密钥，输入 `yes`）：

```bash
ssh -p 2222 root@127.0.0.1
# 密码: milkv
```

也可以直接执行单条命令：

```bash
ssh -p 2222 root@127.0.0.1 'uname -a; uptime; ps; df'
```

串口控制台同样可用（`Ctrl-A x` 退出 QEMU），提示符形如 `root@vela:/# `。

### 运行命令示例

```text
root@vela:/# top -n 2          # 进程/内存/CPU 概览（默认刷新 5 次，-n 0 持续刷新）
root@vela:/# ps                # 进程表（PID/PPID/状态/内存/CPU 时间/名称）
root@vela:/# free              # 物理内存页统计
root@vela:/# df                # 根文件系统块与 inode 使用情况
root@vela:/# uname -a          # vela vela 1.0 riscv64
root@vela:/# uptime            # 运行时长（10 ms tick）
root@vela:/# mkdir d; cd d; pwd; cd -; history
root@vela:/# help              # shell 内建命令与常用命令
root@vela:/# vela-top --once --no-color   # 原生系统监控单帧输出
root@vela:/# vela-ed file.txt             # 原生模态编辑器（:wq 保存退出）
```

### 使用内置 VelaLang 编译器 `velac`

```text
root@vela:/# velac --version
velac 0.1.0 (VelaLang for Vela OS)
root@vela:/# velac hello.vl -o hello
root@vela:/# ./hello
Hello from VelaLang on Vela OS!
root@vela:/# velac fib.vl -o fib && ./fib 40
fib(40) = 102334155
root@vela:/# velac langtest.vl -o langtest && ./langtest
LANGTEST PASS
```

`velac` 默认输出名为去掉 `.vl` 后缀的路径，可用 `-o` 指定；`velac --help` 查看选项。`langtest.vl` 覆盖类型/全局重定位/结构体/指针/数组、`fork/exec/wait/pipe`、文件 IO 及越界/除零/移位陷阱状态码（134/135/136）回归；`copy.vl` 演示文件复制。VelaLang 的完整语言参考与安全说明见 <https://github.com/riscv-vela-os/vela-lang>。Vela 版 `velac` 启动时通过 `sbrk` 申请 1 MiB 堆栈运行编译管线，避免 12 KiB 用户栈限制，进程退出后由内核回收。


### 自动端到端测试

`tools/test-qemu.sh` 会重新构建、启动 QEMU、等待 `sshd` 就绪，并用真实的 OpenSSH/scp/sftp 客户端覆盖 15 组端到端测试：exec、交互式 pty、连续连接、并发 sessions（prefork worker 池）、常用命令、错误密码拒绝与重连、shell 语法/变量/重定向/`/dev/null`、行编辑/Tab 补全/别名/退出码、现代 SFTP `scp` 与 `sftp` 批处理、legacy `scp -O` 文件与递归目录、客户端与服务端 rekey、`ssh -L`/`-R` 端口转发，以及 `vela-top`/`vela-ed` 的启动、渲染与保存：

```bash
tools/test-qemu.sh                                        # qemu 平台（M-mode + virtio-blk）
PLATFORM=qemu-sbi QEMU=/path/to/qemu-system-riscv64 \
  OPENSBI=/path/to/fw_dynamic.bin tools/test-qemu.sh      # OpenSBI S-mode + virtio-blk
PLATFORM=qemu-ramdisk QEMU=/path/to/qemu-system-riscv64 \
  OPENSBI=/path/to/fw_dynamic.bin tools/test-qemu.sh      # OpenSBI S-mode + 内嵌 ramdisk（与 Duo 软件路径最接近）
OPTIMIZE=ReleaseSafe tools/test-qemu.sh                   # 测试 ReleaseSafe 构建
```

其他单元/主机测试：

```bash
zig test kernel/net/rndis.zig        # RNDIS 协议编解码（2 个测试）
zig test kernel/net/ncm.zig          # CDC-NCM NTB16 编解码与通知包（3 个测试）
zig test kernel/net/dhcp.zig         # DHCP DISCOVER/OFFER/REQUEST/ACK（1 个测试）
zig test kernel/fs/sdprobe.zig       # SD p2 MBR/超级块/日志/位图/根 inode/根目录校验（5 个测试）
zig build ssh-host-test              # 原生主机 SSH 协议测试服务，监听 127.0.0.1:2222，root/milkv
```

---

## 2. Milk-V Duo 系列构建与烧录（对照官方文档）

### 2.1 两款硬件差异与官方启动链

| 项目 | Milk-V Duo（64M） | Milk-V Duo 256M |
|---|---|---|
| SoC | CVITEK CV1800B | Sophgo SG2002 |
| RISC-V 核（本系统使用） | 1× C906 @1GHz（RV64IMAFDC，Sv39）；另一颗 C906L 运行 vendor RTOS，本系统不接管 | 1× C906 @1GHz（RV64IMAFDC，Sv39）；另有 Cortex-A53，本系统不使用 |
| DRAM | 64 MiB SIP；官方 DTB `memory@80000000` 为 `0x80000000..0x83f40000`（63.25 MiB）；顶部 `0x83f40000..0x84000000`（`0xc0000`）保留给 C906L FreeRTOS `fast_image` | 256 MiB SIP；官方 DTB `memory@80000000` 为 `0x80000000..0x8fe00000`（254 MiB）；顶部 `0x8fe00000..0x90000000`（2 MiB）为 RTOS `fast_image` 保留区；本系统管理到 `0x8fe00000` |
| 根文件系统 | 默认内嵌 4 MiB RAM 盘（掉电丢失）；可选 SDHCI p2 持久 Vela FS（768 MiB，需显式生成） | 同左；SDHCI 寄存器/pinmux 按 `cvitek,cv181x-sd` 适配（Duo 64M 按 `cvitek,cv180x-sd`） |
| 平台名 | `duo64` | `duo256` |
| 推荐官方镜像 | **V1 SDK**（如 `milkv-duo-sd-v1.1.4.img`；官方建议 64M 使用 V1）；V2 的 `milkv-duo-musl-riscv64-sd_v2.0.x.img` 也可启动 | **V2 SDK**（如 `milkv-duo256m-musl-riscv64-sd_v2.0.1.img`） |
| stock U-Boot 查找的 FIT 配置名 | V1：`config-cv1800b_milkv_duo_sd`；V2：`config-cv1800b_milkv_duo_musl_riscv64_sd`（我们的 `boot.sd` 同时包含两个配置与各自 DTB，默认 V1） | `config-sg2002_milkv_duo256m_musl_riscv64_sd` |
| 串口 | UART0 `0x04140000`；pin16 TX / pin17 RX / pin18 GND，3.3V TTL，115200 8N1 | 同左；另有 pin35 Boot-Switch 短接 GND 会切到 ARM |
| USB 网卡 | DWC2 `0x04340000` + CV1800B USB2 PHY（`syscon+0x48`、时钟门控/复位与 SG2002 相同布局）；默认 CDC-NCM + DHCP | 同左（SG2002 DWC2/PHY） |
| 时间基准 | 25 MHz（CLINT `0x74000000`） | 25 MHz |
| 内核加载/入口 | FIT kernel load/entry `0x80200000`；`Image` 64 字节头位于 `0x80200000`，跳到 `_entry=0x80200040` | 同左 |

共同点：microSD 卡 > 1 GB；官方镜像分区为 p1 FAT32 128 MiB（bootable，含 `fip.bin` + `boot.sd`）和 p2 ext4 768 MiB（官方 Linux rootfs，本系统默认不挂载）。启动链为 BootROM → `fip.bin` 中的 FSBL → OpenSBI → U-Boot；stock U-Boot 启动时会从 p1 FAT 加载 `boot.sd` 并以 `bootm` 启动 FIT 里的内核（Duo 256M 的 SDK v2 U-Boot 默认 `bootcmd=run sdboot`；Duo 64M V1/V2 的具体命令名以固件环境为准）。我们的内核忽略 U-Boot 传入的 FDT（仅用于满足 `bootm` 流程），`sshd`/shell 的根文件系统默认是内嵌在 `Image` 里的 4 MiB RAM 文件系统（重启丢失）；若事先用 `tools/make_persistent_sd.py` 把 p2 写成合法 Vela FS，内核会通过 SDHCI 探测并改为持久化根盘；ext4 或任何校验失败的 p2 都会自动回退 RAM 盘。

### 2.2 构建产物（Duo 256M 与 Duo 64M）

```bash
# Milk-V Duo 256M（SG2002）
zig build duo-image -Dplatform=duo256 -Doptimize=ReleaseSafe

# Milk-V Duo 64M（CV1800B）；默认 CDC-NCM，可选 -Dduo-usb-net=rndis
zig build duo-image -Dplatform=duo64 -Doptimize=ReleaseSafe
```

| 产物目录 | `boot.sd`（官方启动流程使用） | 其他文件 |
|---|---|---|
| `zig-out/duo256/` | FIT 镜像，配置名 `config-sg2002_milkv_duo256m_musl_riscv64_sd`；**LZMA** 内核（`load/entry=0x80200000`、CRC32）内嵌官方 `tools/duo256m.dtb`（SHA-256）；约 338 KiB | `boot-ncm.sd`/`boot-rndis.sd`、`Image`（约 9.18 MiB）、`boot.scr`（仅支持 legacy script/`booti` 的 U-Boot）、`kernel.elf` |
| `zig-out/duo64/` | FIT 镜像，同时含 **V1** 配置 `config-cv1800b_milkv_duo_sd`（默认，`fdt-1`）与 **V2** 配置 `config-cv1800b_milkv_duo_musl_riscv64_sd`（`fdt-2`），共用 **LZMA** `kernel-1`；内嵌官方 V1.1.4/V2.0.1 DTB；约 357 KiB | `boot-ncm.sd`/`boot-rndis.sd`、`Image`（约 9.18 MiB）、`boot.scr`（V1 stock U-Boot 不支持，见下）、`kernel.elf` |

- 两个平台的 `Image` 都是 RISC-V Linux 风格平铺镜像：`0x80200000` 处 64 字节头（`code0 = jal x0,+64`、`RISCV\0\0\0` magic），入口 `0x80200040`，并含补零 BSS 与内嵌 4 MiB 根文件系统；`kernel.elf` 是同一内核 ELF，可 GDB 调试或 `bootelf`。
- **FIT 压缩必须用 LZMA**：官方 Duo 64M V1.1.4 的 U-Boot defconfig 为 `CONFIG_LZMA=y` 且 `# CONFIG_GZIP is not set`（V2 同样有 LZMA）；因此 `boot.sd` 的 `kernel-1` 使用与官方镜像相同格式的 LZMA（`LZMA_Alone`，props `0x5d`、dict `0x04000000`、未定长），已解压验证与 `Image` 完全一致。
- Duo 64M 的内核只管理到 `0x83f40000`（`kernel/platform.zig` 中 `phy_stop`），不触碰顶部 `0xc0000` 的 C906L FreeRTOS 区，也不触碰低区 `0x80000000` 起的 OpenSBI/FSBL 保留区（SDK memmap 512 KiB；DTB memreserve V1 512 KiB / V2 256 KiB）；内核自身结束于 `0x80b30340`，页分配器初始可管理 13,327 页（约 52.06 MiB；v1.0.0 为 0x80aae898 / 13,457 页）。
- Duo 256M 的 `phy_stop` 提升到 `0x8fe00000`（官方 DTB `memory@80000000` 的 254 MiB 边界），顶部 `0x8fe00000..0x90000000` 的 2 MiB `fast_image` 区不触碰；内核自身结束于 `0x80b30338`，页分配器初始可管理 62,159 页（约 242.81 MiB；v1.0.0 为 0x80aae888 / 62,289 页）。官方 DTB 里 `reserved-memory` 的 `cvifb`/`ion` 是 Linux 驱动的动态保留池描述，不是在启动前占用的固定物理区；本系统不运行这些驱动，固定保留区只有 `fast_image` 与低区 OpenSBI/FSBL。该 254 MiB 扩展尚未在 Duo 256M 实机验证。
- Duo 64M 的 USB PHY/时钟/复位寄存器布局与 SG2002 相同（依据主线 Linux `cv180x.dtsi` / `phy-cv1800-usb2.c` / `clk-cv1800.c`：`syscon+0x48`、`CLK_EN_1` bit28–31、`CLK_EN_2` bit0、`CLK_BYP_0` bit17/18 清 0 选 FPLL 分频即 1500MHz/12=125MHz、/125=12MHz；`RST_USB=11`、`RST_COMBO_PHY0=58` 为 Linux `reset-simple` **active-low**：写 0 断言、写 1 释放）；DWC2 FIFO/端点驱动与 NCM/RNDIS、DHCP、SSH 全部复用同一实现。

### 2.3 Duo 256M 烧录 / 启动步骤（官方推荐）

1. 准备 microSD 卡（> 1 GB），烧录官方 Duo 256M **RISC-V** 镜像（`milkv-duo256m-musl-riscv64-sd_v2.0.1.img` 或更新版本；不要短接 pin 35 Boot-Switch，保持 RISC-V 核启动，串口首行日志以 `C.` 开头）。
2. 在电脑上挂载 SD 卡第一个 FAT 分区，**备份**原有 `boot.sd` 和 `fip.bin`。
3. 用 `zig-out/duo256/boot.sd` 覆盖 FAT 分区中的 `boot.sd`（保留 `fip.bin` 不变）。
4. 插入 SD 卡、连接 USB-C（供电/数据）与可选串口，上电。U-Boot 的 `sdboot` 会自动加载我们的 `boot.sd`，串口应出现内核日志、`sshd: listening on port 22 (user root, password auth)` 和 `init: starting sh`。v1.1.0 Duo 256M 整卡镜像保留官方 ext4 p2（SDHCI 探测不匹配时安全回退到内嵌 4 MiB RAM 根文件系统）；如需自定义持久 p2 可用 `tools/make_persistent_sd.py` 生成（Duo 256M 持久路径尚未实机验证，见 [docs/PERSISTENT_SD.md](docs/PERSISTENT_SD.md)）。
5. USB 网络：官方 V1.1.2+ 使用 CDC-NCM + DHCP，本系统默认相同。Linux/macOS/Windows 10+ 免驱；主机应自动获得 `192.168.42.x` 地址，然后：

```bash
ping 192.168.42.1
ssh root@192.168.42.1        # 密码 milkv
```

如果主机没有自动获取地址（或使用 RNDIS 构建）：手动给主机 USB 网卡配置 `192.168.42.100/24`（无网关）即可：

```bash
# Linux 示例，接口名以 ip link 为准
sudo ip link set usb0 up
sudo ip addr add 192.168.42.100/24 dev usb0
ssh root@192.168.42.1
```

> **DHCP 说明**：内核在 UDP 67 端口实现精简 DHCP 服务器：OFFER/ACK 地址池 `192.168.42.2–192.168.42.242`（按客户端 MAC 确定性分配），租期 1 小时，广播地址 192.168.42.255；与官方 dnsmasq 配置一致，不下发路由器/DNS 选项。

若自动启动失败，可在 U-Boot 串口命令行手动重跑同一 FIT 启动（`0x81400000` 即官方 `uImage_addr`，分区号可用 `mmc list` / `part list mmc 0` 确认）：

```text
mmc dev 0
fatload mmc 0:1 0x81400000 boot.sd
bootm 0x81400000#config-sg2002_milkv_duo256m_musl_riscv64_sd
```

`Image`/`boot.scr` 仅用于其他支持 `booti`/legacy script 的 U-Boot 构建（stock SDK v2 默认走 FIT）；更详细的 Duo 256M 硬件与排查见 [docs/DUO256.md](docs/DUO256.md)。

### 2.4 Duo 64M 烧录 / 启动步骤（CV1800B）

1. 准备 microSD 卡（> 1 GB），烧录官方 **Duo 64M RISC-V** 镜像或直接使用 v1.1.0 Release 整卡镜像（推荐持久化镜像 `vela-duo64-v1.1.0.img.zip`；保留官方 p2 用 `vela-duo64-v1.1.0-ramdisk.img.zip`）。官方文档建议 64M 使用 **V1 SDK** 镜像（如 `milkv-duo-sd-v1.1.4.img`）；也可使用 V2 SDK 的 `milkv-duo-musl-riscv64-sd_v2.0.x.img`。Duo 64M（CV1800B）没有 Cortex-A53，也不涉及 pin 35 的 RISC-V/ARM 切换。
2. 挂载 SD 卡 p1 FAT 分区，**备份**原有 `boot.sd` 与 `fip.bin`。
3. 用 `zig-out/duo64/boot.sd` 覆盖 p1 的 `boot.sd`（保留 `fip.bin` 与 p2 rootfs 不变；v1.1.0 整卡镜像验证组合使用 `fip.bin` SHA-256 `00efa063...`）。这个 FIT 同时包含 V1 与 V2 两个配置名及对应官方 DTB；stock U-Boot 无论按默认配置还是按 `config-cv1800b_milkv_duo_sd` / `config-cv1800b_milkv_duo_musl_riscv64_sd` 查找都能命中。
4. 插卡上电（USB-C 供电/数据；可选串口：pin16 TX→白线、pin17 RX→绿线、pin18 GND→黑线，3.3V TTL，115200 8N1）。stock U-Boot 应自动加载我们的 FIT，串口出现内核日志、`DWC2 NCM gadget initialized ...`、`sshd: listening on port 22 (user root, password auth)` 与 `init: starting sh`。使用官方 ext4 p2（或 ramdisk 整卡镜像）时 SDHCI 探测会拒绝并回退 RAM 根盘；v1.1.0 Duo 64M 持久化整卡镜像已预置 Vela p2，启动后 `df` 应显示 `sd0`（自定义持久镜像工具见 [docs/PERSISTENT_SD.md](docs/PERSISTENT_SD.md)）。
5. USB 网络与 Duo 256M 相同：默认 CDC-NCM + DHCP，板端 `192.168.42.1/24`，主机自动获得 `192.168.42.2–242` 地址，然后：

```bash
ping 192.168.42.1
ssh root@192.168.42.1        # 密码 milkv
```

若主机未自动获取地址，手动配置主机 USB 网卡为 `192.168.42.100/24`（无网关）后再 `ssh root@192.168.42.1`。也可用 `-Dduo-usb-net=rndis` 构建 RNDIS 版本（`zig-out/duo64/boot-rndis.sd`，重命名为 `boot.sd` 覆盖）。

- **内存布局注意**：CV1800B 的 64 MiB DRAM 顶部 `0x83f40000..0x84000000`（`0xc0000`）是第二颗 C906L 的 FreeRTOS `fast_image` 保留区；`phy_stop=0x83f40000` 已将其排除。不要把 `phy_stop` 改到 `0x84000000`，否则页分配器可能覆盖 RTOS 区。
- 若自动启动失败，可在 U-Boot 串口命令行手动加载同一 FIT（`0x81400000` 为官方 `uImage_addr`）：

  ```text
  mmc dev 0
  fatload mmc 0:1 0x81400000 boot.sd
  bootm 0x81400000#config-cv1800b_milkv_duo_sd          # V1 SDK
  bootm 0x81400000#config-cv1800b_milkv_duo_musl_riscv64_sd  # V2 SDK
  ```

  注意：Duo 64M 的 stock V1.1.4 U-Boot 同时禁用了 `CONFIG_CMD_BOOTI`、`CONFIG_LEGACY_IMAGE_FORMAT` 与 `CONFIG_CMD_SOURCE`，因此 `Image`/`boot.scr` 不能在该固件上作为备用启动方式（仅用于其他/自定义 U-Boot 或调试）；正式备用路径就是上面的 FIT `bootm`。详细硬件依据与验证清单见 [docs/DUO64.md](docs/DUO64.md)。

### 2.5 USB 网络模式：NCM（默认）与 RNDIS（可选，两款 Duo 通用）

```bash
# 默认：CDC-NCM（与官方 V1.1.2+ 镜像一致，主机免驱）
zig build duo-image -Dplatform=duo64  -Doptimize=ReleaseSafe
zig build duo-image -Dplatform=duo256 -Doptimize=ReleaseSafe

# 可选：RNDIS（面向旧版固件习惯 / 特定主机驱动）
zig build duo-image -Dplatform=duo64  -Doptimize=ReleaseSafe -Dduo-usb-net=rndis
zig build duo-image -Dplatform=duo256 -Doptimize=ReleaseSafe -Dduo-usb-net=rndis
# 生成 boot.sd 与 boot-rndis.sd；将 boot-rndis.sd 重命名为 boot.sd 覆盖使用
```

- **NCM 模式（默认，VID:PID `0525:A4A1`）**：描述符按 Linux `f_ncm`：IAD `02/0D/00`，控制接口 `02/0D/00` + Header/Union/Ethernet/NCM 功能描述符，数据接口 altsetting 0/1（Bulk IN 0x82 / Bulk OUT 0x02，高速 512 / 全速 64 字节），中断通知端点 0x81（16 字节；32ms，bInterval HS=9/FS=32）；数据路径为 NTB16、无 CRC、单帧/次；支持 `GET_NTB_PARAMETERS`、`GET/SET_NTB_FORMAT`、`GET/SET_NTB_INPUT_SIZE`、`GET_MAX_DATAGRAM_SIZE`、`GET_NET_ADDRESS`、`SET_ETHERNET_PACKET_FILTER` 等控制请求。NCM 能力位为 `ETH_FILTER`（不声明 CRC_MODE），`iMACAddress` 使用与板端不同的主机侧 MAC `02:52:4e:44:53:02`（板端 `02:52:4e:44:53:01`）。标准 `SET_INTERFACE`（bRequest `0x0B`）切到数据接口 alt 1 后启用 bulk 端点并通过 EP1 发送 `SPEED_CHANGE` 与 `NETWORK_CONNECTION(wValue=1)`；在配置完成后与 alt 0 期间也会周期性重发通知，避免 macOS 等待通知才能切 alt 1 的死锁。bulk IN 长度为 MPS 整数倍时追加 ZLP，配置/切 alt 时重置 D0PID。
- **RNDIS 模式（可选，VID:PID `0525:A4A2`）**：CDC-ACM/RNDIS 描述符与 RNDIS 1.0 控制/数据协议，同样使用 `192.168.42.1` + DHCP 服务器。Windows 可能需要按官方文档安装 RNDIS 驱动；Linux 由 `rndis_host` 自动绑定。
- 两种模式都使用板端固定 IP `192.168.42.1/24`（官方 `usb-ncm.sh`/`usb-rndis.sh` 的 `ifconfig usb0 192.168.42.1`），不使用早期固件的 `.129` 静态地址；主机通过内核 DHCP 服务自动获取 `.2–.242`。

### 2.6 硬件验证状态（重要）

> **Milk-V Duo 64M（CV1800B）——已实机验证（2026-12-26/27）**：
> - stock U-Boot FIT 启动（V1 配置路径）、S-mode/定时器、蓝灯约 1 Hz 心跳；
> - DWC2 USB 高速枚举、macOS 原生 AppleUSBNCM、`SET_INTERFACE` alt 1、NCM 通知/控制请求、DHCP 自动地址（macOS 获得 `192.168.42.101`）、SSH `root@192.168.42.1`（密码 `milkv`）登录与 exec 命令；
> - **SDHCI p2 持久根盘**（v1.1.0 Duo64 持久化整卡镜像）：`df` 显示 `sd0`（786432 块 / 4096 inode）、首次只读启动不写卡、写入文件后拔插 USB-C 断电重启仍存在、删除后空间回收；`usertests writebig` 600 块双级间接文件读写/删除无块泄漏；`vela-httpd` 在实机通过 SSH 隧道验证 `/health` 与 `/api/status`（`kind: sd0`）；
> - 尚未在实机覆盖：串口 UART0 日志、Linux/Windows 主机、RNDIS、PTY 行编辑/补全、SSH rekey/端口转发/SFTP/legacy SCP、`vela-top`/`vela-ed` 交互（这些由 QEMU/主机回归覆盖，见第 7 节）。
>
> **Milk-V Duo 256M（SG2002）——尚未实机验证**：
> - 与 Duo 64M 共用内核、DWC2/USB-NCM、DHCP 与 SSH 实现；构建产物已通过 FIT/LZMA/DTB 与整卡镜像结构校验，但 DWC2 寄存器路径、SG2002 UART0、官方 SDK v2 U-Boot 实际启动、254 MiB 内存边界与 CV181x SDHCI 配置仍需在真实 Duo 256M 上确认；
> - 首次使用请保留官方原卡/原镜像，并按 [docs/DUO256.md](docs/DUO256.md) 排查。
>
> **存储/内存/文件系统能力**：
> - **SDHCI 持久化根文件系统**：Duo 64M 已实机验证（见上）；Duo 256M 使用 CV181x pad 偏移，尚未实机验证。官方 ext4 p2（或任意校验失败的 p2）会安全回退内嵌 4 MiB RAM 盘。
> - **Duo 256M 254 MiB 内存扩展**（`phy_stop=0x8fe00000`，保留顶部 2 MiB `fast_image`）：构建/边界校验通过，尚未实机运行；Duo 64M 的 `phy_stop` 保持 `0x83f40000`。
> - **文件系统 v2**（68 字节 `dinode`/15 inodes per block、双级间接、128 块日志/160 块缓存、事务串行化）：已在 QEMU 全平台与 Duo 64M 实机（`usertests writebig`）验证；不兼容旧版 layout，SD 卡自定义持久 p2 需用当前 `tools/make_persistent_sd.py` 生成。
>
> 共享软件路径已通过 QEMU 验证：`qemu`、`qemu-sbi`、`qemu-ramdisk`（含 OpenSBI S-mode、SBI 定时器、轮询控制台、内嵌 ramdisk、virtio-net）的 Debug 与 ReleaseSafe 均通过 `tools/test-qemu.sh` 15 组端到端测试与 `usertests -q`；768 MiB 文件系统另验证只读首启、断电重启持久化、日志回放与 `usertests bigdisk` 9000 块跨位图回收；NCM/RNDIS/DHCP、`sdprobe`（5 组）单元测试与 `ssh-host-test` 通过。

---

## 3. 平台矩阵

| `-Dplatform=` | 启动方式 | 控制台 | 磁盘 | 网卡 | 用途 / 状态 |
|---|---|---|---|---|---|
| `qemu`（默认） | QEMU M-mode `-bios none` | PLIC + 16550 中断 | virtio-blk | virtio-net（MMIO v2） | 最快回归测试；已通过全部脚本测试 |
| `qemu-sbi` | OpenSBI → S-mode 0x80200000 | 10 ms 轮询 16550 | virtio-blk（轮询） | virtio-net | 验证 S-mode / SBI 定时器 / 轮询路径；已测试 |
| `qemu-ramdisk` | OpenSBI → S-mode 0x80200000 | 同 `qemu-sbi` | **内嵌 fs.img** | virtio-net | 与 Duo 最接近的软件路径；已测试 |
| `duo64` | U-Boot `bootm boot.sd` (FIT) → S-mode 0x80200000 | DW-APB UART0 轮询 | 内嵌 4 MiB ramfs 回退；SDHCI p2 持久 FS（768 MiB，**已实机验证**） | DWC2：默认 CDC-NCM，`-Dduo-usb-net=rndis` 可切换 | Milk-V Duo（CV1800B，64 MiB / 管理到 `0x83f40000`）；**已实机验证 NCM/DHCP/SSH、SDHCI p2 持久根盘与 vela-httpd；串口、RNDIS 未实机验证** |
| `duo256` | U-Boot `bootm boot.sd` (FIT) → S-mode 0x80200000 | DW-APB UART0 轮询 | 同上（SDHCI 使用 CV181x pad 配置） | DWC2：默认 CDC-NCM，`-Dduo-usb-net=rndis` 可切换 | Milk-V Duo 256M（SG2002，256 MiB / 管理到 `0x8fe00000`）；**编译 + 协议单测 + FIT/镜像校验，尚未实机验证** |

常用构建选项：

- `-Doptimize=ReleaseSafe|ReleaseFast|ReleaseSmall|Debug`
- `-Dlog-level=info|debug|warn|error`
- `-Dssh-port=2222`（`zig build qemu` 的 hostfwd 端口）
- `-Dopensbi=/path/to/fw_dynamic.bin`（S-mode QEMU 平台 OpenSBI 固件）
- `-Dqemu=/path/to/qemu-system-riscv64`
- `-Dduo-usb-net=ncm|rndis`（Duo 64M/256M 共用的 USB gadget 网络功能，默认 `ncm`）

---

## 4. 常用命令与 Shell

### 4.1 新增用户命令

| 命令 | 说明 |
|---|---|
| `top [-n count]` | 进程/内存/CPU 总览；`count=0` 持续刷新，默认刷新 5 次后退出。显示 uptime、CPU 数、进程数、内存、整体 CPU 占用、按 CPU% 排序的进程表（PID/PPID/状态/CPU%/CPU 时间/内存/命令） |
| `ps` | 进程表快照（PID、PPID、状态、虚拟内存 KB、CPU 时间、命令名） |
| `free` | 物理内存总/已用/空闲（KB 与页数）、进程数、CPU 数、tick 说明 |
| `df` | 根文件系统 1K 块总量/已用/可用/使用率，以及 inode 总量/已用/空闲；第一列显示 `sd0`（SDHCI 持久根盘）或 `ramfs`（内嵌 RAM 回退；QEMU virtio 下同样显示 `ramfs` 标签） |
| `uname [-a\|-s\|-n\|-r\|-m]` | `vela vela 1.0 riscv64` |
| `uptime` | 运行时长（格式化 `HH:MM:SS` 与秒/tick 计数） |
| `sleep seconds...` | 休眠指定秒数（1 秒 = 100 个 10 ms tick） |
| `clear` | 发送 ANSI 清屏序列（同时提供 shell 内建 `clear`） |
| `touch file...` | 创建空文件/更新时间戳语义（xv6 无时间戳，等价创建） |
| `cp src dst` | 复制文件 |
| `whoami` / `hostname` | 输出 `root` / `vela` |

原有 `ls`、`cat`、`echo`、`grep`、`wc`、`mkdir`、`rm`、`ln`、`kill` 等继续可用。

`vela-httpd` 为原生 HTTP/1.1 示例服务（无 libc/无堆，4 并发客户端、4 KiB 请求上限、5 s 超时；端点 `/`、`/health`、`/api/status`、`/favicon.ico`）。可用 `zig build httpd` 构建后通过 `scp` 部署，亦已包含在 Duo 64M v1.1.0 持久化 p2 镜像中；默认不自动启动，无认证/TLS，仅应在可信网络使用。

### 4.2 Shell 体验（`user/sh.c`）

- 提示符显示用户、主机与当前逻辑路径：`root@vela:/path# `（`cd` 后实时更新），兼容旧测试的提示符格式。
- **PTY 行编辑**：主 shell 在终端上通过 `ioctl(TCGETS/TCSETS)` 切换 raw 模式（关闭 canonical/ECHO/ISIG），实现 ANSI 光标重绘；支持 Left/Right、Home/End、Ctrl-A/E/B/F、Ctrl-U/K/W/L、Backspace/Delete、UTF-8 多字节删除、Ctrl-C 中断前台子进程、Tab 命令/路径补全、上下键历史，以及 `!!`、`!N` 历史展开。
- **非 PTY 回退**：串口 console、管道与 `sh -c` 仍按行读取并保留约定提示符，不依赖 raw 终端。
- **语法与展开**：单/双引号与反斜杠转义、`$VAR`/`${VAR}`/`$?`/`$$`/`~`、独立赋值、`;`、`&&`、`||`、`|`、`&`、子 shell `()`；重定向 `<`、`>`、`>>`、`2>`、`2>>`、`2>&1`，以及 `/dev/null`（major 2）。
- **别名与内建**：`alias`/`unalias` 跨命令生效；内建 `cd [dir]`（无参数回 `/`，`cd -` 回上一个目录并打印路径）、`pwd`、`exit`/`logout`、`clear`、`help`、`history`、`true`、`false`、`echo`、`export`、`unset`、`env`、`set`、`alias`、`unalias`、`wait`；`sh -c "..."` 支持内建与语法。子进程退出码通过 `wait`/`$?` 与 SSH `exit-status` 正确传播。
- 任意目录下查找命令：当前目录执行失败时自动回退到 `/` 查找系统程序；错误提示为 `sh: xxx: not found`、`cd: xxx: no such directory` 等。
- 用户侧 `printf` 支持 `-`/`0`/`+`/`#`、字段宽度、字符串/整数精度、`l`/`ll`/`z` 长度修饰与 `d i u x X o p c s %`（`ps/top/free/df` 列对齐依赖此实现）。

---

## 5. SSH 服务说明

- 实现：`user/sshlib.zig`（通用 `Server(comptime Sys)` 协议库：传输/加密/认证/通道/rekey/SFTP/端口转发）、`user/sshd.zig`（Vela 系统调用后端、PTY/管道 shell 子进程与生命周期）、`user/scp.c`（legacy SCP 远程端 `scp -t`/`scp -f`）、`tools/ssh_host_test.zig` + `tools/host_sys.c`（主机原生协议测试服务）。
- 算法与认证：
  - 密钥交换：`curve25519-sha256`、`curve25519-sha256@libssh.org`
  - 主机密钥：`ssh-ed25519`（固定种子 `HOST_KEY_SEED`，演示用）
  - 加密/MAC/压缩：`aes128-ctr`、`hmac-sha2-256`、`none`
  - 认证：仅 `password`，用户 `root`，默认密码 `milkv`（与官方 Milk-V 镜像一致）；用户名/密码与 MAC 使用常量时间比较，单连接失败 6 次后发送 `SSH_MSG_DISCONNECT` 并关闭连接
  - 并发模型：父进程持监听 socket 并预派生 **6 个持久 worker**（prefork pool，backlog 8），worker 各自拥有独立 `Server` 状态与 fd 表，通过内核 `accept` 竞争连接；每个 worker 一次处理一个连接，连接结束后 `reset()` 复用。worker 异常退出/崩溃由父进程 `wait` 回收并立即补建；内核 socket 表扩至 32 项、accept 队列 8。
- 支持：
  - `ssh root@host 'command'`（`exec`，经 `sh -c` 执行）；非 pty 时 stdin/stdout 使用内核管道，`cat` 等大输入/输出不阻塞协议循环
  - 交互式 `ssh root@host`（`pty-req` + `shell`）：内核 PTY master 由 `sshd` 非阻塞驱动（`FIONBIO` + `poll(POLLIN/POLLOUT)`），slave 交给 `sh`；shell raw 行编辑/补全/历史如上；PTY 输出做 `LF`→`CRLF`（ONLCR）转换，窗口变更 `window-change` 同步 `TIOCSWINSZ`
  - 客户端发起 rekey（如 `ssh -o RekeyLimit=16K`）与服务端在 1 MiB 阈值触发的 rekey；rekey 期间到达的普通包缓冲（≤64 KiB）并在 NEWKEYS 后处理，序号跨 NEWKEYS 继续递增
  - `sftp` 子系统（SFTP v3）：`pwd`/`ls`/`mkdir`/`cd`/`put`/`get`/`rename`/`rm`/`rmdir`/`quit` 等；现代 OpenSSH `scp` 默认走该路径并校验字节一致
  - legacy `scp -O`：远程命令由内置 `/scp` 处理，支持普通文件与 `-r` 递归目录上传/下载（字节一致）；文件名归一为单路径分量，拒绝 `..`/绝对路径/嵌套过深
  - TCP 端口转发：`ssh -L`（`direct-tcpip`，仅接受 IPv4 字面量或 `localhost` 目标）与 `ssh -R`（`tcpip-forward`/`cancel-tcpip-forward`，最多 4 个监听端口，向客户端发 `forwarded-tcpip` 通道）
  - 通道窗口流控、`exit-status` 传播、EOF/CLOSE 清理；顺序重连（每次连接 `reset()` 清除状态）
- 限制：`sshd` 为 6-worker 有界并发池（空闲/慢速握手会话会占用 worker，6 个即可占满，之后连接在 backlog 8 中排队或超时）；每个连接只支持一个 session 通道；主机密钥固定公开、密码默认公开、无硬件 RNG；无 X11/agent/chroot/多用户/权限隔离；端口转发绑定所有接口且无 ACL/来源限制；SFTP 路径统一归一化到根 `/` 且最长 127 字节，最多 12 个打开句柄，`setstat/fsetstat` 对无法表示的元数据返回成功但不生效，不支持符号链接/硬链接/扩展属性；legacy SCP 不支持 `-p` 时间戳语义与跨目录路径（仅接受单路径分量）；没有 SFTP 传输限速/配额。详见 [SECURITY.md](SECURITY.md)。
- 修改默认密码：`user/sshd.zig` 的 `sshd_password`；修改主机密钥：`user/sshlib.zig` 的 `HOST_KEY_SEED`。

---

## 6. 架构与目录

```
SECURITY.md               威胁模型、安全边界与漏洞报告
build.zig                 统一构建：mkfs / 用户程序 / fs.img / 内核 / FIT boot.sd / 测试
kernel/
  start.zig               M-mode 与 S-mode 入口、SBI 定时器封装
  main.zig                内核初始化、CPU 在线统计、调度启动
  platform.zig            编译期板级参数（QEMU / CV1800B / SG2002、内存边界、USB 网络模式）
  memlayout.zig           内存与 MMIO 布局
  trap.zig                陷阱/中断分发、定时 tick、CPU 计时与网络/USB/控制台轮询
  console.zig             行规程（256 字节输入缓冲）
  driver/
    uart.zig              16550A / DesignWare APB UART 自适应驱动
    plic.zig              QEMU PLIC（Duo 不使用）
    virtio.zig / virtio_disk.zig    QEMU 块设备
    virtio_net.zig        QEMU virtio-net（MMIO v2、MRG_RXBUF）
    nic.zig               网卡分发（virtio-net / DWC2）
    dwc2_rndis.zig        CV1800B/SG2002 DWC2 设备控制器 + CDC-NCM 或 RNDIS gadget
    disk.zig / ramdisk.zig 块设备分发（virtio / 可选 SDHCI p2 / 内嵌 ramdisk 回退）
    sdhci.zig             CV180x/CV181x SDHCI PIO 驱动（4-bit 单块传输，带超时与回退）
  null_dev.zig           `/dev/null` 字符设备（major 2）
  tty.zig                PTY/终端行规程、termios ioctl、非阻塞 master 写、poll
  net/
    net.zig               ARP / IPv4 / ICMP / UDP / TCP 服务端+主动连接 / 回环 / socket / shutdown / DHCP 接入
    dhcp.zig              DHCP 服务器（DISCOVER/OFFER、REQUEST/ACK/NAK、INFORM；含单测）
    ncm.zig               CDC-NCM NTB16 组帧/解析（含单测）
    rndis.zig             RNDIS 控制消息与数据包编解码（含单测）
  memory/                 Sv39 页表、物理页分配器（含统计）
  process/                进程/调度/ELF/每进程 10 ms CPU tick 统计
  fs/                     xv6 日志文件系统（128 块日志、双级间接、68B dinode）、sdprobe 探测校验、FsInfo
  sys/                    系统调用（文件、进程、网络 socket/poll、meminfo/procinfo/fsinfo）
  lock/                   自旋锁、睡眠锁
lang/
  velac/                 VelaLang 编译器源码（vendored from riscv-vela-os/vela-lang）
  examples/              hello.vl / fib.vl / copy.vl / langtest.vl（打包进 fs.img）
user/
  sshd.zig / sshlib.zig   SSH 服务端与通用协议库（rekey/SFTP/转发）
  scp.c                  legacy SCP 远程端（scp -t/-f）
  sh.c printf.c init.c ... 用户程序（sh 为 bash 风格行编辑/语法/别名/内建；init 创建 /dev/null）
  top.c ps.c free.c df.c uname.c uptime.c sleep.c clear.c touch.c cp.c whoami.c hostname.c
  vela_sys.zig / vela_alloc.zig  Vela 原生工具共享的 syscall ABI 与 sbrk 分配器
  vela-httpd.zig               原生 HTTP/1.1 服务器示例（`zig build httpd`，经 scp 部署；不默认打入 RAM fs.img，包含在 Duo64 v1.1.0 持久化 p2 镜像中）
  vela-top/              vela-top 原生移植（后端读取 meminfo/procinfo/fsinfo）
  vela-ed/               vela-ed 原生移植（PTY 终端、rename 原子保存）
tools/
  test-qemu.sh           QEMU 端到端 SSH/命令/Shell 测试
  make_persistent_sd.py  生成 768 MiB 持久 Vela FS 或替换整卡镜像的 p2（不改 MBR/p1）
  ssh_host_test.zig / host_sys.c  主机原生 SSH 协议测试服务（同一份 sshlib）
  mkimage_riscv.py       生成 RISC-V Image、U-Boot FIT `boot.sd`、U-Boot `boot.scr`
  duo256m.dtb            从官方 v2.0.1 boot.sd 提取的 Duo 256M 设备树（供 FIT/bootm）
  duo64-v1.dtb           从官方 V1.1.4 boot.sd 提取的 Duo 64M 设备树（V1 FIT 配置）
  duo64-v2.dtb           从官方 V2.0.1 boot.sd 提取的 Duo 64M 设备树（V2 FIT 配置）
  boot.cmd               手动 booti 脚本源（仅支持 legacy script 的 U-Boot；stock Duo V1 不支持）
docs/
  OFFICIAL_COMPLIANCE.md 对照官方文档的逐项合规排查与差异说明
  DUO64.md               Duo 64M（CV1800B）硬件差异、内存边界、启动链、USB 网络、调试清单
  DUO256.md              Duo 256M 硬件细节、启动链、USB 网络、调试清单
  PERSISTENT_SD.md       可选 SDHCI p2 持久根文件系统：生成/烧录/布局/安全/验证清单
  ARCHITECTURE.md        内核/网络/DHCP/NCM/SSH/文件系统设计与数据流
mkfs/                    文件系统镜像生成器（按 basename 处理任意路径；支持 VELA_MKFS_SIZE/INODES）
```

新增系统调用（相对 xv6）：

| 编号 | 名称 | 说明 |
|---|---|---|
| 22 | `socket(domain, type, proto)` | `AF_INET=2`, `SOCK_STREAM=1`, `proto=0`，返回 fd |
| 23 | `bind(fd, port)` | 绑定本地 TCP 端口 |
| 24 | `listen(fd, backlog)` | 进入监听状态（仅服务端） |
| 25 | `accept(fd)` | 阻塞接受连接，返回新 fd |
| 26 | `poll(fds, nfds, timeout_ticks)` | 精简 `poll`（`POLLIN/POLLOUT/POLLHUP/POLLERR`，支持 socket/pipe/tty），超时单位为 10 ms tick，`-1` 永久 |
| 27 | `meminfo(struct meminfo *)` | 物理页总数/空闲、uptime tick、在线 CPU 数、进程数 |
| 28 | `procinfo(struct procinfo *buf, int max)` | 进程表快照，返回存活条目总数 |
| 29 | `fsinfo(struct fsinfo *)` | 文件系统块/inode 总量与空闲统计 |
| 30 | `pty(fds[2])` | 创建 PTY 对（master/slave fd） |
| 31 | `ioctl(fd, request, arg)` | 精简 `TIOCGWINSZ/TIOCSWINSZ/TCGETS/TCSETS/TIOCGPGRP/TIOCSPGRP/FIONBIO`（FIONBIO 可作用于 pipe/tty master） |
| 32 | `connect(fd, ipv4, port)` | TCP 主动连接（支持 `127/8` 回环到本机） |
| 33 | `rename(old, new)` | 同目录内原子重命名（普通文件/目录语义） |
| 34 | `lseek(fd, offset, whence)` | 文件随机读写偏移（`SEEK_SET/CUR/END`） |
| 35 | `shutdown(fd, how)` | 仅 `SHUT_WR=1`，发送 TCP FIN 并保留读方向 |

`read/write/close/dup/fork/exec` 对套接字、管道、文件同样适用；`sshd` 通过这些系统调用实现，不依赖 libc。

---

## 7. 验证情况

- **QEMU/SSH 端到端**：`tools/test-qemu.sh` 的 6 组组合（`qemu` / `qemu-sbi` / `qemu-ramdisk` × Debug / ReleaseSafe）全部通过 15 组测试：exec、交互 pty、连续/并发 SSH sessions（prefork worker 池）、常用命令、错误密码拒绝与重连、shell 语法/变量/重定向/`/dev/null`、PTY 行编辑/补全/别名/退出码、现代 SFTP `scp` + `sftp` 批处理、legacy `scp -O` 文件/递归、客户端 RekeyLimit 与服务端 >1 MiB rekey、`ssh -L`/`ssh -R`、`vela-top`/`vela-ed` 渲染与保存。另手工验证 6 路并发 SSH 会话，以及 kill 一个 worker 后父进程日志 `sshd: worker ... exited; restarting` 且新连接正常。
- **文件系统/进程回归**：xv6 `usertests -q` 在 Debug 与 ReleaseSafe 的 `qemu`/`qemu-ramdisk` 构建均 **ALL TESTS PASSED**（含 `ptytest`、`renamelseektest`、`loopbacktest`、`bigargtest` 等）；768 MiB 镜像另验证首启只读哈希不变、断电重启持久化、日志回放与 `usertests bigdisk`（9000 块跨位图分配/删除回收）。
- **单元/主机测试**：`zig build ssh-host-test` 通过，主机原生服务用 OpenSSH 实测 exec 与 SFTP `scp`；`zig test kernel/net/rndis.zig`、`ncm.zig`、`dhcp.zig` 通过；`zig test kernel/fs/sdprobe.zig` 5 组测试（MBR/超级块/日志头/位图/根 inode/根目录）通过。
- **原生工具与 HTTP**：`user/vela-top`（约 101 KiB）与 `user/vela-ed`（约 145 KiB）为 `ReleaseSafe`、stripped、soft-float RISC-V ELF，打包进默认 `fs.img`；`vela-httpd`（约 41 KiB）通过 `zig build httpd` 构建，端点/错误码/并发/超时测试通过并部署验证于 Duo64 持久化根盘（`/health`、`/api/status` 返回 `kind: sd0`）。
- **FIT/整卡资产**：`zig build duo-image -Dplatform=duo64/duo256 -Doptimize=ReleaseSafe` 构建通过；Release 资产使用同一提交构建的 `boot.sd`（Duo64 368,416 B / Duo256 348,680 B）以及与官方基础镜像/已验证 `fip.bin` 组合的整卡镜像，并生成 `SHA256SUMS`。`v1.0.0` Release 资产保持不变。
- **实机验证状态**：Duo 64M 已实机验证 FIT 启动、LED 心跳、CDC-NCM/DHCP、SSH、`vela-httpd` 与 SDHCI p2 持久根盘（读写、断电持久化、`usertests writebig`）；Duo 256M 尚未实机验证。Duo 64M 的 PTY 行编辑、SSH rekey/端口转发/SFTP/legacy SCP、`vela-top`/`vela-ed` 交互及 RNDIS/串口/Linux/Windows 主机仍待实机覆盖（已有 QEMU/主机回归）。

---

## 8. 限制与安全

- **仅演示用途**：固定 SSH 主机密钥、公开默认密码 `milkv`、无硬件 RNG、无审计日志、无 chroot/权限隔离、无 ASLR/栈保护。`sshd` 虽以 `ReleaseSafe` 编译并带边界检查、常量时间比较、6 次认证失败断开，rekey 也只更换会话密钥，不改变固定主机密钥与静态密码；端口转发监听所有接口且无 ACL，SFTP/SCP 以 root 读写整个根文件系统。不能替代可信网络边界，详见 [SECURITY.md](SECURITY.md)。
- **并发 sshd 资源边界**：`sshd` 为 6 个持久 worker 的有界并发池，每个 worker 同时只处理一个连接；6 个空闲/慢速握手会话即可占满池，后续连接在 backlog 8 中排队或被丢弃（无每连接握手超时/连接数配额）。每个连接仍只支持一个 session 通道；SFTP 元数据修改仅返回成功不生效、无符号链接/配额/限速；legacy SCP 文件名限单路径分量且目录深度 ≤8；单连接同时打开的 SFTP 句柄最多 12 个。worker 崩溃会被父进程重启，但该连接及其子任务会中断。
- **QEMU slirp `hostfwd`**：极快速连续重连（毫秒级）可能触发 slirp 端口回收延迟；`tools/test-qemu.sh` 在独立连接间保留 1 秒间隔，并用独立的 setsid 进程组清理后台 `ssh -L/-R`，真实 USB 网卡不经过 slirp。
- **原生工具边界**：`vela-top` 仅基于 `meminfo/procinfo/fsinfo` 采样，CPU 占用由 10 ms tick 近似、多核显示为系统平均，不提供 loadavg、网络吞吐、磁盘 I/O 字节计数、GPU/温度等面板；`vela-ed` 为单文件终端编辑器（核心 Vim 风格模态编辑、语法高亮、撤销、Unicode、`:w`/`:q`/`:wq` 等，无需 libc），不提供完整 Vim 插件/外部命令/多窗口。二者为 3 页用户栈与软件浮点编译（内核不启用/保存用户 FPU），内存分配通过 `sbrk` 空闲链表；受 3 页栈限制，避免在栈上放大数组（已移到模块全局）。
- **根文件系统**：默认构建/Duo 256M/ramdisk 镜像使用内嵌 4 MiB RAM 盘，重启后修改丢失（`ramdisk` 约 4 MiB BSS + 4 MiB rodata）。v1.1.0 Duo 64M 持久化整卡镜像预置 768 MiB p2 Vela 文件系统（4096 inode、单文件上限约 64 MiB，首启只读、写入持久化）；该 p2 无加密/权限隔离/fsck，挂载期间拔卡/介质错误会 panic，挂载前校验不是完整 fsck，详见 [docs/PERSISTENT_SD.md](docs/PERSISTENT_SD.md)。Duo 256M 的 SDHCI 持久化路径尚未实机验证。
- **`vela-httpd` 示例**：无认证、无 TLS、无限速/配额，默认不自动启动；包含在 Duo64 持久化镜像中仅作为工具示例，启动前请确认网络可信，不要暴露到不可信网络。
- **CPU 核数限制**：Duo 64M 的第二颗 C906L 运行 vendor FreeRTOS（`fast_image`），Duo 256M 的另一核是 ARM Cortex-A53；本系统在真实板卡上只使用主 C906（hart 0），QEMU M-mode 通过 `-smp 3` 支持多 hart 调度；可用内存：Duo 64M 初始约 52.06 MiB、Duo 256M 初始约 242.81 MiB，QEMU 128 MiB。
- **网络子集**：无 DHCP 客户端、无路由转发/NAT、无 IP 分片/乱序重组、无 UDP socket API（UDP 仅用于内核 DHCP 服务器）、无窗口缩放、无拥塞控制；TCP 校验和/长度异常包丢弃，无 SACK/时间戳等扩展；回环仅将 `127/8` 归一为本机地址，端口转发目标限制为 IPv4 字面量或 `localhost`。
- **官方差异**：本系统不运行官方 Linux rootfs/内核，仅替换 `boot.sd` 并复用官方 FSBL/OpenSBI/U-Boot；详见 [docs/OFFICIAL_COMPLIANCE.md](docs/OFFICIAL_COMPLIANCE.md)。

---

## 9. 致谢与许可

- 本项目基于 [Sped0n/zv6](https://github.com/Sped0n/zv6)（MIT，xv6-riscv 的完整 Zig 重写）扩展而来，沿用了其内核骨架、C 用户程序与构建思路；上游 xv6 由 MIT 的 Frans Kaashoek、Robert Morris、Russ Cox 等人编写。
- 新增部分（板级支持、网络栈、DHCP、NCM/RNDIS/DWC2、socket、SSH 服务端、ramdisk、常用命令、FIT 工具与测试）同样以 MIT 许可发布，见 `LICENSE`。
- `tools/duo256m.dtb` 提取自 Milk-V 官方 Duo 256M SDK v2.0.1 镜像的 `boot.sd`；`tools/duo64-v1.dtb` 与 `tools/duo64-v2.dtb` 分别提取自官方 Duo 64M SDK V1.1.4 与 V2.0.1 镜像的 `boot.sd`（设备树源文件通常为 GPL-2.0 或 MIT 许可），仅用于满足 U-Boot `bootm` 对 FDT 的要求；内核不解析这些 DTB。
- 寄存器与协议细节参考了 Linux 主线内核（`drivers/usb/dwc2`、`drivers/phy/sophgo`、`drivers/clk/sophgo`、`drivers/usb/gadget/function/f_ncm.c`、`f_rndis.c`、`drivers/net/usb/cdc_ncm.c`、`rndis_host.c`、`drivers/mmc/host/sdhci.c`）、U-Boot 镜像格式、SDHCI 规范以及 OpenSSH/RFC 4251–4254、RFC 8731、RFC 2131 文档；SDHCI 的 CV180x/CV181x pad、PLL、vendor MSHC/PHY 初始化行为参考 vendor U-Boot 与公开的 xv6-milkv-duo 驱动实现（按寄存器/规范重写为 Zig，未复制 GPL 代码）。
