# 可选持久化根文件系统（microSD p2 / SDHCI）

默认情况下，Vela 把 4 MiB 的根文件系统（xv6 日志 FS）内嵌在 `Image`/`boot.sd` 中，运行时复制到 RAM，重启后修改丢失。`main` 分支新增了可选的 **SDHCI PIO 块设备驱动**与 **持久化根文件系统**：当 microSD 卡的 MBR 分区 2（p2）中存在一个格式/布局校验通过的 Vela 文件系统时，内核直接以 p2 为根盘；否则（包括官方镜像原来的 ext4 p2）**自动回退到内嵌 RAM 盘**，绝不自动格式化或改写 p2。

> **状态**：该功能与相关内核改动仍在 `main` 上，**尚未包含在 v1.0.0 Release 资产中**。内核代码、构建、主机侧镜像生成与校验、QEMU 文件系统回归均已通过；**SDHCI 在真实 Duo 64M / Duo 256M 上的读/写路径尚未实机验证**。首次尝试请使用备用 SD 卡并保留原镜像，详见第 8 节。

## 1. 设计概览

- 控制器：CV1800B/SG2002 的 SDHCI（`cv-sd@4310000`，基址 `0x04310000`），寄存器/PHY 初始化按 vendor CV180x/CV181x 差异处理（Duo 64M 与 Duo 256M 的 pinmux 功能选择偏移不同；两者各自启用对应配置）。
- 传输方式：仅单块 PIO（每次 512 字节扇区），4-bit 数据宽度，默认速度（约 23.4 MHz，由 375 MHz PLL 分频）；不使用 DMA/中断，避免依赖 PLIC 与内存对齐约束。
- 根盘探测（`kernel/driver/sdhci.zig` + `kernel/fs/sdprobe.zig`）：
  1. 初始化控制器/卡并读取 MBR 扇区 0，要求 `0x55AA` 签名；
  2. 只检查 **分区 2**（官方 Linux rootfs 槽位）；
  3. 读取 p2 起始扇区后偏移 1024..2047 字节（即 Vela FS 的 block 1 超级块）；
  4. 校验 magic `0x10203040`、总块数、日志块数（必须等于内核 `param.log_size=128`）、inode 块数（必须匹配 68 字节 `dinode` / 15 inodes/block）、位图起始块、`n_blocks` 计数，以及“位图块数 + 8 ≤ 日志槽位”的安全约束；
  5. 读取日志头扇区（FS block 2 的首 512 字节）并校验 `n ≤ 127` 且每个被记录的日志块号都在 `1..fs_blocks-1` 内，避免损坏的日志在 `fs.init()` 回放时写到分区外/错误位置；
  6. 读取 inode 1 所在扇区，校验根 inode 为目录（type=1）、`nlink ≥ 1`、大小合理且第一个直接块在文件系统范围内；
  7. 全部通过才返回根盘；任何失败（无卡、无 p2、ext4、旧格式、损坏）都回退到内嵌 RAM 盘，不中断启动。
- 写入边界：`disk.zig` 对块号做 `blockno < fs_blocks` 检查；p2 之外（MBR、p1 的 `fip.bin`/`boot.sd`、分区表）不写入。
- 默认镜像：官方 p2 是 ext4，magic 不匹配，所以用默认整卡镜像启动时行为仍是 RAM 根文件系统（掉电丢失）。

## 2. 文件系统布局与容量

持久化镜像由 `mkfs/mkfs.c` 生成，默认参数对应官方 p2 的 768 MiB（1572864 扇区 = 786432 个 1 KiB 块），4096 个 inode：

| 区域 | 块号 / 大小 | 说明 |
|---|---|---|
| boot block | 0（1 块） | 全零保留 |
| superblock | 1（1 块） | magic `0x10203040`，size/nblocks/ninodes/nlog/logstart/inodestart/bmapstart |
| journal | 2..129（128 块） | block 2 为日志头，最多 127 个日志数据块 |
| inode blocks | 130..403（274 块） | 每块 15 个 inode（`sizeof(dinode)=68`，块尾 4 字节填充） |
| bitmap blocks | 404..500（97 块） | 每块位图跟踪 8192 个 1 KiB 块（8 MiB） |
| data blocks | 501..786431（785931 块） | 约 767.5 MiB 可用数据空间 |

- **单文件上限**：`12 直接 + 256 单级间接 + 256×256 双级间接 = 65804 块 ≈ 64.26 MiB`（`67,383,296` 字节）。默认内嵌 4 MiB RAM 盘仍是 4096 块、200 inode、1 块位图。
- **目录项**：沿用 xv6 14 字节文件名上限；持久化工具打包 `misc/README` 与 `zig-out/user/_*`（去掉前导 `_`，例如 `_sh` → `sh`）。
- **日志与一致性**：日志从 30 块扩到 128 块，块缓存从 30 扩到 160 块；文件系统事务串行化（同一时刻至多一个写事务）。原因是一个大文件删除/截断可能触及 97 个位图块，必须让单个事务独占整个日志（最多 127 个日志槽位）而不能被并发事务挤爆；普通 `File.write` 仍按 `MAXOPBLOCKS` 分块，以避免单个写操作占满日志。
- 没有磁盘级 `fsck`；挂载时会按 xv6 日志规则回放已提交事务。不要手动改镜像内的元数据。

## 3. 生成镜像与工具

先构建用户程序与 `mkfs`（使用默认 `zig-out`）：

```bash
zig build mkfs user
```

### 3.1 只生成独立的 p2 文件系统镜像（768 MiB）

```bash
python3 tools/make_persistent_sd.py --fs-out vela-persistent-fs.img
# 可选：--inodes 4096（默认）、--blocks 786432、--mkfs / --user-dir、--force
```

脚本会检查用户程序是否齐全、调用 `mkfs`、并再次校验生成镜像的超级块几何与日志安全约束。

### 3.2 克隆官方/发布整卡镜像并替换 p2（推荐）

```bash
# 例：在官方 Duo 64M V1.1.4 镜像基础上生成持久化整卡镜像
python3 tools/make_persistent_sd.py \
  --base /path/to/milkv-duo-sd-v1.1.4.img \
  --out  vela-duo64-persistent.img

# Duo 256M 同理（使用官方 RISC-V V2 镜像作为基础）
python3 tools/make_persistent_sd.py \
  --base /path/to/milkv-duo256m-musl-riscv64-sd_v2.0.1.img \
  --out  vela-duo256m-persistent.img
```

- `--base` 只读；`--out` 必须是新文件（或加 `--force` 覆盖）。脚本拒绝 `--out` 与 `--base` 相同，避免误改原始镜像。
- 新镜像会复制基础镜像，并**只覆盖 MBR 分区 2 的数据区**；MBR 与 p1（`fip.bin`/`boot.sd`）逐字节保持不变，因此仍按正常流程烧录，并可用对应型号的 `boot.sd` 更新内核。
- p2 中原有 ext4 rootfs 在此新镜像里被 Vela 文件系统替换（官方 Linux 系统将不再能从这张卡启动 Linux；需要时用原始官方镜像重新烧录）。
- 旧文件系统不会自动迁移。若以后内核的 FS 布局（`dinode` 大小、日志块数等）变化，需重新运行本工具生成 p2；内核会拒绝不兼容的布局并回退 RAM 盘。

### 3.3 烧录与启动

按 [FLASHING.md](FLASHING.md) 的方法烧录生成的整卡镜像（或仅用发布整卡镜像 + 写入 p2；常规用户建议直接用上面生成的整卡镜像）。启动时串口（若已连接）应出现：

```text
[INFO ] sdhci   | SDHCI: persistent Vela root on p2 (LBA 40001, 786432 blocks = 768 MiB, 4096 inodes)
```

登录后执行 `df`，根文件系统源应显示为 `sd0`（RAM 回退时为 `ramfs`）：

```text
Filesystem      1K-blocks    Used Available Use% Mounted on
sd0                 786432     505    785927   1% /
Inodes:               4096      30      4066   (total/used/free)
```

此后创建/修改的文件（例如 `echo hello > /note`，`cat /note`）在断电重启后仍应存在。若要确认确实使用了 SD 卡，可在重启后读取该文件，并观察启动日志中的 `sdhci` 行。

## 4. 回退与故障排查

| 现象 | 说明/处理 |
|---|---|
| 启动日志出现 `SD partition 2 has no compatible Vela filesystem (...); using RAM disk` | 正常回退（例如 p2 仍为 ext4，或持久化镜像未写入/几何不匹配）。系统继续用内嵌 4 MiB RAM 根文件系统 |
| 出现 `no SD card detected` / `SD card initialization failed` / `controller reset timeout` | SDHCI 初始化失败，自动回退 RAM 盘。检查卡是否插好、卡是否支持默认速度/单块 PIO、启动日志与硬件版本 |
| 出现 `SDHCI: persistent Vela root on p2` 后 `df` 仍显示 `ramfs` | 说明挂载前/后发生不一致，记录串口日志；可用 `dmesg` 等（本系统无 dmesg，看串口） |
| 启动后 `df` 显示 `sd0` 但文件重启丢失 | 确认没有把文件写在 `/tmp` 等易失位置（本系统没有 tmpfs，所有路径都在根 FS）；确认重启的是同一张 SD 卡 |
| 启动/RAM 异常 | 用原官方/发布镜像恢复；持久化只改 p2，不会破坏 p1 的 `fip.bin`/`boot.sd` |

## 5. 更新持久化卡上的用户程序

持久化根文件系统里保存的是生成镜像时打包的用户程序（`init`、`sh`、`sshd`、`top` 等）。只替换 p1 的 `boot.sd` **不会**更新 p2 里的这些程序；需要重新运行 `tools/make_persistent_sd.py` 生成新 p2 并重新烧录（或把新 FS 写入 p2），这会清除 p2 中已有的用户文件。若想保留数据，请先在旧系统里把文件传输到主机（v1.0.0 没有内置 SCP，可用 SSH `exec` 读取输出或自行拷贝镜像中的文件；`main` 开发分支已内置 legacy `/scp` 与 SFTP，可在 QEMU/可信直连环境用 `scp`/`sftp`，但新功能尚未实机验证）。

## 6. 限制与安全边界

- **未实机验证**：`sdhci.zig` 的寄存器时序与 PIO 路径只经过代码审查、构建与主机/QEMU 侧非硬件测试；尚未在真实 Duo 64M / Duo 256M 上验证读/写。首次验证建议使用备用卡和官方基础镜像，保留原始镜像可恢复。
- **不是热插拔文件系统**：挂载期间拔卡或 SD 卡 I/O 错误会触发内核 panic（与 virtio 根盘写失败的处理一致）；没有重试队列/写缓存/热插拔恢复。请在断电后插拔。
- **无加密/无权限隔离/无 fsck**：所有文件以 root 身份可读写；持久化数据是明文的；没有文件权限、配额、磁盘加密或修复工具。不要在上面存敏感数据。
- **容量与性能**：单文件最大约 64.26 MiB；inode 总数 4096；默认 PIO 4-bit 单块、约 23.4 MHz，无 DMA，顺序吞吐和随机延迟显著低于 Linux 的 SDHCI DMA 驱动；`df` 需要扫描位图（97 块）与 inode（4096 个），比 RAM 盘慢一些。
- **事务串行**：为保证大文件释放时日志不溢出，文件系统写事务串行执行；不影响正确性，但并发写性能有限。
- **保留自己的 p2 备份**：如果同张卡还要用于官方 Linux 系统，先做整卡镜像备份；不要在唯一重要数据的卡上测试。

## 7. 与官方分区/引导的关系

- p1 FAT32 与 `fip.bin` 完全保留；`boot.sd` 仍是 FIT 内核，U-Boot 流程不变。
- 只有 p2 内容被替换为 Vela FS（且仅在用户主动使用 `tools/make_persistent_sd.py --base ... --out ...` 生成的镜像中）；内核默认不会修改官方 ext4 p2。
- 如果使用 v1.0.0 发布镜像，其 p2 仍是官方 ext4，SDHCI 探测会按预期回退 RAM 盘。

## 8. 首次实机验证清单（建议）

1. 备份原卡/原镜像，使用备用 microSD 卡；先烧录默认发布整卡镜像确认板子与 USB 网络/SSH 正常。
2. 重新烧录持久化整卡镜像（`--base` 指向同型号官方镜像，`--out` 为新文件），保持 `boot.sd` 与 `fip.bin` 正常。
3. 上电观察蓝灯/网络；若能接串口，记录完整启动日志，重点查找 `[sdhci]` 行：
   - 出现 `SDHCI: persistent Vela root on p2 ...`：继续 `ssh root@192.168.42.1`（密码 `milkv`）执行 `df`，应看到 `sd0`；执行 `echo vela-persist-test > persist.txt`，断电重启后 `cat persist.txt` 应仍存在。
   - 出现 `using RAM disk`：说明探测/布局未通过但系统已安全回退；记录日志确认是 `no compatible Vela filesystem` 还是控制器/卡初始化错误。
4. 测试边界（在备份好数据的前提下）：创建 >268 KiB 文件（跨单级间接到双级间接，例如用 `usertests writebig` 或复制多个文件合并），`ls`/`cat`/`rm` 验证，`df` 检查可用块回收；重启验证持久化。
5. 若失败，重新烧录原始镜像/官方基础镜像恢复；保留串口日志（如有）用于定位 SDHCI 寄存器时序、卡兼容性或 pinmux 差异（Duo 64M 用 CV180x pad 偏移，Duo 256M 用 CV181x pad 偏移）。

## 9. 实现依据与单元/主机验证

- 参考（仅依据公开寄存器/文档行为重写，未复制 GPL 代码）：
  - vendor U-Boot `cvi_sdhci`（CV180x/CV181x pad、power switch、PLL、vendor MSHC/PHY 寄存器）；
  - 主线 Linux `drivers/mmc/host/sdhci.c` 的 SDHCI 规范寄存器语义与块大小/计数/PIO 状态检查；
  - zuki/xv6-milkv-duo 的 CV180x/CV181x SDHCI 参考实现（行为参考）；
  - 官方 DTB `cv-sd@4310000`（基址 `0x04310000`、`cvitek,cv180x-sd`/`cvitek,cv181x-sd`、`cvitek,rtos_image` `fast_image` 区域）与官方镜像 MBR（p2 `LBA 262145`，`1572864` 扇区）。
- 已执行的逻辑/主机验证：
  - `zig test kernel/fs/sdprobe.zig`（4 个测试）：MBR/分区 2/超级块解析，拒绝非法 magic、尺寸、布局、日志约束与损坏 MBR；日志头 `n`/块号范围校验；根 inode 类型/链接/大小/首块校验；
  - `tools/make_persistent_sd.py --fs-out` 生成真实 768 MiB 镜像（786432 块、4096 inode、128 日志块、97 位图块、30 个文件），并用独立脚本校验超级块与 MBR/p1 不变；
  - QEMU 回归：`tools/test-qemu.sh`（`qemu`/`qemu-sbi`/`qemu-ramdisk`）、`usertests`（含 `writebig` 600 块跨双级间接两层叶块与 unlink 后 `fsinfo` 无泄漏检查）。
- 待实机验证：SDHCI 控制器初始化/卡初始化/4-bit 切换/PIO 读写在真实 Duo 64M 与 Duo 256M 上的表现（见第 8 节）。
