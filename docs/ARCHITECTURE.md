# Vela 架构说明

本文档描述内核、网络栈、SSH 服务与构建产物之间的关系。代码以 Zig 为主，用户工具链保留了 zv6/xv6 的 C 用户程序。

## 1. 总体结构

```
+--------------------------------------------------------------+
| user space                                                    |
|   init (C)  ----> sh (C)            sshd (Zig) + sshlib (Zig) |
|                    scp (C)           vela-top / vela-ed (Zig) |
|                        | PTY/console/pipe | socket fds + PTY/pipe|
+------------------------|------------------|--------------------+
| system calls: read/write/close/fork/exec/... socket/bind/     |
|       listen/accept/poll/connect/shutdown, pty/ioctl,         |
|       rename/lseek                                            |
+--------------------------------------------------------------+
| kernel                                                        |
|   fs: log fs, inode, pipe, File (inode|pipe|device|socket)    |
|   net: socket table + TCP + ARP/IPv4/ICMP + NIC dispatch      |
|   drivers: uart, plic, virtio-blk/ramdisk, virtio-net,        |
|            dwc2_rndis (CV1800B/SG2002), sdhci (可选持久根盘)  |
|   core: proc/scheduler/trap/vm/kmem/console                    |
+--------------------------------------------------------------+
| hardware / QEMU virt / Milk-V Duo (CV1800B) & Duo 256M (SG2002)|
+--------------------------------------------------------------+
```

## 2. 板级抽象与启动

`kernel/platform.zig` 是唯一的编译期板级配置来源，`build.zig -Dplatform=` 将其写入 `build_options`：

| 字段 | qemu | qemu-sbi | qemu-ramdisk | duo64 | duo256 |
|---|---|---|---|---|---|
| 目标板/SoC | QEMU virt | QEMU virt | QEMU virt | Milk-V Duo / CV1800B | Milk-V Duo 256M / SG2002 |
| `boot_s_mode` | false | true | true | true | true |
| `use_sbi_timer` | false（Sstc `stimecmp`） | true | true | true | true |
| `use_plic` | true（PLIC 中断） | false（轮询） | false（轮询） | false（轮询） | false（轮询） |
| `use_virtio_disk` | true | true | false（内嵌 ramdisk） | false（先探测 SDHCI p2，失败回退内嵌 ramdisk） | false（先探测 SDHCI p2，失败回退内嵌 ramdisk） |
| `use_virtio_net` | true | true | true | false（DWC2 NCM 默认 / RNDIS 可选） | false（DWC2 NCM 默认 / RNDIS 可选） |
| `kernel_base` | 0x80000000 | 0x80200000 | 0x80200000 | 0x80200000 | 0x80200000 |
| `phy_stop` | 0x88000000 | 0x88000000 | 0x88000000 | **0x83f40000** | **0x8fe00000** |
| `uart_base` | 0x10000000 | 0x10000000 | 0x10000000 | 0x04140000 | 0x04140000 |

### 2.1 M-mode 入口（`platform=qemu`）

`kernel/asm/entry.S` 用 `mhartid` 设置每 hart 启动栈后调用 `start()`；`startM()` 设置 `mstatus.MPP=S`、`mepc=main`、PMP、委托中断/异常、开启 Sstc（`menvcfg.STCE`、`stimecmp`），最后 `mret` 到 S-mode 的 `main()`。`trap` 直接用 PLIC 处理 UART/virtio-blk 中断，定时器用 `stimecmp` 产生 100 Hz tick。

### 2.2 S-mode 入口（`qemu-sbi` / `qemu-ramdisk` / `duo64` / `duo256`）

`kernel/asm/entry_s.S` 不触碰任何 M-mode CSR：

- 将 U-Boot/OpenSBI 传入的 `a0`（hartid）保存到 `tp`，`a1`（DTB）忽略；
- 设置每 hart 16 KiB 启动栈（`stack0`，`boot_stack_size = 16384`；不足 4 KiB 会覆盖 BSS，开发中曾因此踩坑）；
- 调用 `startS(hartid, dtb)`：设置 `satp=0`、`sie=STIE`、通过 SBI TIME 扩展（EID `0x54494D45`）写入第一个定时器，然后进入 `main()`；
- `riscv.time`（`rdtime`）在 OpenSBI 下可用；定时器间隔由 `platform.tick_cycles` 决定（QEMU 10 MHz → 100000；CV1800B/SG2002 25 MHz → 250000，约 10 ms）。

### 2.3 Duo 的 `Image` 与 FIT `boot.sd` 引导格式

Duo 64M / Duo 256M 使用 U-Boot `bootm` 加载 FIT `boot.sd`；`Image` 也可在支持 `booti` 的 U-Boot（例如手动/自定义构建）上加载：

- 链接脚本把内核链接在 `0x80200000`，第一个 64 字节由 `kernel/asm/image_header.S` 占据（`.image_header` 段，`KEEP` 防止 `--gc-sections` 丢弃）；
- 头部 `code0 = jal x0, +64`，`_entry` 位于 `0x80200040`；
- `tools/mkimage_riscv.py image` 解析 ELF 的 PT_LOAD 段，把所有段（含 `.bss` 补零）拼成从 `0x80200000` 到最高 `paddr+p_memsz` 的连续镜像，并回填 `text_offset=0x200000`、`image_size`、version=2、`RISCV\0\0\0` 与 `RSC\x05`；
- 结果 `zig-out/duo256/Image` 为 `9,626,424` 字节、`zig-out/duo64/Image` 为 `9,626,432` 字节（约 9.18 MiB；4 MiB 根文件系统（含 `sshd`/`scp`/`vela-top`/`vela-ed`）、内核代码/数据/BSS、文件系统缓存/日志扩展与 64 帧收包队列），U-Boot 将其拷到 `0x80200000` 并从 `0x80200000` 开始执行，`code0` 跳过头部进入 `_entry`。
- **官方启动流程 `boot.sd`（FIT）**：stock U-Boot 启动时从 FAT 分区加载 `boot.sd` 到 `uImage_addr=0x81400000` 并用 `bootm ${uImage_addr}#config-${FDT_NO}` 启动（vendor `cv180x-asic.h` 的 `sdboot`；`CONFIG_SYS_BOOTM_LEN=64 MiB`）。`tools/mkimage_riscv.py fit` 用纯 Python FDT 构造器生成 FIT，支持 `--compression lzma|gzip`（默认 **lzma**）与 `--config <name> <dtb>` 多个配置：
  - Duo 256M（V2 SDK）：配置 `config-sg2002_milkv_duo256m_musl_riscv64_sd`，`fdt-1` 为 `tools/duo256m.dtb`（官方 v2.0.1 `boot.sd` 提取）。
  - Duo 64M：同时内嵌 V1 配置 `config-cv1800b_milkv_duo_sd`（默认，`fdt-1=tools/duo64-v1.dtb`，官方 V1.1.4 提取）与 V2 配置 `config-cv1800b_milkv_duo_musl_riscv64_sd`（`fdt-2=tools/duo64-v2.dtb`，官方 V2.0.1 提取），共用 `kernel-1`，使同一个 `boot.sd` 兼容两代 stock U-Boot。
  - 两种平台 `kernel-1` 均为 **LZMA** 压缩的 `Image`（type `kernel`、arch `riscv`、os `linux`、load/entry `0x80200000`、crc32 哈希，`LZMA_Alone` 头与官方镜像一致）；**关键约束**：Duo 64M V1.1.4 stock U-Boot defconfig 为 `CONFIG_LZMA=y` 且 `# CONFIG_GZIP is not set`，若 FIT 用 gzip 会在 `bootm` 解压阶段失败，因此统一使用 LZMA（V2 也启用 LZMA）。FIT 在 `uImage_addr=0x81400000` 加载，内核解压到 `0x80200000`，两者不重叠。FDT 节点 type `flat_dt`、arch `riscv`、compression `none`、sha256 哈希；根节点含 `timestamp`（U-Boot fit 工具要求）、`description` 与 `#address-cells`，`configurations/default` 指向默认配置名。`dumpimage -l` 可正常解析，解压 LZMA / 解包 DTB 与原文件逐字节一致。
- 为什么链接在 `0x80200000` 而不是 `0x80200040`（历史经验）：当前 Zig 0.17-dev 自带 LLD 在非页对齐基址 + `ReleaseSafe` + `--gc-sections` 下会丢失大 `.rodata`（`driver.ramdisk.image` 被静默丢弃，内核缩到约 1.4 MB 且根文件系统失效）。因此使用对齐基址 + `KEEP(*(.image_header))` 占位，由 Python 脚本回填头部字段。
- 注意：不能用 0x80200040 作为链接基址——在当前 Zig 0.17-dev/LLD 组合下，未页对齐的基址会触发链接器丢弃/错位大 `.rodata`（ramdisk 数据），`ReleaseSafe` 下内核会变成 1.4 MB 且无根文件系统。保持 0x80200000 对齐基址 + 预留头部是刻意设计。

### 2.4 内存布局

- `kernel/memlayout.zig`：QEMU UART/virtio/PLIC/CLINT；CV1800B/SG2002 UART0(0x04140000)、DWC2(0x04340000)、SDHCI(0x04310000)、top syscon(0x03000000, 0x4000 映射覆盖 PHY/时钟门控/复位控制器/pinmux/PLL)、PLIC(0x70000000)、CLINT(0x74000000)。
- 内核直接映射：
  - `[kernel_base, etext)`：RX（代码/只读数据）；
  - `[etext, phy_stop)`：RW。`phy_stop` 按平台取值：QEMU 为 `0x88000000`（128 MiB）；**Duo 64M 为 `0x83f40000`**（63.25 MiB；排除顶部 `0x83f40000..0x84000000` 的 C906L FreeRTOS `fast_image` 与低 512 KiB 的 OpenSBI 保留区），内核结束于 `0x80b30340`，初始空闲 13,327 页（约 52.06 MiB；v1.0.0 为 0x80aae898 / 13,457 页）；**Duo 256M 为 `0x8fe00000`**（官方 DTB `memory@80000000` 的 254 MiB 边界；顶部 `0x8fe00000..0x90000000` 的 2 MiB RTOS `fast_image` 不触碰；低区 512 KiB 为 OpenSBI/FSBL），内核结束于 `0x80b30338`，初始空闲 62,159 页（约 242.81 MiB；v1.0.0 为 0x80aae888 / 62,289 页）。官方 Duo256 DTB 的 `reserved-memory` `cvifb`/`ion` 节点是 Linux 驱动动态保留池描述（无固定 `reg`），本系统不运行这些驱动，不占用固定物理地址；
  - MMIO 设备页单独映射；
  - trampoline 页映射在最高虚拟地址，用户 trapframe 在其下方；每进程内核栈 4 页 + 1 页 guard（`kernel_stack_pages=4`），启动栈 16 KiB/CPU。
- 每进程用户栈默认 3 页（`include/param.h USERSTACK=3`，`kernel/param.zig user_stack=3`）：Zig `ReleaseSafe` 编译的 `sshd` 在 Ed25519 签名栈帧下实测峰值约 8.5 KB（2 页 8 KB 会踩入 guard page）；4 页则会让 xv6 `usertests bigargtest` 失败（该测试依赖 31×400 字节参数放不进用户栈而 exec 失败）；3 页（12 KB）同时满足两者。

## 3. 进程、陷阱与定时轮询

- 进程/调度/ELF 加载沿用 zv6：`fork` 复制 Sv39 用户页表与 trapframe；`exec` 支持 ELF64 PT_LOAD，建立独立用户页表、栈保护页与 argv。
- `trap.zig`：
  - `userTrap` 处理 syscall、外部中断、定时器；定时器触发 `Process.yield()`。
  - `clockIntr`（仅 CPU0）：`ticks++`、唤醒 sleep 进程；在 `!use_plic` 平台轮询 `uart.poll()` 与 `virtio_disk.intr()`；所有平台都调用 `net.poll()` 推进网络；最后重装下一次定时器（Sstc 或 SBI）。
  - PLIC 平台（`qemu`）：UART/virtio-blk 通过 PLIC IRQ 异步处理；网络仍由 10 ms tick 轮询（virtio-net 中断未启用）。
- 自旋锁在持锁期间关中断；`Process.sleep(chan, lock)` 将进程置为 sleeping 并释放锁，`wakeUp(chan)` 扫描进程表唤醒。网络栈依赖这一机制在 `socketRead`/`accept`/`socketWrite` 上阻塞。
- 进程统计：每进程 `cpu_ticks` 在每次定时器中断时由 `chargeCpuTick()` 原子累加（10 ms 粒度）；`Cpu.onlineCount()` 记录已上线 CPU 数；`kmem` 维护 `total_pages/free_pages`（在分配器锁内更新）。`sysinfo.zig` 暴露 `meminfo/procinfo/fsinfo` 三个系统调用，`fs.info()` 扫描位图/inode 块统计空闲块与 inode。

## 4. 文件系统与设备

- 根文件系统是 xv6 日志 FS（块大小 1024；默认内嵌镜像 `FSSIZE=4096`，4 MiB）。`mkfs/mkfs.c` 对任意路径参数取 basename，因此可直接接受 Zig 构建缓存中的生成文件；构建图通过 `addRunArtifact(mkfs)` + `addFileArg` 追踪每个用户程序，避免镜像缓存陈旧。设置 `VELA_MKFS_SIZE` / `VELA_MKFS_INODES` 可生成持久化 SD 大镜像（上限 786432 块 = 768 MiB，默认 4096 inode）；`VELA_MKFS_DEVTMP=1` 会预创建 `/console`、`/dev`、`/dev/null`，使持久化镜像首次启动不写卡。
- **文件系统 v2 布局**（`kernel/fs/layout.zig` 为常量来源，C 侧 `include/fs.h`/`mkfs/mkfs.c` 同步）：
  - `struct dinode` 68 字节：4×u16 头 + u32 size + `NDIRECT=12` 直接指针 + 1 个单级间接 + 1 个双级间接；每 1 KiB 块 `IPB = 15`（块尾 4 字节填充）；
  - 单文件最大 `12 + 256 + 256×256 = 65,804` 块 ≈ 64.26 MiB；`bmap`/`truncate` 支持双级间接的分配/回收，buf 锁顺序固定为根块→叶块；
  - 持久化 768 MiB 几何：128 块日志（block 2 头 + 127 槽，`param.log_size=128`）、274 个 inode 块、97 个位图块、785,931 个数据块；
  - `param.n_buf=160` 块缓存，足以容纳单个大文件 truncate 触及的全部位图/inode 块；
  - 写事务在 `journal.batch.begin()` 串行化（同一时刻一个 outstanding 事务）。原因：一个文件可跨越全部 97 个位图块，删除时必须让该事务独占 127 个日志槽位而不被并发事务挤满；`journal.write` 对同一事务内重复块做吸收去重。普通 `File.write` 仍按 `MAXOPBLOCKS=10` 分块，以保证单次写事务的日志占用有界。
- `driver/disk.zig` 按平台在 `virtio_disk.zig`、可选 `sdhci.zig` 与 `ramdisk.zig` 间分发：
  - `virtio_disk.zig`：QEMU `qemu`/`qemu-sbi` 块设备；
  - `sdhci.zig`：Duo 64M/256M 上电后探测 microSD 的 MBR 分区 2；按平台选 CV180x/CV181x pinmux 偏移、配置 3.3V 电源开关/375 MHz PLL/vendor PHY，初始化卡到 4-bit、默认速度（约 23.4 MHz），仅用 512 字节单块 PIO（无 DMA/中断）；每次传输以自旋锁串行并带超时，失败安全回退；
  - `sdprobe.zig`：无内核依赖的 MBR/超级块/日志/位图/根 inode/根目录校验（`zig test kernel/fs/sdprobe.zig` 可在主机运行，5 组测试）：校验 `0x55AA`、p2 存在/范围、magic、size、n_log==128、inode 块数、日志/inode/位图起始块与边界、`n_blocks` 计数、`bitmap_blocks + 8 <= log_size`；日志头校验 `n <= 127`、home block 位于 `inode_start..fs_blocks-1` 且不得重复；元数据位图 0..data_start-1 必须已置位；根 inode 校验 type/major/minor/nlink/16 字节对齐大小/单文件上限/全部 14 个块指针在数据区且去重；再读根目录首块校验 `.`/`..` 与非空目录项 inode 范围、根目录块在位图中已分配；任何不匹配（含官方 ext4 p2）均返回 null 并回退；`journal.tryRecover()` 自身也再次检查日志头范围/元数据目标/重复块，`journal.write` 先吸收重复块再检查容量；
  - `ramdisk.zig`：`@embedFile("ramdisk")` 把 `fs.img` 嵌入 `.rodata`，`init()` 复制到可写 `.bss` 数组；读写块设备直接内存拷贝；重启丢失修改。`fsinfo()` 的 `flags` bit0 区分 `sd0` / `ramfs`。
  - 持久化镜像生成/烧录与安全边界见 [PERSISTENT_SD.md](PERSISTENT_SD.md)；v1.1.0 Duo 64M 持久化整卡镜像的 p2 为 Vela 768 MiB 持久 FS，`-ramdisk` 与 Duo 256M 整卡镜像的 p2 保留官方 ext4（不会被修改，启动时自动回退 RAM 盘）。
- 文件抽象 `fs.File` 的类型扩展为 `none|pipe|inode|device|socket|tty`；`read`/`write`/`close` 将 socket 请求转交 `net.socketRead/socketWrite/close`，PTY 请求转交 `tty.zig`。`dup`/`fork` 通过 File 引用计数共享 socket；`File.alloc()` 在复用槽位时完整重置所有字段（含 `nonblocking`），避免继承旧可读写标志或指针。
- 管道缓冲区为单页内 **3840 字节**环（`pipe_size=3840`，编译期断言 `@sizeOf(Pipe)<=4096`；原 512 字节在 10 ms 轮询粒度下仅约 50 KiB/s）。`pipe` 支持 `FIONBIO` 非阻塞写（满时返回已写字节数/0）与 `poll(POLLOUT)`；读侧维持阻塞语义，闭合时唤醒读写双方。
- `/dev/null` 由 `kernel/null_dev.zig` 注册为 major 2 字符设备（写丢弃、读返回 0），`user/init.c` 每次启动执行 `mkdir("dev"); mknod("dev/null", 2, 0)`，避免把 `/dev/null` 当作空指针特判。
- PTY 由 `kernel/tty.zig` 提供（最多 4 对 master/slave），包含 canonical 行规程回退、termios `TCGETS/TCSETS/TIOCGWINSZ/TIOCSWINSZ/TIOCGPGRP/TIOCSPGRP`、Ctrl-C 信号、非阻塞 master 写（`FIONBIO` 按输入环实际空间接收字节）与 `poll(POLLIN/POLLOUT/HUP/ERR)`；`sysfile.zig` 提供 `pty`/`ioctl` 系统调用，`rename`/`lseek` 供工具与 SFTP/SCP 使用。

## 5. 网络栈（`kernel/net/net.zig`）

### 5.1 接口与并发

- 单一全局自旋锁 `lock` 保护 ARP 缓存、socket 表、TCP 状态和收发缓冲。`net.poll()` 在定时器中断上下文获取该锁；socket 系统调用在进程上下文获取它，并通过 `Process.sleep(chan, &lock)` 阻塞等待。
- 最大 32 个 socket 控制块（`Socket`），每个含 8 KiB 接收/发送环形缓冲、TCP 序号/窗口/定时器状态。监听 socket 另有最多 8 个已完成连接队列（`accept_q`，backlog 上限 8）。socket 带 `owned` 所有权标记：连接被对端终止时若 File 仍持有引用，则保留在 `.closed` 状态等待 `close` 回收，避免悬空指针或槽位被复用。全局文件表 `n_file=160`、每进程 fd 表 `n_ofile=24`、inode 缓存 `n_inode=128`，支持 6 个并发 SSH worker/SFTP/转发会话而不溢出静态表。
- 网卡收包先在 `rx_queue[64]` 缓存，再由 `net.poll()` 处理，避免在驱动 poll 内重入发送；此前 4 槽队列在批量传输/ACK 突发时会丢帧，导致握手/关闭延迟。发包通过 `nic.tx` 同步提交；驱动无队列空间时丢包，由 TCP 重传。

### 5.2 分层

- **Ethernet**：目的 MAC 为本机/广播/组播；类型 0x0806(ARP)、0x0800(IPv4)；短帧补零到 60 字节。
- **ARP**：8 项缓存，60 s TTL；未解析/过期时缓存 1 个待发帧并广播 ARP 请求；从任意子网内 IPv4/ARP 帧学习源 MAC；收到对本机 IP 的 ARP 请求时回应。
- **IPv4**：校验头校验和；接受目的地址为本机、受限广播 `255.255.255.255` 与子网广播（用于 DHCP）的包；不分片；协议 1(ICMP)、6(TCP) 与 17(UDP)。
- **ICMP**：回应 echo request（便于 `ping` 检查 NCM/RNDIS 网络连通性）。
- **TCP**（服务端与主动连接）：
  - 状态：`closed/bound/listen/syn_sent/syn_rcvd/established/fin_wait_1/fin_wait_2/closing/close_wait/last_ack/time_wait`；
  - 三次握手：SYN 到监听端口时分配子 socket（`syn_rcvd`，ISN 由 tick 计数器生成），回复带 MSS=1400 选项的 SYN-ACK；收到第三段 ACK 后进入 `established` 并挂到监听者的 `accept_q` 唤醒 `accept`。`connect()` 主动打开使用临时端口 `49152..65535`、发送 SYN 并等待 SYN-ACK/RST/超时，`connect` 返回后 socket 可读写；`127.0.0.0/8` 归一化为本机接口地址并通过回环队列投递（`loopback_queue`）；
  - 收：只接受按序数据，写入 8 KiB 环形缓冲；乱序/重复段裁剪后丢弃并立即回 ACK 促使对端重传；收到 FIN 时按状态机转入 `close_wait`/`closing`/`time_wait` 并唤醒读者；
  - 发：应用 `write` 拷贝到 8 KiB 发送环；`tcpSendDataLocked` 按对端窗口/MSS 分段发送（PSH|ACK）；收到 ACK 时推进 `snd_una` 并释放已确认缓冲；`fin_pending` 时在数据全部发出后发送 FIN；`shutdown(SHUT_WR)` 只置 `fin_pending` 发送半关闭 FIN，读方向继续直到对端 EOF；
  - 定时器：初始 RTO 200 ms，指数退避至 2 s，最多 8 次重传（仅重传 `snd_una` 起的一个 MSS 段，或重传 FIN/SYN-ACK）；`time_wait` 2 s 后回收，`fin_wait_2` 60 s 超时回收；
  - 新 SYN 到达与旧连接四元组相同时（对端快速复用端口，旧连接处于 `fin_wait/closing/time_wait` 等非 `syn_rcvd` 状态）：回收旧 socket，交给监听者处理；主动回环连接也在同一路径闭环；
  - 未知端口回 RST；校验和错误/长度非法包直接丢弃。
- **socket 系统调用**：`socket/bind/listen/accept/poll/connect/shutdown` 见 README 表格。`poll` 采用 10 ms 粒度的轮询循环（通过 `sleepTicks(1)` 让出 CPU），按事件掩码检查 socket 可读/对端关闭/可写、管道可读/可写、PTY master/slave 可读/可写及设备；返回 `POLLIN/POLLOUT/POLLHUP/POLLERR`。`sshd` 因此可同时等待主连接、shell 输出与 stdio 可写事件而不阻塞协议循环；每次 poll 前 `sshd` 仅把内核实际接收的字节计入 SSH 窗口，避免慢 reader 造成死锁或窗口泄漏。

- **UDP / DHCP 服务端**：
  - IPv4 输入接受本机单播、受限广播 `255.255.255.255` 与子网广播；协议 17 交 `udpInput`，校验 IPv4 UDP 校验和（字段为 0 时按 RFC 768 跳过），解析长度后把目的端口 67 的负载交给 `dhcp.handle`，用 `sendUdp` 以源端口 67、目的端口 68、目的地址 `255.255.255.255` 广播回复。
  - `dhcp.zig` 实现 BOOTP/DHCP：解析 op/htype/hlen/xid/flags/ciaddr/giaddr/chaddr 与 magic cookie，遍历 options 提取 53(消息类型)/50(请求 IP)/54(服务器标识)；`offerIp` 对客户端 MAC 做 FNV-1a 哈希映射到地址池 `[pool_first, pool_last]`（默认 `.2–.242`，避开板端 `.1`）；DISCOVER→OFFER(2)，REQUEST 校验 requested IP/server-id 后回 ACK(5) 或 NAK(6)，INFORM→ACK；回复含 option 53/54/1(掩码)/51(租期 3600s)/58(1800s)/59(3150s)/28(广播地址)/255(END)，按 BOOTP 最小 300 字节补齐，不下发 option 3/6，与官方 dnsmasq 配置一致。
  - QEMU 平台同样启用 DHCP（服务器地址为 `10.0.2.15`）；slirp `hostfwd udp` 调试日志可观察到 DISCOVER 被解析并生成 300 字节 OFFER，但 slirp 不回传广播回复，端到端 DHCP 由主机在真实 CDC-NCM/RNDIS 链路上完成。

### 5.3 已知简化

- 无 UDP socket API（UDP 仅用于内核 DHCP 服务器）、无 IP 分片、无乱序重组、无窗口缩放、无拥塞控制、无 TIME_WAIT 完整 2MSL（仅 2 s）；
- 接收窗口固定为缓冲剩余空间（≤8192），处理纯 ACK 窗口更新；
- socket 表 32 项、单监听队列 8 项；6 个 SSH worker 同时做多路端口转发/SFTP/HTTP 时仍可能耗尽全局表；`poll` 以 10 ms tick 粒度轮询，无事件回调唤醒（管道已扩到 3840 字节以维持吞吐）；
- 在 QEMU slirp hostfwd 下，极快速连续重连可能遇到 slirp 自身转发延迟；`tools/test-qemu.sh` 在独立连接间保留 1 s 间隔；后台 `ssh -L/-R` 直接以 `setsid -w timeout` 启动并按真实进程 PID 终止，避免 wrapper 子 shell 残留会话阻塞后续连接。

## 6. 网卡驱动

### 6.1 virtio-net（`driver/virtio_net.zig`）

- 使用 QEMU virtio-mmio 第二槽（`0x10002000`，IRQ 2 未使用，由 tick 轮询）；校验 magic/version=2/device_id=1。
- 协商 `VIRTIO_NET_F_MAC`、`VIRTIO_NET_F_MRG_RXBUF`、`VIRTIO_F_VERSION_1`（高 32 位 bit0 写入 `driver_features` 高字），因此收发头固定为 12 字节 `virtio_net_hdr_mrg_rxbuf`。
- RX/TX 队列各 16 项；RX 预填 16 个 2 KiB 缓冲，轮询 used ring，取 `num_buffers==1` 的帧并把描述符放回 avail ring；TX 复用 16 个槽，发送时回收 used ring，`num_buffers=1`，队列满时返回 false。
- 仅用于 QEMU 平台；`qemu-ramdisk` 同样使用该驱动。

### 6.2 DWC2 + CDC-NCM / RNDIS（`driver/dwc2_rndis.zig`、`kernel/net/ncm.zig`、`kernel/net/rndis.zig`）

> **验证状态**：该驱动已在 Milk-V Duo 64M（CV1800B）+ macOS 主机上实机验证 CDC-NCM 枚举、控制/通知、DHCP 与 SSH（2026-12-26）；Milk-V Duo 256M（SG2002）与 RNDIS 模式尚未实机验证。CV1800B 与 SG2002 的 UART/DWC2/USB2 PHY/时钟/复位布局相同（主线 Linux `cv180x.dtsi`、`phy-cv1800-usb2.c`、`clk-cv1800.c`），两份平台共用本驱动；官方 V1/V2 DTB 中 `usb@04340000` 额外列出了 `0x03006000` 区域，vendor U-Boot 仅在 `usb_utmi_rst` 标志时访问 `0x03006014`，当前驱动按主线 Linux 只使用 `syscon+0x48`、时钟门控与复位，若 SG2002 枚举失败可将该寄存器作为排查项。以下为实现依据与设计。构建选项 `-Dduo-usb-net=ncm`（默认，对齐官方 V1.1.2+ CDC-NCM 标准）或 `rndis`（兼容旧固件/驱动）；默认板端 IP 为 `192.168.42.1` 并运行 DHCP 服务器。

- **默认 CDC-NCM 模式**：
  - 描述符（与 Linux `f_ncm` 对齐）：设备 `EF/02/01`，VID:PID `0525:A4A1`；IAD `02/0D/00`；控制接口 `02/0D/00`，1 个中断 IN 端点 0x81（16 字节、32ms：高速 bInterval 9、全速 32）；功能描述符 Header(CDC 1.10)、Union(0→1)、Ethernet Networking（iMACAddress=字符串 4，`wMaxSegmentSize=1514`）、NCM（bcdNcmVersion 1.00，`bmNetworkCapabilities=0x01` 即 `ETH_FILTER`，不声明 CRC_MODE）；数据接口 class 0x0A protocol 0x01，altsetting 0 无端点、altsetting 1 为 Bulk IN 0x82 / Bulk OUT 0x02（高速 512、全速 64）；字符串 4 为主机侧 MAC `02524E445302`（板端协议栈 MAC 为 `02524E445301`，两者不同）。
  - 控制请求：`GET_NTB_PARAMETERS(0x80)` 返回 28 字节 NTB 参数（仅 NTB16，In MaxSize 4096 / Out MaxSize 3072，NDP divisor=4/remainder=0/alignment=4，OutMaxDatagrams=1）；`GET_NTB_FORMAT(0x83)`/`SET_NTB_FORMAT(0x84)`（仅 NTB16=0）；`GET_NTB_INPUT_SIZE(0x85)`/`SET_NTB_INPUT_SIZE(0x86, OUT 4/8 字节)`；`GET_MAX_DATAGRAM_SIZE(0x87)`/`SET_MAX_DATAGRAM_SIZE(0x88, OUT 2 字节)`；`GET_CRC_MODE(0x89)`/`SET_CRC_MODE(0x8A)`（仅无 CRC=0）；`GET_NET_ADDRESS(0x81)`；`SET_ETHERNET_PACKET_FILTER(0x43)`；可选 `SET_ETHERNET_MULTICAST_FILTERS(0x40)`、`SET_ETHERNET_PM_PATTERN_FILTER(0x41)`、`SET_NET_ADDRESS(0x82)` 接受并忽略。标准 `SET_INTERFACE`（**bRequest 0x0B**）切数据接口 alt 0/1 时启用/停用 bulk 端点（`GET_INTERFACE` bRequest 0x0A 返回当前 alt）。
  - 数据路径（`ncm.zig`）：NTB16 无 CRC。发送时 `wrapFrame` 生成 12 字节 NTH16（signature `NCMH`、header len 12、sequence、block length、wNdpIndex=12）+ 16 字节 NDP16（signature `NCM0`、wLength 16、next=0、一条 datagram 项 + 零终止项）+ 28 字节偏移处的 Ethernet 帧，block 长度按 4 字节补齐；接收时 `parse` 读取 NTH16/NDP16（支持 NDP 位于数据前或数据后、多 datagram、多个 NDP 链），校验索引/长度并回调网络栈。
  - 主机 carrier/通知：Linux `cdc_ncm` 带 `FLAG_LINK_INTR`，macOS 也依赖 NCM 通知/alt 1 切换。设备从 `SET_CONFIGURATION` 完成后即启动 EP1 通知：依次发送 `USB_CDC_NOTIFY_SPEED_CHANGE`（16 字节：header + DL/UL bitrate）与 `USB_CDC_NOTIFY_NETWORK_CONNECTION`（8 字节，wValue=1），在主机仍处于 alt 0 时周期性重发，alt 1 后再发送；配置重配/总线复位时停止通知并禁用/冲洗 EP1 与 bulk 端点。
  - 端点细节：EP2 OUT/IN 在 alt 1 时用 `SETD0PID` 重置数据 toggle；bulk IN 若 NTB 长度为 `bulk_mps` 整数倍则追加一个独立 ZLP（`DIEPTSIZ.PKTCNT=1/XFERSIZE=0`，MC=1），否则主机 URB 不会结束；EP0 控制写入/查询保持 FIFO 模式。

- 初始化：使能 USB 时钟门控（CLK_EN_1 bit28–31、CLK_EN_2 bit0），**清零** `CLK_BYP_0` bit17/18 选择 FPLL 分频路径（FPLL 1500MHz/12=125MHz、/125=12MHz；置 1 会旁路到 25MHz 晶振，FSBL `sys_switch_all_to_pll()` 亦清零该寄存器）；对 `RST_COMBO_PHY0(58)` 与 `RST_USB(11)` 按 **active-low** 先写 0 断言约 1ms、再写 1 释放（Linux `reset-simple` 对 `sophgo,cv1800b-reset` 使用 `reset_active_low`）；top syscon `0x48` 设置 `ID_OVERWRITE_EN|ID_OVERWRITE_MODE(device)` 并清 `VBUS_POWER`。
- DWC2 核心：AHB 空闲等待 → 软复位 → 强制设备模式（GUSBCFG.FDMOD，TOUTCAL=7，按 GHWCFG4 选择 UTMI 8/16 位）→ `GAHBCFG=GLBL_INTR_EN|NP_TXF_EMP_LVL|P_TXF_EMP_LVL`（FIFO/slave 模式、无 DMA；配置 Linux non-DMA 风格中断掩码但不注册 USB IRQ，由 10 ms tick 轮询状态寄存器）→ FIFO 划分（RX 1024 字、EP0 NP-TX 64 字、EP1 64 字、EP2 512 字、EP3–EP6 各 16 字，总 1728 字）→ 写 `GDFIFOCFG`/清中断/设置端点掩码 → `DCFG=HS+EPMISCNT(1)` → 脉冲 `DCTL.PWRONPRGDONE`（置 1 约 10us 后清 0）→ `DCTL.SFTDISCON` → 预置 EP0 SETUP 请求 → 清全局 NAK → 保持 SFTDISCON 至少 3ms 再清 `SFTDISCON` 连接主机。
- **RNDIS 模式**（`-Dduo-usb-net=rndis`）：端点与描述符（模仿 Linux `g_ether` RNDIS）：
  - 设备类 `EF/02/01`（IAD），VID:PID `0525:A4A2`；
  - IAD（CDC/06/00）+ 控制接口（class 02/02/FF，1 个中断 IN 端点 EP1 0x81，8 字节）+ Header/CallMgmt/ACM/Union 功能描述符 + 数据接口（class 0A，2 个批量端点 EP2 IN 0x82 / EP2 OUT 0x02）；
  - 高速枚举报 bulk MPS=512，全速时动态返回 MPS=64 的配置描述符；设备/配置/字符串/qualifier/other-speed 描述符均支持；
  - 字符串：`vela`、`vela RNDIS`（NCM 模式为 `vela NCM`）、`0001`。
- EP0 控制状态机（FIFO 模式）：
  - SETUP 以 RXFIFO 的 `SETUPRX` 状态事件到达，读 8 字节后解析标准/类请求；
  - 控制读：按 64 字节分包写入 EP0 IN FIFO（`DIEPTSIZ0` PKTCNT=1 + XFERSIZE），完成中断后继续下一包，最后以 `DOEPTSIZ0` 零长 OUT 接收状态阶段；
  - 无数据请求：通过零长 IN 完成状态阶段，SET_CONFIGURATION 的端点使能在状态阶段完成后应用；
  - 控制写（`SEND_ENCAPSULATED_COMMAND`）：预先编程 `DOEPTSIZ0`，从 RXFIFO `OUTRX` 累积数据，`OUTDONE` 后处理并发送零长 IN 状态；
  - `GET_ENCAPSULATED_RESPONSE` 从排队响应缓冲区返回数据；不支持的请求 STALL EP0；
  - SET_ADDRESS 直接写 DCFG.DEVADDR（与 Linux DWC2 gadget 一致，由核心在状态阶段处理地址切换）。
- 数据端点（两种模式共用）：EP2 OUT 持续挂接收（NCM 上限 3072 字节，RNDIS 上限 4096 字节；包数按 MPS 计算），`OUTRX` 写入缓冲，`OUTDONE` 后 NCM 解 NTB16 / RNDIS 解 44 字节 RNDIS 数据头并回调网络栈；EP2 IN 使用 4 个发送槽（每槽 1562 字节，NCM 28 字节 NTB 头 / RNDIS 44 字节头均放得下），`tx()` 封装入队，`poll()` 按 `DTXFSTS2` 可用空间写入 512 字（2 KiB）TX FIFO，`DIEPINT2.XFERCOMPL` 完成当前传输。
- 总线事件：轮询 `GINTSTS` 的 `USBRST`（清地址、停用端点、复位 RNDIS/发送/接收状态、冲洗 FIFO、重新武装 EP0 SETUP）与 `ENUMDONE`（读 DSTS.ENUMSPD 决定 HS/FS 与 bulk MPS）。
- RNDIS 控制协议（`rndis.zig`，纯逻辑，有主机单元测试）：处理 INITIALIZE(2)→INITIALIZE_CMPLT(52 字节，max transfer 4096、1 packet/transfer)、QUERY(4)→QUERY_CMPLT（支持 OID_GEN_SUPPORTED_LIST/HARDWARE_STATUS/MEDIA_*/MAXIMUM_FRAME_SIZE/LINK_SPEED/BLOCK_SIZE/VENDOR_ID/VENDOR_DESCRIPTION/CURRENT_PACKET_FILTER/MAXIMUM_TOTAL_SIZE/PHYSICAL_MEDIUM 与 OID_802_3_*；未知 OID 返回 NOT_SUPPORTED）、SET(5)→SET_CMPLT（记录 packet filter，接受多播列表）、RESET(6)→RESET_CMPLT、KEEPALIVE(8)→KEEPALIVE_CMPLT、HALT(3) 复位状态；缓冲区偏移按 RNDIS 规范相对 RequestId（消息偏移 8），QUERY_CMPLT 的 offset 固定为 16（数据从偏移 24 开始）。
- 数据包头：`msg_type=1`、`msg_len=44+frame_len`、`data_offset=36`（从消息起点算，Linux 解析为 `8+offset=44`）、`data_len=frame_len`，与 Linux `rndis_host.c` 的 `rndis_tx_fixup/rx_fixup` 一致。
- 实机验证结果与仍未覆盖的风险点见 `docs/DUO64.md`（CV1800B 已验证路径/未覆盖项）与 `docs/DUO256.md`（SG2002 尚未实机验证）。

## 7. SSH 服务

### 7.1 层次与协议

- `user/sshlib.zig`：`Server(comptime Sys)` 通用实现，覆盖版本交换、KEXINIT、`curve25519-sha256` ECDH、Ed25519 主机签名、NEWKEYS/rekey、AES-128-CTR + HMAC-SHA2-256 记录层、密码认证、会话通道、PTY/管道 shell 数据泵、SFTP v3、legacy SCP 通道、TCP 转发与 `cancel-tcpip-forward`。I/O、轮询、随机种子、文件/网络/shell 派生由 `Sys` 注入：
  - `user/sshd.zig` 的 `Xv6Sys`：raw `ecall` 系统调用（含 `socket/bind/listen/accept/poll/connect/ioctl/pty/rename/lseek/shutdown`）与 `pipe/fork/exec/read/write`；`spawnShell` 在 pty 模式下创建内核 PTY（master 设 `FIONBIO`+`TIOCSWINSZ`，slave 绑到子进程 0/1/2），非 pty `exec` 使用输入/输出管道（shell 输入写端设 `FIONBIO`）；
  - `tools/ssh_host_test.zig` 的 `HostSys` + `tools/host_sys.c`：libc/POSIX socket/fork/exec/poll 与文件系统，复用同一 `sshlib.zig` 做主机快速验证。
- 协议细节：
  - 交换哈希 `H = SHA256(string(V_C)||string(V_S)||string(I_C)||string(I_S)||string(K_S)||string(Q_C)||string(Q_S)||mpint(K))`；X25519 共享密钥按大端无符号整数编码为 SSH mpint（必要时前导 0）；`KDF(letter) = SHA256(mpint(K)||H||letter||session_id)`，A/B 为 IV，C/D 为 AES-128 密钥，E/F 为 HMAC-SHA-256 密钥；
  - 记录层：`packet_length(4)||padding_len(1)||payload||padding`，padding ≥4 并补齐到 8（未加密）/16（AES-CTR）字节；加密阶段 MAC = HMAC-SHA256(mac_key, seq_be32 || 明文包)，先加密明文包再附 MAC；序列号跨 NEWKEYS 继续递增。支持客户端发起 rekey 与服务端 `bytes_since_kex >= 1 MiB` 触发 rekey；rekey 期间非 KEX 包写入 64 KiB `defer_buf` 并在 NEWKEYS 后按序 drain（超限拒绝），不实现 strict-kex 扩展；
  - 认证：仅 `root` + `password`（默认 `milkv`），用户名/密码与 MAC 校验使用常量时间比较；单连接失败 6 次后发送 `SSH_MSG_DISCONNECT`（reason 14）并断开，`none`/`publickey` 返回失败并列出 `password`；
  - 会话：`pty-req`（`cols/rows` 为 0 时回退 80x24，钳制 1..500/1..200）、`window-change` 同步 `TIOCSWINSZ`、`env`、`shell`、`exec`、`subsystem sftp`。session 通道初始窗口 256 KiB、最大包 16384；`sshd` 维护 8 KiB shell 输出缓冲与 64 KiB shell 输入缓冲。shell stdin 仅在 `sh` 实际读取/PTY 输入环接受后写回 `CHANNEL_WINDOW_ADJUST`；PTY master 非阻塞写避免慢程序阻塞协议循环。PTY 输出在前台 `LF`→`CRLF`（等价 ONLCR）转换（保留已有 CRLF 并跨块处理 CR/LF 配对），非 pty 不做转换；shell 退出时回收 `wait` 状态并通过 `exit-status` 发送真实退出码，随后 EOF + CLOSE；
  - SFTP v3：单 session 共享 64 KiB 输入/输出缓冲与 12 个句柄槽；支持 INIT/VERSION、REALPATH/STAT/LSTAT/FSTAT、OPENDIR/READDIR、OPEN/READ/WRITE/CLOSE、MKDIR/RMDIR/REMOVE/RENAME；路径拒绝 NUL，按 `/` 归一化并限制 127 字节；`setstat/fsetstat` 校验并接受为 no-op（元数据无法表示），符号链接/扩展等返回 `SSH_FX_OP_UNSUPPORTED`；READ 遇到文件尾返回 `SSH_FX_EOF`；客户端 CHANNEL_EOF 后发 EOF/exit-status(0)/CLOSE；
  - legacy SCP：`scp -O` 由 `sh -c scp -t/-f ...` 执行内置 `/scp`（C 程序），支持 `C/D/E/T` 线协议、文件与 `-r` 递归、上传/下载；单路径分量与深度限制防止目录穿越/栈耗尽，目标/源路径由 VFS 规则约束；
  - TCP 转发：`direct-tcpip`（`ssh -L`）只接受 IPv4 字面量或 `localhost`，经 `Sys.tcpConnect` 连接目标；`tcpip-forward`（`ssh -R`）最多 4 个监听端口，调用内核 `bind/listen` 并在事件循环 poll accept，随后向客户端发 `forwarded-tcpip` 通道；`cancel-tcpip-forward` 关闭监听；转发通道数据/EOF/CLOSE 与内核 `shutdown(SHUT_WR)` 对应。
- Vela 侧进程模型：`init` 派生 `sshd` 与 `sh`；`sshd` 父进程创建监听 socket（backlog 8）后预派生 **6 个持久 worker**（prefork 池），然后进入 `wait(0)` 监督循环。所有 worker 共享同一监听 File 引用并在内核 `accept_q` 上安全竞争（`net.lock` 保证只有一个取到连接）；每个 worker 有独立地址空间、fd 表和 `Server` 状态，一次处理一个连接，连接结束 `close(conn)` 并回收 shell 子进程，再回到 `accept`；`run()` 开头 `reset()` 清除连接级状态。任一 worker 崩溃/退出时父进程立即补建，避免单个恶意连接或运行时边界异常拖垮整个守护进程；父进程仅保留监听 fd，不处理连接。受 6 worker + backlog 8 + 32 socket 表限制，空闲/半开连接会占用 worker。`sshd`/`sshlib` 以 `ReleaseSafe` 编译并 strip（约 185 KiB，BSS 约 550 KiB）；Ed25519 签名栈峰值约 8.5 KiB，需 3 页用户栈（`USERSTACK=3`）。
- 安全边界：已启用常量时间密码/MAC 比较、每连接 6 次认证失败断开、协议字段边界检查与 rekey；但仍是固定演示主机密钥、固定公开密码、无密码学安全熵源、无审计/权限隔离，转发与文件传输能力仅适用于可信直连网络；见 `SECURITY.md`。

### 7.2 原生工具

- `user/vela-top/`：vendored 自 `riscv-vela-os/vela-top` 的 UI/模型/布局/图形模块 + Vela 后端（`meminfo`/`procinfo`/`fsinfo` 采样、PTY raw 模式与 `poll` 输入）；支持 `--once`、`--no-color`、`--delay <ms>`、`--iterations <n>`、`--help`、`--version` 及 `q`/`p`/`r`/`+`/`-`/`h`/`Ctrl-L` 按键；无 loadavg/网络/磁盘吞吐计数，CPU 按进程 tick 增量估算（多核为系统平均），不提供不存在的指标。
- `user/vela-ed/`：vendored 自 `riscv-vela-os/vela-ed` 的核心编辑器/缓冲/撤销/语法/渲染/Unicode 模块 + Vela 文件层（加载、`:w` 经临时文件/rename 原子保存）与 PTY raw 终端层；支持 `-R/--readonly`、`--help`、`--version` 与 Vim 风格核心命令；受 3 页栈限制，渲染器 token/match 临时缓冲移到模块全局。
- 二者由 `build.zig` 的 `vela_soft` 目标（从 baseline 去掉 F/D 指令集扩展）`ReleaseSafe`、stripped、链接 `user/user.ld` 编译并放入 `fs.img`；`user/vela_sys.zig`/`user/vela_alloc.zig`（各目录有副本）提供 syscall ABI 与 sbrk 空闲链表分配器。`vela-top` 约 101 KiB、`vela-ed` 约 145 KiB。

## 8. 构建系统与产物追踪

`build.zig` 全部用一个 Zig 构建图完成：

- `mkfs`：用 Zig 自带 C 编译器构建 `mkfs/mkfs.c`；`addRunArtifact` 直接运行构建产生的 `mkfs` 可执行文件（可被正确缓存/失效）。
- 用户程序：C 程序（xv6 与新增 `scp.c`）逐个编译并链接到 `zig-out/user/_<name>`；`sshd`、`vela-top`、`vela-ed`、`vela-httpd` 用 Zig `ReleaseSafe` 编译并 strip 调试符号后链接 `user/user.ld`（`vela-top`/`vela-ed`/`vela-httpd` 用 `vela_soft` 软件浮点目标）。`fs.img` 的 mkfs 参数通过 `addFileArg` 引用每个可执行文件的生成路径，避免“修改用户程序后仍复用旧 fs.img”的缓存问题；`vela-httpd` 不加入默认 RAM `fs.img`，但包含在 Duo64 v1.1.0 持久化 p2 镜像中。
- 内核：`kernel_module` 使用动态生成的 linker script（基址/段布局/`KEEP(.*image_header)`）、按平台选择 `entry.S` / `entry_s.S` / `image_header.S`；Duo/qemu-ramdisk 时通过 `addAnonymousImport("ramdisk", ...)` 把 mkfs 的生成输出嵌入内核，构建图自动保证先生成镜像；`kernel/null_dev.zig` 与 `tty.zig` 随内核编译。
- `duo-image` 步骤：`python3 tools/mkimage_riscv.py image kernel.elf Image` 生成平铺镜像；`fit Image boot.sd <description> --compression lzma --config <config-name> <dtb> [--config ...]` 生成官方 U-Boot `sdboot` 可直接加载的 FIT 镜像（同时安装 `boot-<ncm|rndis>.sd`；Duo 64M 带 V1/V2 两个配置，Duo 256M 单配置；LZMA 是 V1 stock U-Boot 兼容必需，因 V1 禁用 GZIP）；`bootscr tools/boot.cmd boot.scr` 生成手动 `booti` 脚本（仅支持 legacy script 的 U-Boot；Duo 64M V1 禁用 booti/legacy/source）；全部安装到 `zig-out/duo64/` 或 `zig-out/duo256/`。
- `ssh-host-test`：原生可执行文件 + 共享 `sshlib.zig` 模块 + `tools/host_sys.c`（libc/POSIX 适配）。

## 9. 测试策略

1. `zig build ssh-host-test` + 系统 OpenSSH：主机原生服务复用 `sshlib.zig`/`Xv6Sys` 等价实现，实测 exec 与 SFTP `scp` 上传；QEMU 全套测试覆盖其余协议路径。
2. `tools/test-qemu.sh`：真实 OpenSSH/scp/sftp 客户端对 QEMU 的 15 组端到端测试（`qemu`、`qemu-sbi`、`qemu-ramdisk`，Debug/ReleaseSafe），覆盖：
   - exec/pty/连续连接/**并发 sessions（prefork worker 池）**/常用命令/错误密码拒绝与失败后重连；
   - shell 语法、变量、重定向、`/dev/null`、PTY 行编辑/Tab 补全/别名/退出码；
   - 现代 SFTP `scp` 与 `sftp` 批处理、legacy `scp -O` 文件与递归目录字节一致；
   - 客户端 `RekeyLimit=16K` 与服务端 >1 MiB rekey（校验大文件字节一致与 `rekey complete` 日志）；
   - `ssh -L`/`ssh -R`（主机 echo server + QEMU hostfwd，后台 ssh 以独立 `setsid` 进程组启动并按 PID 清理）；
   - `vela-top`/`vela-ed` 版本/帮助/渲染/交互退出与 `:wq` 保存。
3. xv6 `usertests -q`（Debug/ReleaseSafe）：完整进程/VM/文件系统/管道回归，并含 `ptytest`、`renamelseektest`、`loopbacktest`（主动 connect、回环数据、`shutdown(SHUT_WR)` 半关闭）；`USERSTACK=3` 同时满足 `bigargtest` 与 `sshd` 栈峰值。另手工验证 6 路并发 SSH 会话，以及用 `kill` 终止一个 worker 后父进程日志 `sshd: worker ... exited; restarting` 且服务自动恢复。
4. 单元测试：`zig test kernel/net/rndis.zig` / `ncm.zig` / `dhcp.zig` / `kernel/fs/sdprobe.zig`（RNDIS/NCM/DHCP/SD 探测）。
5. 文件系统/持久化：`tools/make_persistent_sd.py` 生成 768 MiB 镜像（含预建 `/console`、`/dev`、`/dev/null`）并复核超级块/日志/位图/根 inode/根目录；`--base/--out` 只写 p2 并复核 MBR/p2 超级块；QEMU 已覆盖 768 MiB 只读首启、断电重启持久化、日志回放与大文件多图回收（`usertests bigdisk`）；**Duo 64M 实机已验证 SDHCI p2 持久根盘读写、断电持久化与 `usertests writebig` 回收**；Duo 256M SDHCI 与 254 MiB 内存扩展仍待实机（见 `PERSISTENT_SD.md`、`DUO256.md`）。
6. 硬件：按 `docs/DUO64.md`、`docs/DUO256.md` 清单验证；`duo-image` 的 FIT 结构/配置名/DTB 哈希/LZMA 内容用 `dumpimage`/解包校验。上述新 SSH/shell/工具功能在实机上均未验证。
