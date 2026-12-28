# FlashLink 跨网连接与中继部署

Windows 和 Android 控制端通过 QUIC 隧道跨网串流。协调端交换签名消息，STUN 帮助双方发现地址。官方服务器不承载媒体。只有启用自己的 TURN/UDP 后，客户端才会尝试经该服务转发加密的串流。

请在自建协调端和所有设备上使用最新版本。一次性跨网配对码需要 `pair-quic-v1`，Android 7.1 声道需要 `paired-quic-audio-v1`。更新协调端时保留原来的证书、密钥和服务地址。

## Windows 电脑之间的跨网连接

两台 Windows 电脑可以在不同局域网中配对和连接。请在两端使用支持跨网配对的版本，并选择同一台信令服务器。默认使用官方信令协助双方找到彼此，官方服务不转发画面、音频或操作。能否直连取决于两端的网络条件，例如设备隔离、地址转换和防火墙规则都可能影响 UDP 通信。

1. 被控端打开「本机被控」，开启「允许其他设备连接本机」，点击「生成配对码」。仅将配对码提供给要授权的控制端。
2. 控制端打开「远程桌面」，选择「输入跨网配对码」或「连接新电脑」，在 2 分钟内输入一次性配对码。核对两端的确认码，一致后在被控端允许连接。已配对的电脑可直接点击「进入桌面」。
3. 若提示直连失败，先检查两端网络。需要中继时，在控制端打开「远程桌面 → 个人中继」，填写自己的 TURN/UDP 地址、用户名和密码。只需在控制端配置一次，对本机连接的所有电脑生效。没有服务器时，可参考下文的[自建个人中继](#自建个人中继)。
4. 勾选「启用个人中继」并保存，FlashLink 会优先直连，直连不可用时自动尝试中继。如需仅通过中继连接，可同时开启「始终使用此中继」。此时跨网配对和已配对设备的连接都依赖中继，即使中继不可用也不会改用直连。

首次配对后，控制端会等待被控端登记新授权，最多重试约 30 秒。已配对电脑通过跨网直连建立通道后，如果在首帧前出现网络故障，且已取得可用的个人中继地址，控制端会用已保存的授权再尝试一次中继连接。这个过程不会重复使用配对码或更改中继偏好。取消连接、授权失败、本机解码失败及播放开始后的中断都不会触发这次切换。

部署信令服务时，请同步更新 `tools/wan-probe/server`。配对码有效期仍为 2 分钟。已交付被控端的请求可在过期后继续完成原会话的应答和读取，最长 90 秒。过期后无法用该码发起新请求，取消或重新生成配对码会终止旧配对。

一次性配对码已使用但配对尚未完成时，请在被控端重新生成。若仍失败，展开「连接诊断」并复制信息。已进入 ICE 协商时，可按 `id` 对照被控端的 `%LOCALAPPDATA%\FlashLink\DemoHost\wan-diagnostics.log`。主机没有应答时，先检查被控端是否在线及信令配置是否一致。中继未分配地址时，核对凭据和 UDP 监听端口。已分配地址仍连不上时，检查两端到服务器的 UDP 可达性和中继端口段。

## 自建信令服务器

自建信令让控制端在其他网络中也能找到已配对的电脑。可以只自建信令、只配置个人中继，也可以将两项服务部署在同一台或两台 VPS 上。

1. 在有公网 IP 或域名的 Linux 服务器上，从 [FlashLink Releases](https://github.com/RicardoMin/FlashLink/releases) 下载 `FlashLink-Server-linux-x64.tar.gz`，解压后进入 `install-signal.py` 所在目录。预编译程序适用于 Ubuntu 22.04、Debian 12 及更新的 x86-64 系统。其他架构或较旧系统可在对应 Linux 环境从源码构建。

   ```sh
   cargo build --locked --release --manifest-path tools/wan-probe/server/Cargo.toml
   cd tools/wan-probe/server
   cp target/release/wan-coordinator .
   ```

2. 安装 Python 3 和 OpenSSL。**仅自建信令**时，安装器还需要 `coturn` 程序运行独立的 STUN 地址发现服务。在一台尚未安装 coturn 的新 VPS 上可执行以下命令，避免软件包自动启动默认的 TURN 实例。

   ```sh
   sudo systemctl mask --runtime coturn.service
   sudo apt-get install python3 openssl coturn
   sudo systemctl unmask --runtime coturn.service
   sudo systemctl disable --now coturn.service
   ```

   如果已经安装 coturn，保留正在使用的服务配置。只想复用现有 STUN 服务时，信令 VPS 只需要 Python 3 和 OpenSSL。

3. 选择一种方式运行安装命令。把 `signal.example.org` 换成两台设备都能访问的 VPS 域名或 IP。

   - **使用独立的信令和 STUN 服务**。允许云防火墙和主机防火墙入站 TCP 8443、UDP 3479。也可用 `--https-port`、`--stun-port` 自定义端口。

     ```sh
     sudo python3 install-signal.py signal.example.org
     ```

   - **复用已有个人 TURN 的 STUN 地址发现功能**。同机部署时两个域名可以相同。开放信令 VPS 的 TCP 8443，个人中继本身的端口见下一节。

     ```sh
     sudo python3 install-signal.py signal.example.org --external-stun stun:turn.example.org:3478
     ```

4. 执行 `sudo cat /etc/flashlink-personal-signal/client.json`。通过可信渠道把这段公开配置导入 Windows 主机的信令设置。安卓首次配对时选择「使用跨网配对码 → 使用自建信令」，粘贴同一份配置，点「导入」并核对地址。已配对的安卓设备可在对应电脑的高级连接设置中切换信令。个人 TURN 的中继凭据需要另行配置。

安装器会在本机检查证书、信令接口和 QUIC 能力。建议从外网再运行一次 `python3 check_signal.py client.json`，将最后一个参数换成公开配置的实际路径。此命令只读取服务能力，不创建配对或授权。若报告缺少能力，请更新正在运行的 `wan-coordinator` 并重启对应服务。还需确认外网能访问 STUN 的 UDP 端口。

安装器生成与域名或 IP 匹配的三年期 TLS 证书，配置文件包含服务地址、公开证书及其指纹。私钥 `server.key` 留在 VPS。协调器和独立 STUN 服务使用 systemd 动态用户运行并开机自启。相同参数重复安装可更新程序并重启服务，保留原有证书。可在 VPS 上查看 `systemctl status flashlink-personal-signal`，使用独立 STUN 时也可查看 `systemctl status flashlink-personal-stun`。本机验收后，再用移动网络从原设备卡连接，检查云防火墙及实际可达性。

仅需为其他服务管理器生成配置时，可执行 `python3 install-signal.py signal.example.org --prepare ./flashlink-config`。目录包含 `server.pem`、`server.key`、`client.json`，以及独立 STUN 模式下的 `stun.conf`。更换证书或服务地址前，应保留原目录备份，在新目录生成并部署配置，随后在两端重新导入。要恢复官方信令，请在两端各自选择官方服务器。

## 自建个人中继

**已有 TURN 服务**的用户，可直接在手机「设备详情 → 高级连接设置 → 自建 TURN 中继」填入服务器地址、用户名和密码，勾选「启用个人中继」后点「保存」。仅保存未启用的凭据时，连接仍只尝试直连。Windows 端保持运行即可，配对方式不变。直连可用时优先直连，选中中继时由个人服务器承担音视频和操作流量。打开「始终使用此中继」后，即使两端位于同一局域网，这台电脑的连接也会经指定服务器；中继不可用时会提示连接失败。

**只有 Linux 云服务器**的用户，可在有公网 IPv4、使用 systemd 的 Debian 或 Ubuntu 专用服务器上运行下面的安装命令。已有业务使用 coturn 时，请直接使用现有账号。

1. 安装依赖并获取三个部署文件。已有本仓库时，直接进入 `tools/wan-probe/server`，跳过下载。

   ```sh
   sudo apt-get install coturn python3 curl
   mkdir -p "$HOME/flashlink-turn-setup" && cd "$HOME/flashlink-turn-setup"
   base=https://raw.githubusercontent.com/RicardoMin/FlashLink/main/tools/wan-probe/server
   for file in install-personal-turn.sh configure-turn.sh coturn-relay.conf.sample; do
     curl -fsSLo "$file" "$base/$file" || exit 1
   done
   ```

2. 运行一次安装脚本。把 `10.0.0.5` 换成网卡 IPv4，把 `203.0.113.5` 换成公网 IPv4。公网地址直接配在网卡上时，两处填同一地址。可在末尾追加自定义监听端口（默认 3478）。

   ```sh
   sudo sh install-personal-turn.sh 10.0.0.5 203.0.113.5
   ```

   脚本为 coturn 生成个人账号、载入配置并设置开机启动。相同参数可重复执行，保留已有凭据。若检测到自定义 coturn 配置或账号，脚本会退出。

3. 在云防火墙和主机防火墙放行入站 **UDP 3478**（或指定的监听端口）和 **UDP 49160–49259**。使用云 NAT 时，这些端口需要保留原端口映射到本机。
4. 在服务器的私有终端运行 `sudo cat /etc/flashlink-personal-turn/client.txt`。将 `Server`、`Username`、`Password` 填入手机「自建 TURN 中继」，勾选「启用个人中继」并保存。从原来的设备卡连接，再到「高级连接设置」查看上次使用的路径。密码应只保存在自己的服务器和手机中。

若服务启动失败，可查看 `sudo journalctl -u coturn -n 50`。若仍无法连接，请核对两端能否向服务器发送 UDP，以及公网地址和防火墙端口段是否正确。取消「启用个人中继」并保存可暂时停用中继，点「移除中继」可清除凭据。

使用其他发行版或服务管理器时，可以只生成文件，再自行托管启动命令。

```sh
sh configure-turn.sh --personal 10.0.0.5 203.0.113.5 "$HOME/flashlink-personal-turn"
turnserver -c "$HOME/flashlink-personal-turn/coturn.conf"
```

## 已配对设备的跨网连接

主机用当前引擎端口和已授权设备的证书指纹向 `POST /v2/exchange` 签名登记。双方校验对端身份、签名、会话号、时间和候选地址。客户端只在 ICE 提名、QUIC 握手和会话绑定完成后记录路径。关闭协调端不影响已建立的媒体转发，重新连接和更新授权需要协调端在线。撤销授权由主机直接执行。

协调端仅为旧设备彼此通信保留旧签名格式校验，不执行媒体承载。新版主机使用 `poll-quic-only` 和 `quic=only`，本地也拒绝旧桥提议。首次配对授权不能直接升级为串流权限。测试见[信令矩阵](server/test_paired_transport.py)、[Windows 原生验证](../../docs/wan-quic-windows.md)和[端到端报告](../../docs/wan-quic-retirement.md)。

## 启动协调服务

需要 Rust 工具链、OpenSSL 和 [coturn](https://github.com/coturn/coturn)。以下 Linux 示例在当前目录创建独立的测试凭据。把示例地址换成客户端实际连接的 IP。使用域名时，将证书的 SAN 改为相应的 `DNS:主机名`。服务器需允许两端访问 HTTPS 和 STUN 的监听端口。

```sh
cargo test --locked --manifest-path tools/wan-probe/server/Cargo.toml
cargo build --release --locked --manifest-path tools/wan-probe/server/Cargo.toml
umask 077
mkdir -p build/wan-private
openssl rand -hex 32 > build/wan-private/token
openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=FlashLink-probe -addext subjectAltName=IP:192.0.2.1 -keyout build/wan-private/key.pem -out build/wan-private/cert.pem
tools/wan-probe/server/target/release/wan-coordinator --https 0.0.0.0:8443 --cert build/wan-private/cert.pem --key build/wan-private/key.pem --token-file build/wan-private/token
```

在同一台服务器的另一个终端从仓库根目录启动 coturn。配置文件只启用 UDP STUN 地址查询，不分配 TURN 中继地址。可用主机防火墙和云安全组分别允许 TCP 8443 与 UDP 3478。

```sh
turnserver -c "$PWD/tools/wan-probe/server/coturn-stun.conf.sample" --pidfile="$PWD/build/wan-private/coturn.pid" --userdb="$PWD/build/wan-private/coturn.sqlite"
```

**从 v1.1.0 的官方 TURN 部署迁移**时，先停止旧的 coturn 中继进程，现有的中继会话会随之结束。将它的服务启动配置改为上面的 `stun-only` 配置再启动，保持原有 UDP 3478 可达。移除协调服务启动命令中的所有 `--turn-*` 参数，再重启协调服务，保留原 HTTPS 端口、证书与私钥。检查服务管理器的开机启动项，确保重启后仍加载 STUN 配置。官方实例可撤销仅用于旧中继的 UDP 49160–49259 防火墙规则；个人服务器仍需自己的中继端口段。

验收时从外网发送 STUN Binding，确认能取回映射地址，再对同一监听端口发送 TURN Allocate，确认拿不到中继地址。对已配对设备同时检查两条路径：默认尝试 P2P，直连不可达时提示失败；在手机配置并启用自己的 TURN 后，可通过个人服务器上的中继候选建立加密通道。

原生依赖固定在 [CMake 配置](native/CMakeLists.txt)。本机验证入口见 [ICE 采集对照](../../docs/wan-quic-gathering.md)和[Android 播放测试](../../apps/android/test_wan_playback.py)。
