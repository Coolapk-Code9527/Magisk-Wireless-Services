# Magisk Wireless Services

三个零自带二进制、纯 Shell 的 Magisk 无线服务模块：借 root 管理器自带 BusyBox 与系统 adbd，把手机变成局域网内的 FTP / HTTP 文件服务，或开启固定端口的传统 TCP ADB。

> [!WARNING]
> **先看安全边界再安装。** 三个模块默认开机自启，协议均为明文（FTP / HTTP / legacy ADB），只能在可信局域网使用，不要在公共 Wi-Fi、酒店、公司等不可信网络开启。v2.0.0 已做分层收紧：默认只允许私网来源、FTP 默认只读、HTTP 默认随机密码 Basic Auth、ADB 默认拒绝无认证设备、手动停止后重启不自动重开。但明文传输可被同网段嗅探，这是方案固有上限；需要强安全请用系统无线调试（TLS+配对）、SFTP 或 VPN 内的服务。

## 模块一览

| 模块 | id | 默认端口 | 用途 | v2 默认 |
| --- | --- | --- | --- | --- |
| [无线 FTP](ftp/) | `wireless_ftp` | 2121 | BusyBox `tcpsvd + ftpd`，匿名访问内部存储 | 只读、只绑局域网 IP、私网来源 |
| [无线 HTTP](http/) | `wireless_http` | 9527 | BusyBox `httpd` + 网页，按路径下载文件 | Basic Auth 随机密码、只绑局域网 IP、私网来源 |
| [无线 ADB](adb/) | `wireless_adb` | 5555 | 传统 TCP ADB 固定端口，描述显示连接命令 | RSA 授权、私网来源、无认证设备拒绝开启 |

每个模块独立刷入、独立开关（模块卡片「操作」按钮，需 Magisk 28+；KernelSU/APatch 有 Action 机制但本项目未实机验证），互不依赖。配置都在模块目录 `config.sh`，升级保留；手动停止的状态也会保留，重启不擅自重开。

## 安装

从 [Releases](https://github.com/Coolapk-Code9527/Magisk-Wireless-Services/releases) 下载对应模块 zip，在 Magisk 中刷入并重启。升级请在 Magisk App 内刷入以保留 `config.sh` 与状态；Recovery 直刷会覆盖旧配置（含 HTTP 密码将重新生成）。模块描述会显示当前连接地址；HTTP 的账号密码点「操作」按钮查看（启动/状态输出中）。

也可以自行打包：

```sh
./build.sh          # 构建全部三个模块到 dist/
./build.sh ftp      # 只构建 FTP
```

## 兼容性

- Magisk：模块格式与脚本按 Magisk 规范编写；Action 按钮需 Magisk 28+，旧版只有开机自启。
- KernelSU / APatch：BusyBox 路径与脚本结构已做兼容处理，但**未实机验证**，欢迎反馈实测结果。
- FTP/HTTP 依赖管理器 BusyBox 编译包含 `tcpsvd`+`ftpd` / `httpd` applet，缺失时模块描述会报错。
- 未在真机矩阵验证前，不宣称全机型/全 ROM 兼容；SELinux 策略差异可能影响绑定端口、读存储与 iptables 规则。

## 许可

[MIT](LICENSE)。代码由 AI 协助编写与审查，欢迎 Fork、参考与提 PR；涉及网络暴露面改动的 PR 请说明安全影响。
