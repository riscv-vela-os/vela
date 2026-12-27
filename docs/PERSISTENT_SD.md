# 可选持久化根文件系统（microSD p2 / SDHCI）

默认构建下，Vela 把 4 MiB 的根文件系统（xv6 日志 FS）内嵌在 `Image`/`boot.sd` 中，运行时复制到 RAM，重启后修改丢失。自 **v1.1.0** 起提供可选的 **SDHCI PIO 块设备驱动**与 **持久化根文件系统**：当 microSD 卡的 MBR 分区 2（p2）中存在一个格式/布局校验通过的 Vela 文件系统时，内核直接以 p2 为根盘；否则（包括官方镜像原来的 ext4 p2）**自动回退到内嵌 RAM 盘**，绝不自动格式化或改写 p2。

> **状态**：自 **v1.1.0** 起包含在 Release 资产中：Duo 64M 默认整卡镜像 `vela-duo64-v1.1.0.img.zip` 预置持久化 p2（另有保留官方 ext4 p2 的 `vela-duo64-v1.1.0-ramdisk.img.zip`）；`v1.0.0` Release 资产保持不变。内核代码、主机侧镜像生成与校验、SD 探测单元测试、QEMU 文件系统/持久化/日志回放/大文件回收回归均已通过；**SDHCI 持久化 p2 根盘已在 Milk-V Duo 64M（CV1800B）实机验证读写、断电持久化与 600 块双级间接文件回收**（见第 8 节），Duo 256M 仍待实机验证。首次尝试自定义镜像请使用备用 SD 卡并保留原镜像。

## 1. 设计概览

- 控制器：CV1800B/SG2002 的 SDHCI（`cv-sd@4310000`，基址 `0x04310000`），寄存器/PHY 初始化按 vendor CV180x/CV181x 差异处理（Duo 64M 与 Duo 256M 的 pinmux 功能选择偏移不同；两者各自启用对应配置，MSHC_CTRL 的 DS/HS 位 1/8/9 与 PHY 延迟/配置按 vendor Linux 驱动设置）。
- 传输方式：仅单块 PIO（每次 512 字节扇区），4-bit 数据宽度，默认速度（约 23.4 MHz，由 375 MHz PLL 分频）；不使用 DMA/中断，避免依赖 PLIC 与内存对齐约束。命令会检查 SD 卡 R1 错误位（地址/越界/写保护/CRC 等），命令与数据阶段均有超时和 soft-reset。
- 根盘探测（`kernel/driver/sdhci.zig` + `kernel/fs/sdprobe.zig`）：
  1. 初始化控制器/卡并读取 MBR 扇区 0，要求 `0x55AA` 签名；
  2. 只检查 **分区 2**（官方 Linux rootfs 槽位），LBA 范围与文件系统区段不得越过 p2 或 32 位 LBA；
  3. 读取 p2 起始扇区后偏移 1024 字节（sector p2+2；Vela FS block 1 开头的 32 字节超级块）；
  4. 校验 magic `0x10203040`、总块数（`>=64`）、日志块数（必须等于内核 `param.log_size=128`）、inode 块数（必须匹配 68 字节 `dinode` / 15 inodes/block）、日志/位图/inode 起始块、`n_blocks` 计数、`bitmap_blocks + 8 <= log_size` 的大文件释放日志安全约束，以及所有元数据区域边界（不得越出 `size`）；
  5. 读取日志头扇区（FS block 2 的首 512 字节）并校验 `n <= 127`，每个被记录的日志 home block 必须位于 `inode_start..fs_blocks-1`（不能是 boot/superblock/journal 区，否则回放可能覆盖元数据或造成缓冲区别名死锁），且同一事务内不得有重复 block 号；
  6. 读取第一个位图块并校验元数据块 `0..data_start-1` 全部标记为已分配，防止损坏的位图让分配器覆盖超级块/日志/inode/位图；
  7. 读取 inode 1 所在扇区，校验根 inode：目录类型、major/minor 为 0、`nlink >= 1`、大小对齐 16 字节 `dirent` 且不超过单文件上限、所有 14 个直接/间接块指针要么为 0 要么位于数据区且互不重复；
  8. 读取根目录第一个数据块（2 个扇区），校验 `.`/`..` 目录项和所有非空目录项的 inode 号都 `< n_inodes`，并确认根目录数据块在对应位图中标记为已分配；
  9. 全部通过才返回根盘；任何失败（无卡、无 p2、ext4、旧格式、损坏）都回退到内嵌 RAM 盘，不中断启动。
- 写入边界：`disk.zig` 对块号做 `blockno < fs_blocks` 检查，并保证所有扇区运算在 u32 LBA 与 p2 范围内；p2 之外（MBR、p1 的 `fip.bin`/`boot.sd`、分区表）不写入。
- 日志回放：`journal.tryRecover()` 在挂载时再次校验日志头（块号范围、不得指向元数据、不得重复），只回放合法的 home block，随后清零日志头。损坏镜像在探测阶段就会回退 RAM 盘。
- 默认/回退行为：官方 ext4 p2（以及 Duo 64M `-ramdisk` 整卡镜像、Duo 256M 整卡镜像）magic 不匹配，启动时自动回退内嵌 4 MiB RAM 根文件系统（掉电丢失）；Duo 64M v1.1.0 持久化整卡镜像则预置 Vela p2，启动后 `df` 显示 `sd0`。

## 2. 文件系统布局、容量与首次启动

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
- **目录项**：沿用 xv6 14 字节文件名上限；持久化工具打包 `misc/README`、`zig-out/user/_*`（去掉前导 `_`，例如 `_sh` → `sh`）以及原生工具 `vela-top`、`vela-ed`、`vela-httpd`（默认 34 个文件）。
- **预建设备节点**：`make_persistent_sd.py` 通过 `VELA_MKFS_DEVTMP=1` 让 mkfs 预创建 `/console`（major 1）、`/dev` 目录与 `/dev/null`（major 2）。因此用生成的持久化镜像启动时，`init` 的 `open("console")`/`mkdir("dev")`/`mknod("dev/null")` 都命中已存在条目（失败路径不产生写事务），**首次只读启动不会写 SD 卡**；真正创建/修改文件后才产生第一个日志事务。若手工构造不含这些节点的 p2 镜像，第一次启动会由 `init` 创建它们并写卡一次。
- **日志与一致性**：日志从 30 块扩到 128 块，块缓存从 30 扩到 160 块；文件系统写事务串行化（同一时刻至多一个写事务）。原因是一个大文件删除/截断可能触及 97 个位图块，必须让单个事务独占整个日志（最多 127 个日志槽位）而不能被并发事务挤爆；`journal.write` 先对同一事务内重复块做吸收，再检查日志容量。普通 `File.write` 仍按 `MAXOPBLOCKS` 分块，以避免单个写操作占满日志。
- 没有磁盘级 `fsck`；挂载时会按 xv6 日志规则回放已提交事务。不要手动改镜像内的元数据。

## 3. 生成镜像与工具

先构建用户程序与 `mkfs`（使用默认 `zig-out`）：

```bash
zig build mkfs user
```

`zig build user` 会生成 `_*` 用户程序及 `vela-top`、`vela-ed`、`vela-httpd`。

### 3.1 只生成独立的 p2 文件系统镜像（768 MiB）

```bash
python3 tools/make_persistent_sd.py --fs-out vela-persistent-fs.img
# 可选：--inodes 4096（默认）、--blocks 786432、--mkfs / --user-dir、--force
```

脚本会检查用户程序是否齐全（至少需要 `len(files)+5` 个 inode，含 3 个预创建节点）、调用 `mkfs`，并再次校验生成镜像的超级块几何、日志头为空、元数据位图、根 inode 全部块指针、根目录首块与已分配位，避免生成内核会拒绝的镜像。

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

- `--base` 只读；`--out` 必须是新文件（或加 `--force` 覆盖）。脚本拒绝 `--out` 与 `--base` 相同，避免误改原始镜像；会检查 MBR 分区 2 不与其它主分区重叠、整卡镜像足够大，并在写入后复核 MBR 与 p2 超级块。
- 新镜像会复制基础镜像，并**只覆盖 MBR 分区 2 的数据区**（较小 `--blocks` 时把 p2 剩余尾部清零）；MBR 与 p1（`fip.bin`/`boot.sd`）逐字节保持不变，因此仍按正常流程烧录，并可用对应型号的 `boot.sd` 更新内核。
- 若基础镜像的 p1 还是旧 `boot.sd`，需另外把最新构建的 `boot.sd` 写入 p1（保留 `working_fip.bin`/已验证的 `fip.bin`）。
- p2 中原有 ext4 rootfs 在此新镜像里被 Vela 文件系统替换（官方 Linux 系统将不再能从这张卡启动 Linux；需要时用原始官方镜像重新烧录）。
- 旧文件系统不会自动迁移。若以后内核的 FS 布局（`dinode` 大小、日志块数等）变化，需重新运行本工具生成 p2；内核会拒绝不兼容的布局并回退 RAM 盘。

### 3.3 烧录与启动

按 [FLASHING.md](FLASHING.md) 的方法烧录生成的整卡镜像（或仅用发布整卡镜像 + 写入 p2；常规用户建议直接用上面生成的整卡镜像）。启动时串口（若已连接）应出现：

```text
[INFO ] sdhci   | SDHCI: persistent Vela root on p2 (LBA 40001, 786432 blocks = 768 MiB, 4096 inodes)
```

（日志中的 `LBA 40001` 是十六进制，等于官方 p2 起始 LBA 262145。）登录后执行 `df`，根文件系统源应显示为 `sd0`（RAM 回退时为 `ramfs`）：

```text
Filesystem     1K-blocks    Used Available Use% Mounted on
sd0                 786432    1474    784958   1% /
Inodes:               4096      39      4057   (total/used/free)
```

此后创建/修改的文件（例如 `echo hello > /note`，`cat /note`）在断电重启后仍应存在。若要确认确实使用了 SD 卡，可在重启后读取该文件，并观察启动日志中的 `sdhci` 行。

## 4. 回退与故障排查

| 现象 | 说明/处理 |
|---|---|
| 启动日志出现 `SD partition 2 has no compatible Vela filesystem (...); using RAM disk` | 正常回退（例如 p2 仍为 ext4，或持久化镜像未写入/几何不匹配）。系统继续用内嵌 4 MiB RAM 根文件系统 |
| 出现 `SD bitmap ... rejected` / `SD journal header rejected` / `SD root inode rejected` / `SD root directory ... rejected` | p2 有 Vela magic 但元数据校验失败（损坏/半写入/旧格式），已安全回退 RAM 盘；用原始镜像重新生成/写入 p2 |
| 出现 `SDHCI controller initialization failed` / `no SD card detected` / `SD card initialization failed` | SDHCI 初始化失败，自动回退 RAM 盘。检查卡是否插好、卡是否支持默认速度/单块 PIO、启动日志与硬件版本 |
| 出现 `SDHCI: persistent Vela root on p2` 后 `df` 仍显示 `ramfs` | 说明挂载前/后发生不一致，记录串口日志；本系统无 dmesg，看串口 |
| 启动后 `df` 显示 `sd0` 但文件重启丢失 | 确认没有把文件写在 `/tmp` 等易失位置（本系统没有 tmpfs，所有路径都在根 FS）；确认重启的是同一张 SD 卡 |
| 启动/RAM 异常 | 用原官方/发布镜像恢复；持久化只改 p2，不会破坏 p1 的 `fip.bin`/`boot.sd` |

## 5. 更新持久化卡上的用户程序

持久化根文件系统里保存的是生成镜像时打包的用户程序（`init`、`sh`、`sshd`、`scp`、`top`、`vela-top`、`vela-ed`、`vela-httpd` 等）及预建的 `/console`、`/dev`、`/dev/null`。只替换 p1 的 `boot.sd` **不会**更新 p2 里的这些程序；需要重新运行 `tools/make_persistent_sd.py` 生成新 p2 并重新烧录（或把新 FS 写入 p2），这会清除 p2 中已有的用户文件。若想保留数据，请先在旧系统里把文件传输到主机（v1.1.0 已内置 legacy `/scp` 与 SFTP，可在 QEMU/可信直连环境用 `scp`/`sftp`；rekey/SFTP/SCP 等扩展主要在 QEMU/主机回归验证）。

## 6. 限制与安全边界

- **校验范围**：挂载前严格校验 MBR、p2 范围、超级块布局、日志头、元数据位图、根 inode 与根目录首块；**不是完整 fsck**。其余目录/文件 inode、间接块和已提交日志数据没有校验和或全面一致性检查；如果卡被恶意/严重损坏且通过了首块校验，后续路径解析或写操作可能遇到坏指针并触发内核 panic 或数据损坏。不要挂载来源不可信或物理损坏的卡。
- **运行时 I/O 错误**：挂载期间拔卡或 SD 卡 I/O 错误会触发内核 panic（与 virtio 根盘写失败的处理一致）；没有重试队列、写缓存/掉电完整性保证或热插拔恢复。请在断电后插拔。
- **无加密/无权限隔离**：所有文件以 root 身份可读写；持久化数据是明文的；没有文件权限、配额、磁盘加密或写保护。不要在上面存敏感数据。
- **容量与性能**：单文件最大约 64.26 MiB；inode 总数 4096；默认 PIO 4-bit 单块、约 23.4 MHz，无 DMA，顺序吞吐和随机延迟显著低于 Linux 的 SDHCI DMA 驱动；`df` 需要扫描位图（97 块）与 inode（4096 个），比 RAM 盘慢一些。
- **事务串行**：为保证大文件释放时日志不溢出，文件系统写事务串行执行；不影响正确性，但并发写性能有限。
- **首次只读启动**：仅当使用当前 `make_persistent_sd.py`（带 `VELA_MKFS_DEVTMP=1`）生成并预置设备节点的镜像时，首次启动不产生写事务；手工镜像可能由 `init` 补建 `/dev` 节点而写卡一次。
- **保留自己的 p2 备份**：如果同张卡还要用于官方 Linux 系统，先做整卡镜像备份；不要在唯一重要数据的卡上测试。

## 7. 与官方分区/引导的关系

- p1 FAT 与 `fip.bin` 完全保留；`boot.sd` 仍是 FIT 内核，U-Boot 流程不变。
- 只有 p2 内容被替换为 Vela FS：包括 v1.1.0 Duo 64M 持久化整卡镜像（`vela-duo64-v1.1.0.img.zip`）以及用户主动用 `tools/make_persistent_sd.py --base ... --out ...` 生成的镜像；`-ramdisk` 与 Duo 256M 镜像保留官方 ext4 p2，内核默认不会修改官方 ext4 p2。
- v1.0.0 发布镜像的 p2 仍是官方 ext4，SDHCI 探测会按预期回退 RAM 盘；v1.1.0 Duo 64M 持久化整卡镜像的 p2 是 Vela FS；v1.1.0 `-ramdisk` 与 Duo 256M 镜像的 p2 仍是官方 ext4。

## 8. 实机验证清单与状态

1. 备份原卡/原镜像，使用备用 microSD 卡；先烧录 v1.1.0 Duo 64M 持久化整卡镜像（`vela-duo64-v1.1.0.img.zip`）确认板子、USB 网络/SSH 与 `df` 的 `sd0` 正常。
2. 重新烧录持久化整卡镜像（`--base` 指向同型号官方镜像/含正确 `fip.bin` 的基础镜像，`--out` 为新文件），保持 `boot.sd` 与 `fip.bin` 正常（Duo 64M 使用已验证的 `working_fip.bin`，hash `00efa0634cf887aa77fc1e35be8b732902f4778c57ac3e5b9cc92dc798469680`）。
3. 上电观察蓝灯/网络；若能接串口，记录完整启动日志，重点查找 `[sdhci]` 行：
   - 出现 `SDHCI: persistent Vela root on p2 ...`：继续 `ssh root@192.168.42.1`（密码 `milkv`）执行 `df`，应看到 `sd0`；执行 `echo vela-persist-test > persist.txt`，断电重启后 `cat persist.txt` 应仍存在。
   - 出现 `using RAM disk`：说明探测/布局未通过但系统已安全回退；记录日志确认是 `no compatible Vela filesystem` 还是控制器/卡初始化错误。
4. 测试边界（在备份好数据的前提下）：创建 >8 MiB 文件（跨多个位图块，如 `usertests bigdisk` 或复制多个文件合并），`ls`/`cat`/`rm` 验证，`df` 检查可用块回收；重启验证持久化。
5. 若失败，重新烧录原始镜像/官方基础镜像恢复；保留串口日志（如有）用于定位 SDHCI 寄存器时序、卡兼容性或 pinmux 差异（Duo 64M 用 CV180x pad 偏移，Duo 256M 用 CV181x pad 偏移）。

**当前实机结果（2026-12-27，Duo 64M / CV1800B + 31.3 GB microSD）**：通过。

- 使用官方 1 GiB 基础布局（p1 FAT16 128 MiB + p2 ext4 768 MiB，p1 保留已验证的 `working_fip.bin` / `fip.bin` hash `00efa063...`）并在 p2 写入 Vela FS、p1 更新为最新 ReleaseSafe `boot.sd` 后启动；串口未连接，通过临时构建的内核日志读取程序确认探测日志并定位/修复了超级块扇区解析 bug（32 字节超级块完整位于 p2+2 扇区开头，旧代码错误地把后 16 字节从下一扇区拼接，见第 9 节）。
- 修复后实机启动：`SDHCI: persistent Vela root on p2 ...`，`df` 显示 `sd0  786432  1474  784958 1%`、`Inodes: 4096 39 4057`，`free` 显示 13,327 页（约 52.06 MiB）；首次只读启动前后 p2 用量保持 1474 块/39 inode（`/console`、`/dev`、`/dev/null` 为镜像预建，未触发起始写事务）。
- 写入 `/persist.txt`、`/persist2.txt` 后拔插 USB-C 断电重启（`uptime` 归零），两文件内容仍在；`rm` 后 `df` 回到 1474 块/39 inode，空间正确回收。
- 实机执行 `usertests writebig`：600 块文件（跨直接/单级间接/双级间接两个叶块）写入、读回校验、删除并检查 `fsinfo` 无块泄漏，全部通过。
- Duo 256M（SG2002）与真实串口日志输出尚未在实机覆盖（共享代码路径已在 QEMU 回归）。

## 9. 实现依据与单元/主机/QEMU 验证

- 参考（仅依据公开寄存器/文档行为重写，未复制 GPL 代码）：
  - vendor U-Boot `cvi_sdhci` 与 vendor Linux `drivers/mmc/host/cvitek/sdhci-cv180x.c`/`sdhci-cv181x.c`（CV180x/CV181x pad、power switch、PLL、vendor MSHC/PHY 寄存器，DS/HS MSHC_CTRL bit1/8/9）；
  - 主线 Linux `drivers/mmc/host/sdhci.c`/`sdhci-of-dwcmshc.c` 的 SDHCI 规范寄存器语义、R1 状态位与 PIO 状态检查；
  - 官方 DTB `cv-sd@4310000`（基址 `0x04310000`、`cvitek,cv180x-sd`/`cvitek,cv181x-sd`、`64_addressing`、`reset_tx_rx_phy`、`pll_index=6`、`pll_reg=0x3002070`、`src-frequency=375000000`、`no-1-8-v`）与官方镜像 MBR（p2 `LBA 262145`，`1572864` 扇区）。
- 已执行的逻辑/主机/QEMU 验证：
  - `zig test kernel/fs/sdprobe.zig`（5 个测试）：MBR/分区 2/超级块解析，拒绝非法 magic、尺寸、布局、越界、日志约束与损坏 MBR；日志头 `n`/块号范围/禁止元数据 home block/重复块校验；根 inode 类型/头字段/大小/对齐/全部块指针范围与去重；根目录 `.`/`..`/目录项 inode 范围与元数据位图/块已分配校验；
  - `tools/make_persistent_sd.py --fs-out` 生成真实 768 MiB 镜像（786432 块、4096 inode、128 日志块、97 位图块、34 个文件 + 3 个预建设备节点），并镜像内核规则复核超级块/日志头/位图/根 inode/根目录；`--base/--out` 验证 MBR 与 p1 不变、p2 为新 FS；
  - QEMU 768 MiB 文件系统：首次只读启动后镜像 SHA-256 不变；写入 `/persist.txt` 后 SIGKILL 断电并重启仍可读，删除后空间回收；手工构造已提交日志事务验证 `journal.tryRecover()` 回放并清零日志头；`usertests bigdisk` 在 768 MiB 镜像上分配/校验/删除 9000 块文件并确认 `free_blocks`/`free_inodes` 无泄漏（4 MiB ramfs 自动跳过）；
  - 回归：`tools/test-qemu.sh`（`qemu`/`qemu-sbi`/`qemu-ramdisk` 的 Debug 与 ReleaseSafe）、`usertests -q`（Debug/ReleaseSafe，qemu 与 qemu-ramdisk）均通过；`vela-top`/`vela-ed`/`vela-httpd` 默认构建并打包进持久化 p2。
- 实机验证（Duo 64M）：控制器初始化、卡初始化（OCR `0xc0ff8000` SDHC、4-bit、25 MHz 默认速度）、单块 PIO 读写、首次只读启动、文件/目录写删、断电重启持久化及 `usertests writebig` 600 块双级间接回收均通过。实机调试发现的超级块解析 bug 已修复：原 `probePartition2` 把 32 字节超级块错误地拆成 `p2+2` 的前 16 字节与 `p2+3` 的前 16 字节；实际超级块完整位于 `p2+2` 扇区开头（字节 1024..1055），现改为单扇区读取并更新了 `sdprobe` 回归测试。
- v1.1.0 Release 资产：Duo 64M 持久化整卡 `vela-duo64-v1.1.0.img.zip`（p2 预置 Vela FS，已实机验证）、Duo 64M `vela-duo64-v1.1.0-ramdisk.img.zip`（保留官方 p2，回退 RAM）、Duo 256M `vela-duo256m-v1.1.0.img.zip`（保留官方 p2，尚未实机验证）、对应 `boot.sd` 与 `SHA256SUMS`。首次实机结果见第 8 节。
- 待实机验证：Duo 256M（SG2002）上的同一路径（CV181x pinmux/PHY 配置）、真实串口启动日志；主机/QEMU 已覆盖日志回放、768 MiB 只读首启/断电持久化/`bigdisk` 9000 块多图回收。
