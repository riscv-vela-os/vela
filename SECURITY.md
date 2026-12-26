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
- **SSH 子集**：仅支持 `curve25519-sha256`、`ssh-ed25519`、`aes128-ctr`、`hmac-sha2-256`、密码认证；
  不支持 rekey、`scp/sftp`、端口转发、X11、agent、多用户、chroot 或权限隔离。shell 以 root 身份
  运行，可读写整个（RAM）文件系统。
- **资源与拒绝服务**：`sshd` 单进程串行处理连接，空闲或恶意会话会阻塞后续连接；无连接数/时长限制、
  无审计日志、无速率限制器（仅单连接认证失败 6 次后断开）。内核网络栈为精简实现，未经完整模糊测试，
  不要将 TCP 22 或 USB 网卡桥接到不可信网络。
- **内存安全**：内核在 `ReleaseSafe` 下保留 Zig 边界检查，`sshd` 以 `ReleaseSafe` 编译并剥离调试
  符号；但 C 用户程序、内核中 C 风格共享代码与协议实现并非形式化验证，且没有 ASLR、栈保护
  （freestanding xv6 用户程序无 libc stack canary）或 W^X 强化。
- **USB/DHCP**：板端在 `192.168.42.1/24` 上运行 DHCP 服务器且不提供路由/DNS；同一 USB 链路上的
  主机都在同一二层广播域内，请仅连接可信主机。
- **硬件验证**：截至 v1.0.0，Milk-V Duo 64M（CV1800B）已实机验证 FIT 启动、蓝灯心跳、DWC2/CDC-NCM
  枚举（macOS）、DHCP 与 SSH 登录；**Milk-V Duo 256M（SG2002）尚未在实机上验证**，且串口、Linux/Windows
  主机、RNDIS 模式未在本次实机验证中覆盖。共享代码中仍可能存在未发现的缺陷，尤其是在未覆盖的硬件与主机组合上。
  不要将本系统用于依赖安全隔离或高可用性的场景。
- **Duo 64M 内存边界**：CV1800B 顶部 `0x83f40000..0x84000000` 是 C906L FreeRTOS 保留区；内核
  `phy_stop=0x83f40000` 刻意不管理该区。若自行修改内存边界常量，可能破坏协处理器系统。
- **USB 网卡同网段**：Duo 64M / Duo 256M 默认均为 `192.168.42.1/24` 且运行 DHCP；不要把 USB 网卡
  桥接到不可信网络，也不要在同一主机上同时无隔离地连接两块板卡。

## 已实现的加固措施

- `sshd` 使用 Zig `ReleaseSafe` 编译，保留数组/切片边界与整数溢出检查（解析异常会终止该进程而非继续
  带内存破坏运行），并 strip 调试符号。
- 用户名、密码与 SSH 记录层 HMAC 比较使用常量时间比较（`timingSafeEql`）。
- 单连接最多 6 次认证失败；超过后发送 `SSH_MSG_DISCONNECT`（reason 14）并关闭连接。
- SSH 报文长度、填充长度、NDP/NTB 长度、DHCP 选项与 TCP/UDP 负载均有显式边界校验；`ReleaseSafe`
  构建进一步兜底。
- `tools/test-qemu.sh` 覆盖错误密码拒绝、失败认证后仍可正常重连、SSH exec / pty / 重连与常用命令。

## 安全使用建议

1. 仅在可信 USB 主机或本机 QEMU 调试环境中运行；不要把 USB 网卡加入桥接网络或做端口映射到公网。
2. 只从官方仓库 Releases 下载预构建镜像并核对 `SHA256SUMS`；整卡镜像包含官方 Milk-V 基础镜像中的
   `fip.bin` 与未挂载的 p2 rootfs，烧录前确认来源可信。
3. 在任何共享环境使用前，修改 `user/sshd.zig` 的 `sshd_password` 与 `user/sshlib.zig` 的
   `HOST_KEY_SEED`，并重新构建、烧录 `boot.sd`。
4. 不需要 SSH 时，可在构建中移除 `sshd`（或禁止 `init` 启动它），仅保留串口控制台。
5. 不要把板端当作可信存储：根文件系统位于 RAM，掉电即丢失，且没有磁盘加密/权限隔离。

## 报告漏洞

请优先通过 GitHub 仓库的 **Security → Advisories → Report a vulnerability** 私密报告，避免在公开
issue 中披露可利用细节。请在报告中说明受影响版本/提交、复现步骤与影响范围；本项目为个人教学项目，
响应时间不作保证。
