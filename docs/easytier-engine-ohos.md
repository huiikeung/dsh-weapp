# EasyTier 手机端内嵌引擎（libeasytier_ohos.so）构建说明

App 设置页「EasyTier 内嵌节点」需要真实引擎才能点「启动节点」。
本仓库以 **Rust cdylib + EasyTier v2.7.1 官方 easytier-ffi** 实现 C ABI，
产物 `harmonyos/native-app/entry/libs/arm64-v8a/libeasytier_ohos.so` 由 CMake
自动检测并从 C 桩切换为真实引擎（见 `entry/src/main/cpp/CMakeLists.txt`）。

## 组成

| 路径 | 说明 |
|---|---|
| `harmonyos/native/easytier-ohos/` | wrapper crate 源码（cdylib，736 行）：ETEngineInfo/Start/Status/Forward/Stop/FreeString |
| `scripts/build-easytier-ohos.sh` | 一键交叉编译脚本（clone 官方 v2.7.1 → 注入 crate → cargo build → 安装 .so） |
| `harmonyos/native-app/entry/src/main/cpp/easytier_stub/libeasytier_ohos.h` | C ABI 契约（头文件由 App 侧维护） |
| `harmonyos/native-app/entry/src/main/cpp/napi_init.cpp` | NAPI 层：JS ↔ C ABI |

## 实现要点

- 直接复用 EasyTier 官方 `easytier-contrib/easytier-ffi`（c-abi feature）：
  - `ETEngineStart`：拼 no-tun TOML → `parse_config` 校验 → `run_network_instance` 启动实例；
  - `ETEngineStatus`：管理 JSON-RPC `list_peer`，返回 `{state,ipv4,peers,error}`；
  - `ETEngineForward`：管理 RPC `ConfigRpc.patch_config` 热添加 port_forward（127.0.0.1:<local> → 虚拟网目标）；
  - `ETEngineStop`：`delete_network_instance`（连同 port_forward 监听释放）；
  - hilog 通过 `dlopen libhilog_ndk.z.so` 输出；.so 仅 NEEDED OHOS 系统库（`libnet_connection.so` / `libtime_service_ndk.so` / `libc.so`）；
  - FFI 边界 `catch_unwind`，panic 转 `FAILED | ...` 字符串，不跨边界。
- 目标三元组：`aarch64-unknown-linux-ohos`（rustc 1.95 + DevEco 自带 OHOS NDK clang）。
- Rust release profile 需要 `panic=unwind`、`lto=false`（脚本自动改 EasyTier 的 workspace Cargo.toml）。

## 复现构建

```bash
# 依赖：cargo/rustup；DevEco Studio 的 OHOS NDK（默认路径见脚本）
bash scripts/build-easytier-ohos.sh
```

脚本会输出 `file` 与 `shasum -a 256`；当前入库产物：

- 版本：EasyTier **v2.7.1**（commit `0d9c52b169dc2112687ddefcf571cd01d383193c`）
- 目标：`aarch64-unknown-linux-ohos`（ELF64/AArch64 DYN，无主机绝对路径依赖）
- 文件：`harmonyos/native-app/entry/libs/arm64-v8a/libeasytier_ohos.so`（约 30MB，已 git 跟踪）

## 验证

装机后 hilog（domain `0xD002`, tag `EasyTierOhos`）应出现：

```
ETEngineStart OK: network=dsh-easytier ipv4=10.144.144.2 listener=tcp://0.0.0.0:11010 peers=1
```

App 侧「设置 → 会话设置 → EasyTier 内嵌节点」显示「已连接 / 虚拟 IP / 本机转发 ws://127.0.0.1:18081」。

## 内核补丁对齐（HarmonyOS）

对照 EasyTier 上游 #2903（HomoTier / `easytier-ohrs` 的 OHOS 适配）逐个检查后，已合入**对 no_tun 嵌入模式唯一必要的补丁：原生 socket 保护**。

- 新增 `harmonyos/native/easytier-ohos/src/socket_protector.rs`：
  - 链接 OHOS `libnet_connection.so`，实现 `NativeSocketProtector` 钩子；
  - `OH_NetConn_GetDefaultNet` / `GetAllNets` + `GetNetCapabilities` 选出**非 VPN 的物理默认网络**；
  - `OH_NetConn_RegisterDefaultNetConnCallback` 跟踪网络可用/丢失，缓存物理 netId；
  - EasyTier 每建一个隧道 socket 就 `OH_NetConn_BindSocket(fd, netId)`，网络切换时刷新一次并重试；
  - 无物理网（飞行模式）静默放行，不阻断 socket 创建；
  - 安装日志：`native socket protector installed (physical netId=...)`（hilog tag `EasyTierOhos`）。
- 该补丁让 EasyTier 的 TCP/UDP 隧道 socket 在 Wi-Fi↔蜂窝切换、或存在 VPN/TUN 时不会被绑到错误网络，蜂窝重连更稳。
- **未**合入 HomoTier 的 TUN/VpnExtension 部分（我们保持 `no_tun` + port_forward，不占系统 VPN），也未合入其本地 DNS 服务器（App 只用 IP 连接，不需要）。
- 构建脚本补齐交叉编译环境（否则 C 依赖与 bindgen 会退回 macOS 工具链）：
  - `CC/CXX/AR_aarch64_unknown_linux_ohos` → OHOS NDK clang/llvm-ar；
  - `CFLAGS/CXXFLAGS ... --sysroot`；
  - `LIBCLANG_PATH` + `BINDGEN_EXTRA_CLANG_ARGS`（kcp-sys 的 bindgen 需要 OHOS sysroot 才能找到 `stdlib.h`）。
