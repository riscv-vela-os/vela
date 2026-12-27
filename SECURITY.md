# 安全说明（Security Policy）

Vela 是一个用于教学、实验与个人调试的 RISC-V 操作系统（Milk-V Duo 64M / Duo 256M / QEMU）。
**它不是生产级安全系统，不应暴露在不可信网络或用于承载敏感数据。**

## 支持的版本

仅最新的 `main` 分支与最新 GitHub Release 接收安全修复；项目不提供 LTS 或历史版本安全维护。发布资产请从官方仓库 Releases 下载并用随附的 `SHA256SUMS` 校验；不要把来源不明的第三方修改镜像当作官方镜像使用。

## 威胁模型与设计边界

适用场景：可信主机通过 USB-C（CDC-NCM / RNDIS）或 QEMU 用户态网络（`hostfwd`）直连板端，
用于学习内核、网络栈、SSH 协议与嵌入式移植。

明确**不**提供以下保证：

- **默认凭据公开**：SSH 用户固定为 `root`，默认密码 `milkv`（与官方 Milk-V 镜像一致），
  静态写入 `user/sshd.zig` 的 `sshd_password`，并记录在公开文档中。首次用于任何共享/不可信环境前
  必须重新编译并修改密码（见下文）。
- **固定主机密钥**：Ed25519 主机密钥由 `user/sshlib.zig` 中公开的 `HOST_KEY_SEED` 确定性派生，
  不持久化、不随机生成；任何人都可以冒充服务器或解密录制的会话。没有主机密钥变更/校验机制。
- **弱熵源**：没有硬件 RNG。SSH 临时 X25519 密钥种子由 `uptime`、pid、栈帧地址、计数器与固定盐
  经 SHA-256 混合，不能抵御对启动时刻有精确观测的攻击者；不提供前向保密保证。
- **SSH 子集与权限**：支持 `curve25519-sha256`、`ssh-ed25519`、`aes128-ctr`、`hmac-sha2-256`、
  密码认证、客户端/服务端触发 rekey（服务端阈值 1 MiB）、`exec`/PTY `shell`、SFTP v3 子系统、
  legacy SCP（内置 `/scp`）与 TCP 端口转发（`-L`/`-R`）。不支持 X11、agent、chroot、多用户或权限隔离；
  shell、SFTP 与 SCP 均以 root 身份运行，可读写整个根文件系统（默认在 RAM；若启用可选持久化 SD 根盘
  则包括 p2 上的全部文件）。Rekey 只轮换会话密钥，不改变固定公开的主机密钥和静态密码。
- **端口转发与文件传输边界**：`ssh -L` 可让客户端经板端连接任意 IPv4 地址/端口（目标仅校验为 IPv4
  字面量或 `localhost`）；`ssh -R` 会在板端监听请求的 TCP 端口（最多 4 个，绑定所有接口，无来源 ACL、
  无端口白名单）。SFTP/SCP 路径以根 `/` 归一化且限制在 Vela 路径长度/句柄数内，但没有 chroot/配额/
  速率限制；SFTP 的 `setstat/fsetstat` 元数据修改是 no-op，不支持符号链接/硬链接/扩展属性。共享或
  不可信网络中的客户端可利用上述能力访问板端及相邻网络，必须仅允许可信客户端连接 SSH。
- **资源与拒绝服务**：`sshd` 父进程维护 **6 个持久 worker** 的 prefork 池，每个 worker 同时处理一个
  连接（每连接仍只支持一个 session 通道），监听 backlog 8。空闲或慢速握手会话会让 worker 保持忙碌，
  6 个连接即可占满连接池，后续连接排队或被丢弃；没有每连接握手超时、总连接数/时长配额、审计日志或
  速率限制器（仅单连接认证失败 6 次后断开）。每个 worker 约 550 KiB BSS 的独立地址空间（fork 复制），
  内存和进程表有界但会被空闲连接占用。SFTP 单连接最多 12 个打开句柄、64 KiB 输入/响应缓冲，legacy SCP
  限制单路径分量与目录深度。内核网络栈为精简实现，socket 表 32 项、收包队列 64 帧、每监听队列 8；
  6 worker 同时做端口转发/SFTP/系统工具时仍可能耗尽全局表，未经完整模糊测试；不要将 TCP 22/转发端口
  或 USB 网卡桥接到不可信网络。
- **内存安全**：内核在 `ReleaseSafe` 下保留 Zig 边界检查，`sshd` 以 `ReleaseSafe` 编译并剥离调试
  符号；但 C 用户程序、内核中 C 风格共享代码与协议实现并非形式化验证，且没有 ASLR、栈保护
  （freestanding xv6 用户程序无 libc stack canary）或 W^X 强化。
- **USB/DHCP**：板端在 `192.168.42.1/24` 上运行 DHCP 服务器且不提供路由/DNS；同一 USB 链路上的
  主机都在同一二层广播域内，请仅连接可信主机。
- **硬件验证**：截至 v1.1.0，Milk-V Duo 64M（CV1800B）已实机验证 FIT 启动、蓝灯心跳、DWC2/CDC-NCM
  枚举（macOS）、DHCP、SSH 登录/exec、`vela-httpd` `/health`/`/api/status` 以及 **SDHCI 持久化 p2 根盘**（读写、断电重启持久化、`usertests writebig` 回收）；**Milk-V Duo 256M（SG2002）尚未实机验证**，串口、Linux/Windows
  主机、RNDIS 模式、PTY 行编辑、SSH rekey/SFTP/legacy SCP/端口转发与 `vela-top`/`vela-ed` 交互也仍主要由 QEMU/主机回归覆盖，尚未逐项实机验证。Duo 256M 254 MiB 内存扩展尚未实机运行；文件系统 v2（68B dinode/双级间接/128 块日志）与写事务串行化已由 QEMU 及 Duo 64M 实机 `writebig` 覆盖。
  共享代码中仍可能存在未发现的缺陷，尤其是在未覆盖的硬件与主机组合上。不要将本系统用于依赖安全隔离或高可用性的场景。
- **Duo 64M 内存边界**：CV1800B 顶部 `0x83f40000..0x84000000` 是 C906L FreeRTOS 保留区；内核
  `phy_stop=0x83f40000` 刻意不管理该区。Duo 256M 顶部 `0x8fe00000..0x90000000`（2 MiB）是 RTOS
  `fast_image` 保留区；`phy_stop=0x8fe00000` 刻意不管理该区。若自行修改内存边界常量，可能破坏协处理器系统。
- **持久化根文件系统**：v1.1.0 Duo 64M 持久化整卡镜像（`vela-duo64-v1.1.0.img.zip`）预置 768 MiB Vela p2
  根文件系统（会替换官方 ext4 rootfs；如需保留官方 p2 请用 `-ramdisk` 镜像）；`tools/make_persistent_sd.py` 同样会
  覆盖 p2，只应在备份后的新镜像/备用卡上使用。SD 卡数据**无加密、无文件权限隔离、无 fsck、无写保护**，所有文件以
  root 可读写。挂载前虽校验 MBR/超级块/日志头/元数据位图/根 inode/根目录首块，但不是完整 fsck，其余目录/文件/日志
  数据没有校验和；挂载期间拔卡/介质错误会导致内核 panic（无热插拔恢复）。卡片丢失即数据丢失；不要把密钥、密码或
  个人敏感数据放在 p2。官方 ext4 p2 / 校验失败的 p2 会回退 RAM 盘。
- **`vela-httpd` 示例**：单进程、无 libc/无堆、4 客户端上限，提供未认证的 HTTP 状态接口（`/`、`/health`、`/api/status`），
  无 TLS/访问控制/配额；默认不自动启动，包含在 Duo64 持久化镜像中。启动后仅应绑定可信网络，不要暴露到不可信网络。
- **USB 网卡同网段**：Duo 64M / Duo 256M 默认均为 `192.168.42.1/24` 且运行 DHCP；不要把 USB 网卡
  桥接到不可信网络，也不要在同一主机上同时无隔离地连接两块板卡。

## 已实现的加固措施

- `sshd`、`vela-top`、`vela-ed` 使用 Zig `ReleaseSafe` 编译，保留数组/切片边界与整数溢出检查（解析异常
  会终止该进程而非继续带内存破坏运行），并 strip 调试符号；原生工具采用软件浮点，不依赖内核保存用户
  FPU 状态。
- 用户名、密码与 SSH 记录层 HMAC 比较使用常量时间比较（`timingSafeEql`）。
- 单连接最多 6 次认证失败；超过后发送 `SSH_MSG_DISCONNECT`（reason 14）并关闭连接。
- SSH 报文长度、填充长度、rekey 期间延迟缓冲（≤64 KiB）、通道窗口/包长、SFTP 包类型/字段长度/
  路径归一化/句柄数、legacy SCP 控制行/单路径分量/递归深度、NDP/NTB 长度、DHCP 选项、TCP/UDP 负载
  与内核管道/socket 队列均有显式边界校验；`ReleaseSafe` 构建进一步兜底。
- 内核 `File` 复用槽位时完整清零指针/标志（含 `nonblocking`）；socket 引入所有权规则避免已关闭连接
  的悬空槽位；`/dev/null` 使用独立 major 2 设备而非空指针特判；PTY master 非阻塞写按内核实际接受
  字节数更新 SSH 窗口。
- `sshd` 改为 6-worker 预派生并发模型：父进程只持监听 socket 并用 `wait(0)` 监督/回收 worker，任一
  worker 因 `ReleaseSafe` 边界检查失败或异常退出后立即补建，不会拖垮整个服务；各 worker 地址空间与
  `Server` 状态相互隔离，共享内核资源由自旋锁保护。内核相应将 socket 表扩至 32、accept 队列扩至 8、
  每进程 fd 表扩至 24、全局文件表 160、inode 缓存 128，避免并发 SFTP/forwarding 时资源表溢出或 panic。
- `tools/test-qemu.sh` 覆盖错误密码拒绝、失败认证后仍可正常重连、SSH exec / pty / 交互行编辑、
  并发 sessions（worker 池）、重定向与 `/dev/null`、SFTP `scp`/`sftp`、legacy `scp -O`、rekey（客户端
  RekeyLimit 与服务端 >1 MiB）、`ssh -L`/`-R`、顺序重连及 `vela-top`/`vela-ed`；`usertests` 覆盖 PTY、
  rename/lseek 与回环 TCP/`shutdown` 半关闭；`zig build ssh-host-test` 用同一协议库在主机验证。QEMU 中还
  手工验证 6 路并发连接及 worker 被杀后的自动补建。

## 安全使用建议

1. 仅在可信 USB 主机或本机 QEMU 调试环境中运行；不要把 USB 网卡加入桥接网络或做端口映射到公网。
2. 只从官方仓库 Releases 下载预构建镜像并核对 `SHA256SUMS`；整卡镜像包含 Milk-V 固件 `fip.bin`、
   官方 p2 rootfs（`-ramdisk`/Duo256 镜像）或预置 Vela 持久 p2（Duo64 持久镜像），烧录前确认来源可信。
   Duo64 持久镜像会替换 p2，`-ramdisk` 镜像保留官方 p2。
3. 在任何共享环境使用前，修改 `user/sshd.zig` 的 `sshd_password` 与 `user/sshlib.zig` 的
   `HOST_KEY_SEED`，并重新构建、烧录 `boot.sd`。
4. 不需要 SSH 时，可在构建中移除 `sshd`（或禁止 `init` 启动它），仅保留串口控制台。
5. 不要把板端当作可信存储：默认/RAM 根文件系统掉电即丢失；v1.1.0 Duo 64M 持久化整卡镜像与自定义 SD 持久根文件系统
   同样没有磁盘加密/完整性校验/权限隔离（SDHCI 在 Duo 64M 实机验证，Duo 256M 待验证）。不要在 p2 保存敏感数据；烧录
   持久化整卡镜像或运行 `tools/make_persistent_sd.py` 前备份整卡，确认目标设备/镜像无误（脚本本身拒绝覆盖 `--base`，只写新 `--out`）。
6. 不需要远程转发或文件传输时，不要把板端 SSH/转发端口暴露给不可信网络；端口转发可让被认证客户端
   以板端为跳板访问相邻网络，SFTP/SCP 可读写整个 `root` 文件系统。启用 `sshd` 前请评估网络隔离，
   并在共享环境前自行移除/裁剪相应功能或将板端置于可信 USB 直连网络。

## 报告漏洞

请优先通过 GitHub 仓库的 **Security → Advisories → Report a vulnerability** 私密报告，避免在公开
issue 中披露可利用细节。请在报告中说明受影响版本/提交、复现步骤与影响范围；本项目为个人教学项目，
响应时间不作保证。
