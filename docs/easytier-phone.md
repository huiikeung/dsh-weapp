# EasyTier 内嵌节点（鸿蒙 App 端）

手机端与 Tailscale「内嵌隧道」并列的第二条私有网络线路。网关侧见插件仓库的
`docs/easytier-node.md`（网关用 `easytier-core --no-tun` 起节点，把虚拟网地址暴露给手机）。
本文只讲**手机端**：页面、存储、引擎桥与选路接线。

## 为什么这样接

Tailscale 在 App 里的形态是「轻量引擎 + 本机 127.0.0.1 代理」：引擎在 App 进程内跑一个
用户态节点，`startFastProxyForWsUrl` 把 `ws://100.x:3081/ws/mobile` 换成本机 `ws://127.0.0.1:18080/...`。
EasyTier 完全复用这套形态：

```
网关下发 ws://10.126.126.1:3081/ws/mobile
        │  EasyTierTunnelStore.proxyUrlFor()
        ▼
本机引擎：127.0.0.1:18081  ──EasyTier 数据面──▶ 10.126.126.1:3081
```

- 不需要系统 VPN、不占 TUN（`--no-tun`），和 Tailscale 轻量引擎一样只在应用内转发；
- 手机与网关的虚拟 IPv4 同 `/24`（例如网关 `10.126.126.1`、手机 `10.126.126.2`）；
- 端口固定 `18081`（Tailscale 用 18080，两者互不冲突）。

## 代码结构

| 文件 | 作用 |
|---|---|
| `pages/EasyTierPage.ets` | 设置页：节点状态卡片（阶段/网络/虚拟 IP/对端/本机转发/开关/启停）、网络配置（网络名、密钥、虚拟 IPv4、对端节点、监听端口）、说明与引擎自检 |
| `services/EasyTierTunnelStore.ets` | 设置持久化（PreferencesStore）、阶段状态机（disabled/starting/ready/failed）、3 秒轮询引擎状态、发布 `easyTierStage` 等 AppStorage 键、`proxyUrlFor()` / `covers()` |
| `services/EasyTierBridge.ets` | NAPI 包装（`libtailscale_ohos.so` 里的 `etEngine*` 导出），全部入口做异常兜底 |
| `cpp/easytier_stub/*` | 引擎 C ABI 头 + 桩实现；真实引擎缺失时返回 `engine-not-built` |
| `cpp/napi_init.cpp` | `etEngineInfo/Start/Status/Forward/Stop` 五个 NAPI 导出 |
| `pages/SessionSettingsPage.ets` | 「EasyTier 内嵌节点」分组入口，显示 未启用/启动中/已连接/启动失败 |
| `pages/Index.ets` | 路由 `easytier`（也支持 `aa start --ps pageRoute easytier` 深链直达） |
| `native-core/.../GatewayClient.ets` | `setEndpointRewriter` / `setEndpointTunnelDetector` 两个注入点；连接前改写地址，且不把虚拟网地址当「局域网」在蜂窝下丢弃 |

## 引擎 C ABI（真实引擎要实现的部分）

```c
char* ETEngineInfo(void);                       // 'OK | easytier <版本>' / 'MISSING | <原因>'
char* ETEngineStart(network, secret, ipv4, peers, listenPort);  // 'OK | ...' / 'FAILED | <原因>'
char* ETEngineStatus(void);                     // {"state","ipv4","peers","error"} JSON
char* ETEngineForward(localPort, targetHost, targetPort);       // 127.0.0.1:<localPort> → 虚拟网目标
char* ETEngineStop(void);
void  ETEngineFreeString(char* value);
```

启动语义等价于 `easytier-core --no-tun --ipv4 <ipv4> --network-name <network> --network-secret <secret>
--peers <peers> --listeners tcp://0.0.0.0:<listenPort>`。

## 引擎构建（已探明可行）

`aarch64-unknown-linux-ohos` 在 rustc 1.100 已是 Tier 2、rustup 直接分发预编译 std；`ring`（rustls 的加密后端）、
`tokio`、`getrandom` 都能交叉编译到该 target。本机（非管理员、无 WSL、无 MSVC）已用它产出多个合法
`ELF64/AArch64/DYN` cdylib。关键配置：

```toml
# .cargo/config.toml
[target.aarch64-unknown-linux-ohos]
linker = "C:/ohos-ndk/llvm/bin/clang.exe"
rustflags = ["-C","link-arg=--target=aarch64-linux-ohos",
             "-C","link-arg=--sysroot=C:/ohos-ndk/sysroot"]
```

- 有 C 代码的 crate 需要 `CC_aarch64-unknown-linux-ohos` / `AR_...` / `CFLAGS_...` 指向同一套 clang；
- rustls 显式选 ring provider（`default-features=false, features=["ring","std","tls12"]`），避开 aws-lc-rs 的 cmake；
- 环境脚本与完整报告：`D:\Other\P-Program\_rust-ohos\env.ps1`、`REPORT.md`。

产物 `libeasytier_ohos.so` 放进 `harmonyos/native-app/entry/libs/arm64-v8a/`，CMake 会自动从桩切到真实引擎
（`CMakeLists.txt` 里 `if(EXISTS ${LIB_DIR}/libeasytier_ohos.so)` 分支），**不需要改任何 ArkTS 代码**。

## 当前状态（真机已验证）

- 设置页、持久化、路由、入口、选路注入全部到位；HAP 已构建、签名、安装到 `192.168.0.110`（鸿蒙真机）。
- 打开「会话设置 → EasyTier 内嵌节点」可见完整页面；打开开关时引擎缺失会**回弹开关并显示**
  「引擎未构建：打包内缺少 libeasytier_ohos.so」，不会崩溃、也不会留下「已启用但连不上」的假状态。
- 引擎本体（Rust cdylib）尚在构建中：落地后只需把 `.so` 放进 `entry/libs/arm64-v8a/` 重新打包即可从
  「引擎未构建」变成可用，ArkTS 与页面无需再改。

## 联调记录（引擎落地前先证明链路）

在手机引擎还没编出来之前，先用「PC 当手机」把**与手机完全相同的数据路径**跑通了：

```
ws://127.0.0.1:18081/ws/mobile        （手机侧引擎的本机转发端口）
   └─ EasyTier 客户端节点 10.126.126.2 ──tcp──▶ 宿主机节点 10.126.126.1:11020
        └─ 宿主机把入站转到 127.0.0.1:3181 ──▶ 移动网关 LAN 监听
```

- 宿主机：`easytier-core --no-tun --ipv4 10.126.126.1 --network-name dsh-e2e --listeners tcp://0.0.0.0:11020`（**v2.7.1**，与手机库同版本）+ 一个
  `requireAuth=false` 的最小网关（LAN 监听 3181）；
- 客户端：`easytier-core --no-tun --ipv4 10.126.126.2 --port-forward tcp://127.0.0.1:18081/10.126.126.1:3181`；
- 结果：`ws` 握手经转发到达网关并 **PAIRED**（拿到 token）；换一个已用过的配对码时网关返回 401，说明请求确实
  落在网关的配对逻辑上，而不是被中间层拦掉。

这一步的意义：手机端 `EasyTierTunnelStore.proxyUrlFor()` + 引擎 `ETEngineForward` 只有在真实引擎下才生效，
但端口/方向/报文路径已经被同构验证，等 `libeasytier_ohos.so` 落地即可直接复测。

## 自动填写与节点名

设置页顶部有「自动填写」：网络名统一 `dsh-easytier`（两端必须一致）、本机虚拟 IPv4 `10.144.144.2`、
节点名按机型生成 `dsh-easytier-<机型>`（网关侧是 `dsh-easytier-win`，两边在对端列表里可区分）。
密钥不由手机随机生成——它必须和网关一致，走两条路：扫网关的 EasyTier 二维码（载荷里带 `easytier` 块，
`GatewayClient.setEasyTierApplier` 收到后直接落库），或从网关卡片复制。

## 安全提示

网络密钥等同入场凭证：能加入同一 EasyTier 网络的设备，其入站连接在网关侧看起来来自 `127.0.0.1`，
等于能以本机身份访问网关管理接口。密钥存放在本机 PreferencesStore（与 Tailscale Auth Key 同级别），
设置页已写明「请勿与他人共享」。

## 多台主机共用一个 EasyTier 网络

- 网络名/密钥相同 → 同一张虚拟网：手机的对端数会包含**所有**在线的网关主机与其他成员（例如两台主机显示 2 个）。
- 网络名/密钥不同 → 两张互不相通的网：手机一次只能加入其中一张，切主机时会重启引擎（1~3 秒）。
- 虚拟 IPv4 必须全网络唯一：主机分别用 `.1`、`.3`、`.4`…，手机固定 `.2`，`.254` 留给公共中继。
- 手机侧的虚拟 IP 只在首次确定，之后不随扫码变化；只有换网段或与网关撞号时才重新推导。
