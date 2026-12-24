# xv6-zig：面向 Milk-V Duo 256M 的 RISC-V xv6 操作系统

用 Zig 实现的、基于 [xv6-riscv](https://github.com/mit-pdos/xv6-riscv) 架构的单内核操作系统：

- **目标平台**：Milk-V Duo 256M（Sophgo SG2002，T-Head C906，RV64GC，256 MB DRAM）+ QEMU `virt`（用于自动化测试与开发）
- **内核**：Zig 编写（S-mode 启动 / M-mode 测试启动、Sv39 虚拟内存、进程调度、陷阱、PLIC/SBI 定时器、日志文件系统、字符/管道/套接字文件）
- **网络**：内核内置精简 TCP/IP（Ethernet/ARP/IPv4/ICMP/TCP 服务端）+ socket 系统调用
- **SSH**：用户态 `sshd`，支持 OpenSSH 客户端密码登录、`exec` 与交互式 `pty`（`shell`）会话
- **连接方式**：
  - QEMU：virtio-net，`ssh -p 2222 root@127.0.0.1`
  - Duo 256M：USB-C **RNDIS** 网卡（DWC2 gadget），`ssh root@192.168.42.129`
- **默认凭据**：用户名 `root`，密码 `xv6`（在 `user/sshd.zig` 中修改）

> ⚠️ **安全提示**：这是一个教学/实验性质的操作系统。主机密钥是编译进内核的固定演示密钥（`HOST_KEY_SEED`），密码明文校验且不可修改（除非重新编译），没有 rekey、端口转发、SCP/SFTP；请勿暴露到不可信网络。详见 [限制与安全](#限制与安全)。

---

## 1. 快速开始（QEMU，已完整验证）

### 依赖

- Zig `0.17.0-dev.1099`（本项目在该版本上开发和验证；需要 `std.Io.Writer`、`std.crypto` 等新 API）
- `qemu-system-riscv64` 8.2+（QEMU `virt` 机器）
- `python3`、`perl`、`openssh-client`
- Linux 主机（脚本使用 bash；其他环境可手动执行等价命令）

### 构建并启动

```bash
zig build mkfs user image initcode kernel   # 构建 mkfs、用户程序（含 sshd）、fs.img、内核
zig build qemu                              # 启动 QEMU，串口是当前终端
```

在另一个终端连接 SSH（第一次会提示未知主机密钥，输入 `yes`）：

```bash
ssh -p 2222 root@127.0.0.1
# 密码: xv6
```

也可以直接执行单条命令：

```bash
ssh -p 2222 root@127.0.0.1 'ls; cat README'
```

串口控制台同样可用（`Ctrl-A x` 退出 QEMU）。

### 自动端到端测试

`tools/test-qemu.sh` 会重新构建、启动 QEMU、等待 `sshd` 就绪，并用真实的 OpenSSH 客户端验证 exec、交互式 pty、连续第二次连接：

```bash
tools/test-qemu.sh                                        # qemu 平台（M-mode + virtio-blk）
PLATFORM=qemu-sbi QEMU=/path/to/qemu-system-riscv64 \
  OPENSBI=/path/to/fw_dynamic.bin tools/test-qemu.sh      # OpenSBI S-mode + virtio-blk
PLATFORM=qemu-ramdisk QEMU=/path/to/qemu-system-riscv64 \
  OPENSBI=/path/to/fw_dynamic.bin tools/test-qemu.sh      # OpenSBI S-mode + 内嵌 ramdisk（与 Duo 软件路径最接近）
OPTIMIZE=ReleaseSafe tools/test-qemu.sh                   # 也可以测试 ReleaseSafe 构建
```

`ssh-host-test` 是原生主机上的 SSH 协议测试服务（与 xv6 共用 `user/sshlib.zig`）：

```bash
zig build ssh-host-test
./zig-out/bin/ssh-host-test          # 监听 127.0.0.1:2222，root/xv6
```

RNDIS 协议编解码单元测试：

```bash
zig test kernel/net/rndis.zig
```

---

## 2. Milk-V Duo 256M 构建与烧录

### 2.1 构建启动产物

```bash
zig build duo-image -Dplatform=duo256 -Doptimize=ReleaseSafe
```

产物在 `zig-out/duo/`：

| 文件 | 说明 |
|---|---|
| `Image` | U-Boot `booti` 使用的 RISC-V Linux 风格平铺镜像（0x80200000 处 64 字节头 + 内核 + 内嵌 4 MiB 根文件系统，BSS 已补零） |
| `kernel.elf` | 同一内核的 ELF（入口 `0x80200040`，也可用 `bootelf` 加载） |
| `boot.scr` | U-Boot 脚本镜像：加载 `Image` 并执行 `booti 0x80200000 ${fdtcontroladdr}` |

内核特性（`-Dplatform=duo256`）：

- **S-mode 启动**：由 Duo 官方 SD 卡启动链中的 FSBL → OpenSBI → U-Boot 加载；内核不触碰 M-mode CSR，定时器通过 SBI TIME 扩展（EECALL）设置
- **UART0**：`0x04140000`，Synopsys DesignWare APB UART（32 位寄存器、步长 4），保留 FSBL/U-Boot 配置的 115200 8N1，不重新编程波特率；控制台输入/输出由 10 ms 时钟节拍轮询驱动
- **根文件系统**：没有 virtio，`fs.img` 直接内嵌进内核（可写但**掉电丢失**）
- **网络**：SG2002 DWC2 USB 2.0 OTG（`0x04340000`）设备模式 + CDC-ACM/RNDIS gadget，板端固定 IP `192.168.42.129/24`，MAC `02:52:4e:44:53:01`
- **定时器**：SG2002 25 MHz timebase，10 ms tick（250000 周期）

### 2.2 在 SD 卡上启动

1. 准备一张能够正常启动 Duo 256M 的 SD 卡（保留官方/厂商镜像的引导链：FAT 引导分区中的 FSBL、OpenSBI、U-Boot `fip.bin` 等）。本项目**不替换** FSBL/OpenSBI/U-Boot。
2. 把 `zig-out/duo/Image` 和 `zig-out/duo/boot.scr` 复制到 SD 卡的 **FAT 引导分区**根目录。
3. 插入 SD 卡、连接 USB-C（供电/数据）和可选串口（UART0 115200 8N1），上电。
4. U-Boot 的默认启动脚本若支持 `boot.scr` 会自动执行；如果没有自动执行，在 U-Boot 串口命令行中手动运行：

```text
mmc dev 0
load mmc 0:1 0x80200000 Image
booti 0x80200000 ${fdtcontroladdr}
```

5. 串口应看到内核日志，随后出现 `init: starting sh` 和 `sshd: listening on port 22 (user root, password xv6)`。

> **说明**：不同批次/vendor U-Boot 的默认 `bootcmd` 与分区编号可能不同。如果 `mmc 0:1` 不存在，用 `mmc list` / `part list mmc 0` 确认 FAT 分区号后调整命令。设备树由 U-Boot 通过 `${fdtcontroladdr}` 传入，但当前内核不解析 FDT（板级参数全部编译期确定）。

### 2.3 通过 RNDIS 连接

Duo 256M 的 USB-C 口在设备模式下枚举为复合设备：CDC ACM 控制接口 + RNDIS 数据接口（`idVendor=0x0525 idProduct=0xA4A2`，与 Linux `g_ether` RNDIS 相同，Linux `rndis_host` 和 Windows 自带 RNDIS 驱动可识别）。板端 IP 固定为 `192.168.42.129/24`，**不运行 DHCP**，主机需手工配置同网段地址。

**Linux 主机：**

```bash
ip link                      # 查找新出现的 usb0/enx... 接口
sudo ip link set usb0 up
sudo ip addr add 192.168.42.100/24 dev usb0
ping 192.168.42.129
ssh root@192.168.42.129     # 密码 xv6
```

**Windows 主机：**

- 让系统安装 USB RNDIS 驱动（设备管理器中应出现 "Remote NDIS Compatible Device" / RNDIS 网卡）；
- 给该网卡配置 IPv4：`192.168.42.100`，掩码 `255.255.255.0`（无需网关）；
- `ssh root@192.168.42.129`。Windows 的默认 OpenSSH 客户端可能默认禁用 `ssh-ed25519`/`aes128-ctr` 之外的旧算法；若协商失败可通过 `ssh -o KexAlgorithms=curve25519-sha256 -o Ciphers=aes128-ctr -o MACs=hmac-sha2-256 root@192.168.42.129` 显式指定。

**macOS**：系统不自带 RNDIS 驱动，通常无法直接使用（可尝试第三方 RNDIS 驱动），不保证可用。

**硬件验证状态（重要）**：

> 本仓库在开发环境中**没有物理 Duo 256M 硬件**，因此以下部分只完成了代码实现/编译与协议层单元测试，**尚未在真实板卡上验证**：
> - DWC2 寄存器级 gadget 驱动、USB PHY/时钟/复位初始化序列、EP0 枚举状态机
> - SG2002 上 32 位 DW-APB UART 的实际控制台交互（已按 TRM/DTS 实现，QEMU 无法模拟该地址）
> - RNDIS 在 Linux/Windows 主机上的实际枚举与吞吐
>
> 已通过 QEMU 验证的是与之共享的软件路径：`qemu-ramdisk`（OpenSBI S-mode + SBI 定时器 + 轮询控制台 + 内嵌 ramdisk + virtio-net + SSH）、RNDIS 消息编解码单元测试、SSH 协议主机测试。如果硬件启动遇到问题，请参考 [docs/DUO256.md](docs/DUO256.md) 的调试清单。

---

## 3. 平台矩阵

| `-Dplatform=` | 启动方式 | 控制台 | 磁盘 | 网卡 | 用途 / 状态 |
|---|---|---|---|---|---|
| `qemu`（默认） | QEMU M-mode `-bios none` | PLIC + 16550 中断 | virtio-blk | virtio-net (MMIO v2) | 最快回归测试；已通过全部脚本测试 |
| `qemu-sbi` | OpenSBI → S-mode 0x80200000 | 10 ms 轮询 16550 | virtio-blk（轮询） | virtio-net | 验证 S-mode / SBI 定时器 / 轮询路径；已测试 |
| `qemu-ramdisk` | OpenSBI → S-mode 0x80200000 | 同 `qemu-sbi` | **内嵌 fs.img** | virtio-net | 与 Duo 最接近的软件路径；已测试 |
| `duo256` | U-Boot `booti` → S-mode | DW-APB UART0 轮询 | 内嵌 fs.img | DWC2 + RNDIS | 目标硬件；**仅编译 + 协议单测，需硬件验证** |

常用构建选项：

- `-Doptimize=ReleaseSafe|ReleaseFast|ReleaseSmall|Debug`
- `-Dlog-level=info|debug|warn|error`
- `-Dssh-port=2222`（`zig build qemu` 的 hostfwd 端口，默认 2222）
- `-Dopensbi=/path/to/fw_dynamic.bin`（S-mode QEMU 平台使用的 OpenSBI 固件，默认 `/usr/lib/riscv64-linux-gnu/opensbi/generic/fw_dynamic.bin`）
- `-Dqemu=/path/to/qemu-system-riscv64`（自定义 QEMU 可执行文件）

---

## 4. SSH 服务说明

- 实现：`user/sshlib.zig`（协议 + 加密 + 通道，平台无关） + `user/sshd.zig`（xv6 系统调用、shell 进程管理） + `tools/ssh_host_test.zig`（主机测试）
- 算法：
  - 密钥交换：`curve25519-sha256`、`curve25519-sha256@libssh.org`
  - 主机密钥：`ssh-ed25519`（固定种子 `HOST_KEY_SEED`，演示用）
  - 加密：`aes128-ctr`
  - MAC：`hmac-sha2-256`
  - 压缩：`none`
  - 认证：`password`，仅用户 `root`，密码 `xv6`
- 支持：
  - `ssh root@host 'command'`（`exec` 请求，通过 `sh -c` 执行，输出经通道返回）
  - 交互式 `ssh root@host`（`pty-req` + `shell`，带简单的行编辑/回显；输入 `exit` 或 Ctrl-D 退出）
  - 窗口流控（channel window adjust）、顺序重连（每次连接后服务端清理状态）
- 限制：
  - `sshd` 主循环**一次只处理一个连接**：一个空闲会话会阻塞后续新连接（连接会排队等待 TCP accept）
  - 无 `scp`/`sftp`/端口转发/X11/agent 转发
  - 不支持 rekey（超过 1 GiB 或 1 小时不会自动重协商；客户端主动 rekey 会被拒绝）
  - pty 是极简行规程：只支持可见 ASCII、退格、Ctrl-C 清行、Ctrl-D 关闭 stdin；无终端尺寸、无信号、无作业控制
  - 主机密钥固定且公开，**任何能连到 22 端口的人都能得到相同主机密钥**；密码 `xv6` 公开在源码中
- 对外端口：板端监听 TCP 22；QEMU 通过 `hostfwd` 映射到主机 `127.0.0.1:2222`。
- SSH 客户端首次连接时会看到固定的 ED25519 主机密钥；脚本测试使用 `StrictHostKeyChecking=no`。若要在自己环境长期使用，请修改 `user/sshlib.zig` 的 `HOST_KEY_SEED` 和 `user/sshd.zig` 的 `sshd_password` 后重新编译。

---

## 5. 架构与目录

```
build.zig                 统一构建：mkfs / 用户程序 / fs.img / 内核 / Image / 测试
kernel/
  start.zig               M-mode 与 S-mode 入口、SBI 调用封装
  main.zig                内核初始化、启动调度
  platform.zig            编译期板级参数（QEMU / SG2002 地址、时钟、网络默认值）
  memlayout.zig           内存与 MMIO 布局
  trap.zig                陷阱/中断分发：PLIC、SBI 定时器、10 ms 网络/USB/控制台轮询
  console.zig             行规程
  driver/
    uart.zig              16550A / DesignWare APB UART 自适应驱动
    plic.zig              QEMU PLIC（Duo 不使用）
    virtio.zig / virtio_disk.zig    QEMU 块设备
    virtio_net.zig        QEMU virtio-net（MMIO v2、MRG_RXBUF）
    nic.zig               网卡分发（virtio-net / DWC2-RNDIS）
    dwc2_rndis.zig        SG2002 DWC2 设备控制器 + CDC-ACM/RNDIS gadget（FIFO 模式、轮询）
    disk.zig / ramdisk.zig 块设备分发 / 内嵌 ramdisk
  net/
    net.zig               ARP / IPv4 / ICMP / TCP 服务端 / socket 状态机
    rndis.zig             RNDIS 控制消息与数据包编解码（含单元测试）
  fs/                     xv6 日志文件系统（inode/目录/管道/设备/套接字文件类型）
  memory/                 Sv39 页表与物理页分配器
  process/               进程、上下文切换、调度、ELF 加载
  sys/                   系统调用实现（文件、进程、网络 socket/poll）
  lock/                  自旋锁、睡眠锁
user/
  sshd.zig               xv6 SSH 服务端主程序（Zig 用户态，原始 ecall 封装）
  sshlib.zig             SSH-2 协议、X25519/Ed25519/AES-CTR/HMAC-SHA256、通道与 shell 会话
  init.c / sh.c / ...    xv6 用户程序（init 启动 sh 与 sshd；sh 支持 -c 与 exit）
  fs 用户工具            ls/cat/echo/...（C，来自 zv6/xv6）
tools/
  test-qemu.sh           QEMU 端到端 SSH 测试
  ssh_host_test.zig      主机原生 SSH 协议测试服务
  mkimage_riscv.py       生成 Duo 的 RISC-V Image 与 U-Boot boot.scr
  boot.cmd               U-Boot 启动脚本源
docs/
  ARCHITECTURE.md        内核/网络/SSH 设计与数据流
  DUO256.md              Duo 256M 硬件细节、启动链、验证状态与调试清单
mkfs/                    xv6 文件系统镜像生成器
```

更详细的模块设计、系统调用列表、TCP 状态机与数据流见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

### 新增系统调用（相对 xv6）

| 编号 | 名称 | 说明 |
|---|---|---|
| 22 | `socket(domain, type, proto)` | `AF_INET=2`, `SOCK_STREAM=1`, `proto=0`，返回 fd |
| 23 | `bind(fd, port)` | 绑定本地 TCP 端口 |
| 24 | `listen(fd, backlog)` | 进入监听状态（仅服务端） |
| 25 | `accept(fd)` | 阻塞接受连接，返回新 fd |
| 26 | `poll(fds, nfds, timeout_ticks)` | 精简 `poll`（`POLLIN`），超时单位为 10 ms tick，`-1` 表示永久等待 |

`read`/`write`/`close`/`dup`/`fork`/`exec` 对套接字与管道/文件同样适用。`sshd` 通过这些系统调用实现，不依赖 libc。

### 启动与运行流程（QEMU `qemu` 默认）

1. QEMU 把内核加载到 `0x80000000`，各 hart 进入 `_entry`（M-mode）并调用 `start`，通过 `mret` 进入 S-mode。
2. `main` 初始化控制台、物理页、Sv39 内核页表、进程表、PLIC、文件系统缓存，挂载根文件系统（virtio-blk 或内嵌 ramdisk），初始化网络。
3. 创建第一个用户进程执行 `/init`；`init` 启动 `sshd`（监听 TCP 22）并循环启动交互式 `sh`。
4. 每 10 ms 定时器中断：更新 tick、处理网络（virtio-net / DWC2 RNDIS）、轮询 UART/磁盘（非 PLIC 平台），推进 TCP 重传与 `TIME_WAIT` 定时器，并触发调度。
5. 主机 `ssh` 连接 QEMU 的 `127.0.0.1:2222`（slirp 转发到 guest 10.0.2.15:22）→ 内核 TCP 完成三次握手并入队 `accept` → `sshd` 处理 SSH 握手、密码认证、通道数据与 `sh` 子进程管道交互。

---

## 6. 验证情况

在本开发环境（Zig `0.17.0-dev.1099`、QEMU 8.2.2、OpenSBI generic `fw_dynamic.bin`、OpenSSH 9.6p1、Linux aarch64 主机）上运行过：

- `tools/test-qemu.sh`（Debug 与 ReleaseSafe）：通过
- `PLATFORM=qemu-sbi tools/test-qemu.sh`：通过
- `PLATFORM=qemu-ramdisk tools/test-qemu.sh`（Debug 与 ReleaseSafe）：通过
- `zig build ssh-host-test` + OpenSSH 客户端密码登录、exec、pty 会话：通过
- `zig test kernel/net/rndis.zig`：2 个单元测试通过
- xv6 `usertests`（ReleaseSafe，完整运行含慢速测试 `manywrites/badwrite/execout/diskfull/outofinodes` 等）：**ALL TESTS PASSED**
- Duo 256M 目标：`zig build duo-image -Dplatform=duo256 -Doptimize=ReleaseSafe` 生成约 8.9 MB `Image`（含 4 MiB 根文件系统、补零 BSS 与 64 字节 RISC-V 头），尚未做真实硬件验证

---

## 7. 限制与安全

- **仅演示用途**：固定 SSH 主机密钥、公开默认密码、无审计日志、无权限隔离强化、无 ASLR/栈保护（内核/用户程序按 xv6 教学模型实现）。
- **无硬件 RNG**：SSH 临时 X25519 密钥由时间（`uptime`）、pid、计数器等经 SHA-256 混合得到（`user/sshd.zig` 的 `randomSeed`），不是密码学安全熵源。
- **单连接 sshd**：适用于个人调试，不适合多用户/生产。
- **Duo 内存文件系统**：根文件系统位于 RAM，重启后修改丢失；`ramdisk` 需要约 4 MiB BSS + 4 MiB rodata（内核镜像约 8.9 MB）。
- **网络参数固定**：无 DHCP、无路由、无分片/乱序重组；TCP 仅实现服务端所需子集（无拥塞控制，依赖对端重传与本地重传定时器）。仅在 QEMU slirp / USB 直连这类低丢包链路上验证。
- **QEMU slirp `hostfwd`**：在连续极快速重连（毫秒级）时 slirp 自身可能短暂不复用转发端口，测试脚本用 0.5 s 间隔规避；不是内核 TCP 协议问题。
- **Duo 硬件未验证部分**：见第 2.3 节与 `docs/DUO256.md`。

---

## 8. 致谢与许可

- 本项目基于 [Sped0n/zv6](https://github.com/Sped0n/zv6)（MIT，xv6-riscv 的完整 Zig 重写）扩展而来，沿用了其内核骨架、C 用户程序与构建思路；上游 xv6 由 MIT 的 Frans Kaashoek、Robert Morris、Russ Cox 等人编写。
- 新增部分（板级支持、网络栈、socket、SSH 服务端、RNDIS/DWC2、ramdisk、Duo 镜像工具与测试）同样以 MIT 许可发布，见 `LICENSE`。
- 寄存器与协议细节参考了 Linux 主线内核（`drivers/usb/dwc2`、`drivers/phy/sophgo`、`drivers/clk/sophgo`、`drivers/usb/gadget/function/f_rndis.c`、`drivers/net/usb/rndis_host.c`）、U-Boot 镜像格式以及 OpenSSH/RFC 4251–4254、RFC 8731 文档。
