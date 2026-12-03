//! EasyTier 内嵌引擎（HarmonyOS）——C ABI 实现。
//!
//! 导出头文件 entry/src/main/cpp/easytier_stub/libeasytier_ohos.h 里的全部符号：
//! ETEngineInfo / ETEngineStart / ETEngineStatus / ETEngineForward / ETEngineStop /
//! ETEngineFreeString。
//!
//! 实现思路：直接复用 EasyTier v2.7.1 官方 crate easytier-ffi 的 Rust API
//! （实例生命周期 + 管理 JSON-RPC），在本 .so 里维护单例节点状态。
//! - Start：拼 TOML（no_tun）-> parse_config 校验 -> run_network_instance 启动实例
//! - Status：管理 RPC list_peer（对端数 / 本机虚拟 IP）
//! - Forward：管理 RPC ConfigRpc.patch_config 热添加 port_forward 规则
//!   （监听 127.0.0.1:<local>，经虚拟网 TCP 代理到 <target>:<port>）
//! - Stop：delete_network_instance（连同 port_forward 监听一起释放）
//!
//! 日志通过 dlopen libhilog_ndk.z.so 输出到 hilog（找不到就只写 stderr），
//! 这样 .so 本身没有额外 NEEDED 依赖。

mod socket_protector;

use std::ffi::{c_char, c_void, CStr, CString};
use std::net::{Ipv4Addr, ToSocketAddrs};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicI32, Ordering};
use std::sync::{Mutex, MutexGuard, OnceLock};

const ENGINE_VERSION: &str = "2.7.1";
const INSTANCE_NAME: &str = "easytier-ohos";
const DEFAULT_LISTEN_PORT: i32 = 11010;
/// 日志域（HiLog domain），自定义值范围 0x0000-0xFFFF
const LOG_DOMAIN: u32 = 0xD002;
const LOG_TAG: &str = "EasyTierOhos";

const LOG_INFO: i32 = 4;
const LOG_WARN: i32 = 5;
const LOG_ERROR: i32 = 6;

// ───────────────────────────── hilog（dlopen，无静态依赖） ─────────────────────────────

type OHLogPrintFn = unsafe extern "C" fn(i32, i32, u32, *const c_char, *const c_char, ...) -> i32;

struct LogSink {
    print: Option<OHLogPrintFn>,
    handle: *mut c_void,
}

// dlopen 句柄仅用于在进程生命周期内保持有效；访问只发生在 log() 里。
unsafe impl Send for LogSink {}
unsafe impl Sync for LogSink {}

static LOG_SINK: OnceLock<LogSink> = OnceLock::new();

fn log_sink() -> &'static LogSink {
    LOG_SINK.get_or_init(|| unsafe {
        let name = b"libhilog_ndk.z.so\0";
        let handle = libc::dlopen(name.as_ptr() as *const c_char, libc::RTLD_NOW | libc::RTLD_LOCAL);
        if handle.is_null() {
            return LogSink { print: None, handle: std::ptr::null_mut() };
        }
        let sym_name = b"OH_LOG_Print\0";
        let sym = libc::dlsym(handle, sym_name.as_ptr() as *const c_char);
        if sym.is_null() {
            return LogSink { print: None, handle };
        }
        LogSink { print: Some(std::mem::transmute::<*mut c_void, OHLogPrintFn>(sym)), handle }
    })
}

fn log(level: i32, msg: &str) {
    let sink = log_sink();
    let tag = CString::new(LOG_TAG).unwrap_or_default();
    let format = CString::new("%{public}s").unwrap_or_default();
    let text = CString::new(msg.replace('\0', " ")).unwrap_or_default();
    match sink.print {
        Some(print) => unsafe {
            print(0 /* LOG_APP */, level, LOG_DOMAIN, tag.as_ptr(), format.as_ptr(), text.as_ptr());
        },
        None => {
            eprintln!("[{}] {}", LOG_TAG, msg);
        }
    }
}

fn log_info(msg: &str) {
    log(LOG_INFO, msg);
}

fn log_warn(msg: &str) {
    log(LOG_WARN, msg);
}

fn log_error(msg: &str) {
    log(LOG_ERROR, msg);
}

// ───────────────────────────── 引擎状态 ─────────────────────────────

#[derive(Clone, PartialEq)]
struct ForwardRule {
    local_port: i32,
    target_host: String,
    target_ip: String,
    target_port: i32,
}

struct EngineState {
    /// stopped | starting | running | failed
    phase: String,
    ipv4: String,
    hostname: String,
    peers: u32,
    forward: Option<ForwardRule>,
    error: String,
}

impl Default for EngineState {
    fn default() -> Self {
        Self {
            phase: "stopped".to_owned(),
            ipv4: String::new(),
            hostname: String::new(),
            peers: 0,
            forward: None,
            error: String::new(),
        }
    }
}

fn state() -> &'static Mutex<EngineState> {
    static STATE: OnceLock<Mutex<EngineState>> = OnceLock::new();
    STATE.get_or_init(|| Mutex::new(EngineState::default()))
}

fn lock_state() -> MutexGuard<'static, EngineState> {
    state().lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

// ───────────────────────────── C 字符串工具 ─────────────────────────────

fn cstr_arg(ptr: *const c_char, name: &str) -> Result<String, String> {
    if ptr.is_null() {
        return Err(format!("{} is null", name));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(|value| value.to_owned())
        .map_err(|err| format!("{} is not valid UTF-8: {}", name, err))
}

fn to_cstring(value: &str) -> CString {
    CString::new(value.replace('\0', " ")).unwrap_or_default()
}

fn into_c_ptr(value: String) -> *mut c_char {
    to_cstring(&value).into_raw()
}

fn last_error() -> String {
    let mut out: *const c_char = std::ptr::null();
    unsafe { easytier_ffi::get_error_msg(&mut out) };
    if out.is_null() {
        return "unknown error".to_owned();
    }
    let text = unsafe { CStr::from_ptr(out) }.to_string_lossy().into_owned();
    unsafe { easytier_ffi::free_string(out) };
    if text.is_empty() { "unknown error".to_owned() } else { text }
}

/// FFI 边界统一兜底：panic 也返回字符串而不是把异常抛回 C。
fn guarded(fallback: &'static str, body: impl FnOnce() -> String) -> *mut c_char {
    match catch_unwind(AssertUnwindSafe(body)) {
        Ok(value) => into_c_ptr(value),
        Err(_) => {
            log_error("panic caught at FFI boundary");
            into_c_ptr(fallback.to_owned())
        }
    }
}

// ───────────────────────────── 管理 JSON-RPC ─────────────────────────────

fn json_rpc(
    service: &str,
    method: &str,
    payload: &serde_json::Value,
) -> Result<serde_json::Value, String> {
    let service_c = to_cstring(service);
    let method_c = to_cstring(method);
    let payload_text = serde_json::to_string(payload).map_err(|err| err.to_string())?;
    let payload_c = to_cstring(&payload_text);
    let mut out: *const c_char = std::ptr::null();
    let rc = unsafe {
        easytier_ffi::call_json_rpc(
            service_c.as_ptr(),
            method_c.as_ptr(),
            std::ptr::null(),
            payload_c.as_ptr(),
            &mut out,
        )
    };
    if rc != 0 {
        return Err(last_error());
    }
    if out.is_null() {
        return Err("empty json-rpc response".to_owned());
    }
    let text = unsafe { CStr::from_ptr(out) }.to_string_lossy().into_owned();
    unsafe { easytier_ffi::free_string(out) };
    serde_json::from_str(&text).map_err(|err| format!("bad json-rpc response: {} ({})", err, text))
}

fn instance_selector() -> serde_json::Value {
    serde_json::json!({ "instance_selector": { "name": INSTANCE_NAME } })
}

fn list_peers() -> Result<(u32, String), String> {
    let payload = serde_json::json!({ "instance": instance_selector() });
    let response = json_rpc("api.instance.PeerManageRpcService", "list_peer", &payload)?;
    let peers = response
        .get("peer_infos")
        .and_then(|value| value.as_array())
        .map(|infos| infos.len() as u32)
        .unwrap_or(0);
    let ipv4 = response
        .get("my_info")
        .and_then(|info| info.get("ipv4_addr"))
        .and_then(|value| value.as_str())
        .unwrap_or("")
        .to_owned();
    Ok((peers, ipv4))
}

fn list_port_forwards() -> Result<Vec<serde_json::Value>, String> {
    let payload = serde_json::json!({ "instance": instance_selector() });
    let response =
        json_rpc("api.instance.PortForwardManageRpcService", "list_port_forward", &payload)?;
    Ok(response
        .get("cfgs")
        .and_then(|value| value.as_array())
        .cloned()
        .unwrap_or_default())
}

fn patch_port_forward(action: &str, cfg: serde_json::Value) -> Result<(), String> {
    let payload = serde_json::json!({
        "instance": instance_selector(),
        "patch": {
            "port_forwards": [ { "action": action, "cfg": cfg } ],
        },
    });
    json_rpc("api.config.ConfigRpcService", "patch_config", &payload).map(|_| ())
}

/// 把一个 SocketAddr 编码成 protobuf JSON（pbjson，保留 proto 字段名）。
fn socket_addr_json(ip: Ipv4Addr, port: u16) -> serde_json::Value {
    serde_json::json!({
        "ipv4": { "addr": u32::from_be_bytes(ip.octets()) },
        "port": port as u32,
    })
}

fn is_ipv4_loopback(cfg: &serde_json::Value) -> bool {
    cfg.get("bind_addr")
        .and_then(|addr| addr.get("ipv4"))
        .and_then(|ipv4| ipv4.get("addr"))
        .and_then(|addr| addr.as_u64())
        .map(|addr| addr == u32::from_be_bytes([127, 0, 0, 1]) as u64)
        .unwrap_or(false)
}

fn bind_port_of(cfg: &serde_json::Value) -> Option<u32> {
    cfg.get("bind_addr")
        .and_then(|addr| addr.get("port"))
        .and_then(|port| port.as_u64())
        .map(|port| port as u32)
}

fn resolve_target_ipv4(host: &str) -> Result<Ipv4Addr, String> {
    let trimmed = host.trim();
    if let Ok(ip) = trimmed.parse::<Ipv4Addr>() {
        return Ok(ip);
    }
    let target = format!("{}:0", trimmed);
    let mut addrs = target
        .to_socket_addrs()
        .map_err(|err| format!("cannot resolve target host {}: {}", trimmed, err))?;
    if let Some(addr) = addrs.find_map(|addr| match addr {
        std::net::SocketAddr::V4(v4) => Some(*v4.ip()),
        std::net::SocketAddr::V6(_) => None,
    }) {
        return Ok(addr);
    }
    Err(format!("target host {} has no IPv4 address", trimmed))
}

// ───────────────────────────── TOML 配置 ─────────────────────────────

fn toml_escape(value: &str) -> String {
    let mut out = String::with_capacity(value.len() + 8);
    for ch in value.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            other => out.push(other),
        }
    }
    out
}

fn normalize_peer_uri(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.contains("://") {
        trimmed.to_owned()
    } else {
        format!("tcp://{}", trimmed)
    }
}

fn build_config_toml(
    network: &str,
    secret: &str,
    ipv4: &str,
    peers: &[String],
    listen_port: i32,
    hostname: &str,
) -> String {
    let mut toml = String::new();
    toml.push_str(&format!("instance_name = \"{}\"\n", INSTANCE_NAME));
    if !hostname.trim().is_empty() {
        toml.push_str(&format!("hostname = \"{}\"\n", toml_escape(hostname.trim())));
    }
    toml.push_str(&format!("ipv4 = \"{}\"\n", toml_escape(ipv4.trim())));
    toml.push_str(&format!("listeners = [\"tcp://0.0.0.0:{}\"]\n", listen_port));
    toml.push_str("\n[network_identity]\n");
    toml.push_str(&format!("network_name = \"{}\"\n", toml_escape(network.trim())));
    if !secret.is_empty() {
        toml.push_str(&format!("network_secret = \"{}\"\n", toml_escape(secret)));
    }
    for peer in peers {
        toml.push_str("\n[[peer]]\n");
        toml.push_str(&format!("uri = \"{}\"\n", toml_escape(peer)));
    }
    // no_tun：不创建 TUN 设备（鸿蒙 App 进程内用户态节点）；其它保持 EasyTier 默认。
    toml.push_str("\n[flags]\n");
    toml.push_str("no_tun = true\n");
    toml
}

fn redacted_config(toml: &str) -> String {
    toml.lines()
        .map(|line| {
            if line.trim_start().starts_with("network_secret") {
                "network_secret = \"***\"".to_owned()
            } else {
                line.to_owned()
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

// ───────────────────────────── 生命周期 ─────────────────────────────

fn delete_instance() -> Result<(), String> {
    let name = to_cstring(INSTANCE_NAME);
    let names = [name.as_ptr()];
    let rc = unsafe { easytier_ffi::delete_network_instance(names.as_ptr(), 1) };
    if rc != 0 {
        return Err(last_error());
    }
    Ok(())
}

fn stop_inner() -> Result<(), String> {
    {
        let mut st = lock_state();
        st.forward = None;
    }
    match delete_instance() {
        Ok(()) => Ok(()),
        Err(err) => {
            let msg = err.trim().to_owned();
            if msg.contains("not found") || msg.contains("unknown") || msg.is_empty() {
                Ok(())
            } else {
                Err(msg)
            }
        }
    }
}

fn start_inner(
    network: &str,
    secret: &str,
    ipv4: &str,
    peers_raw: &str,
    listen_port: i32,
    hostname: &str,
) -> Result<String, String> {
    let network = network.trim();
    let ipv4 = ipv4.trim();
    if network.is_empty() {
        return Err("network name is empty".to_owned());
    }
    if ipv4.is_empty() {
        return Err("virtual ipv4 is empty".to_owned());
    }
    if ipv4.parse::<cidr_parse_probe::Ipv4AddrProbe>().is_err() && !ipv4.contains('.') {
        return Err(format!("virtual ipv4 is invalid: {}", ipv4));
    }
    let listen_port = if listen_port > 0 && listen_port <= 65535 {
        listen_port
    } else {
        DEFAULT_LISTEN_PORT
    };

    let peers: Vec<String> = peers_raw
        .split(|ch: char| ch == ',' || ch == ';' || ch.is_whitespace())
        .map(str::trim)
        .filter(|token| !token.is_empty())
        .map(normalize_peer_uri)
        .collect();

    // 先停掉旧实例（重复开启/改配置时）
    let _ = stop_inner();

    {
        let mut st = lock_state();
        st.phase = "starting".to_owned();
        st.error.clear();
        st.ipv4 = ipv4.to_owned();
        st.hostname = hostname.trim().to_owned();
        st.peers = 0;
    }

    let toml = build_config_toml(network, secret, ipv4, &peers, listen_port, hostname);
    log_info(&format!("ETEngineStart config:\n{}", redacted_config(&toml)));
    let toml_c = to_cstring(&toml);
    // 鸿蒙平台：把 EasyTier 的隧道 socket 绑到物理默认网络（Wi-Fi↔蜂窝切换/存在 VPN 时必需）。
    socket_protector::install(Box::new(|message: &str| log_info(message)));
    if unsafe { easytier_ffi::parse_config(toml_c.as_ptr()) } != 0 {
        let err = last_error();
        let mut st = lock_state();
        st.phase = "failed".to_owned();
        st.error = format!("config invalid: {}", err);
        return Err(st.error.clone());
    }
    if unsafe { easytier_ffi::run_network_instance(toml_c.as_ptr()) } != 0 {
        let err = last_error();
        let mut st = lock_state();
        st.phase = "failed".to_owned();
        st.error = format!("start failed: {}", err);
        return Err(st.error.clone());
    }

    {
        let mut st = lock_state();
        st.phase = "running".to_owned();
        st.error.clear();
    }
    log_info(&format!(
        "ETEngineStart OK: network={} ipv4={} listener=tcp://0.0.0.0:{} peers={}",
        network,
        ipv4,
        listen_port,
        peers.len()
    ));
    Ok(format!(
        "node started, network={}, ipv4={}, listener=tcp://0.0.0.0:{}, peers={}",
        network,
        ipv4,
        listen_port,
        peers.len()
    ))
}

fn status_json() -> String {
    let mut peers = 0u32;
    let mut phase;
    let mut ipv4;
    let mut error;
    {
        let st = lock_state();
        phase = st.phase.clone();
        ipv4 = st.ipv4.clone();
        error = st.error.clone();
        peers = st.peers;
    }
    if phase == "running" {
        match list_peers() {
            Ok((count, engine_ipv4)) => {
                peers = count;
                let clean = engine_ipv4.split('/').next().unwrap_or("").trim().to_owned();
                if !clean.is_empty() {
                    ipv4 = clean;
                }
                error.clear();
            }
            Err(err) => {
                // 实例还在启动/刚连上时 RPC 可能短暂失败；保留 running 但把原因带出去。
                log_warn(&format!("ETEngineStatus list_peer failed: {}", err));
                error = err;
            }
        }
        let mut st = lock_state();
        st.peers = peers;
        if !ipv4.is_empty() {
            st.ipv4 = ipv4.clone();
        }
        if error.is_empty() {
            st.error.clear();
        }
    }
    let payload = serde_json::json!({
        "state": phase,
        "ipv4": ipv4,
        "peers": peers,
        "error": error,
    });
    payload.to_string()
}

fn forward_inner(local_port: i32, target_host: &str, target_port: i32) -> Result<String, String> {
    if local_port <= 0 || local_port > 65535 {
        return Err(format!("invalid local port: {}", local_port));
    }
    if target_port <= 0 || target_port > 65535 {
        return Err(format!("invalid target port: {}", target_port));
    }
    let target_host = target_host.trim();
    if target_host.is_empty() {
        return Err("target host is empty".to_owned());
    }
    {
        let st = lock_state();
        if st.phase != "running" {
            return Err(format!("engine is not running (state={})", st.phase));
        }
    }

    let target_ip = resolve_target_ipv4(target_host)?;
    let target_ip_text = target_ip.to_string();
    let desired_cfg = serde_json::json!({
        "bind_addr": socket_addr_json(Ipv4Addr::LOCALHOST, local_port as u16),
        "dst_addr": socket_addr_json(target_ip, target_port as u16),
        "socket_type": "TCP",
    });

    // 已有同 bind 端口的规则：和期望一致就直接复用，不一致先删掉（避免 ADD 冲突）。
    let existing = list_port_forwards()?;
    for cfg in &existing {
        if bind_port_of(cfg) != Some(local_port as u32) || !is_ipv4_loopback(cfg) {
            continue;
        }
        if cfg == &desired_cfg {
            let mut st = lock_state();
            st.forward = Some(ForwardRule {
                local_port,
                target_host: target_host.to_owned(),
                target_ip: target_ip_text.clone(),
                target_port,
            });
            log_info(&format!(
                "ETEngineForward already active 127.0.0.1:{} -> {}:{}",
                local_port, target_ip_text, target_port
            ));
            return Ok(format!(
                "forward already active 127.0.0.1:{} -> {}:{}",
                local_port, target_ip_text, target_port
            ));
        }
        patch_port_forward("REMOVE", cfg.clone())?;
    }

    patch_port_forward("ADD", desired_cfg)?;
    {
        let mut st = lock_state();
        st.forward = Some(ForwardRule {
            local_port,
            target_host: target_host.to_owned(),
            target_ip: target_ip_text.clone(),
            target_port,
        });
    }
    log_info(&format!(
        "ETEngineForward OK 127.0.0.1:{} -> {}:{}",
        local_port, target_ip_text, target_port
    ));
    Ok(format!(
        "forward 127.0.0.1:{} -> {}:{}",
        local_port, target_ip_text, target_port
    ))
}

// ───────────────────────────── 导出 C ABI ─────────────────────────────

/// 引擎自检：'OK | easytier <版本>' 或 'MISSING | <原因>'。
#[unsafe(no_mangle)]
pub extern "C" fn ETEngineInfo() -> *mut c_char {
    guarded("MISSING | engine information unavailable", || {
        format!("OK | easytier {} (embedded rust engine)", ENGINE_VERSION)
    })
}

/// 启动内核节点。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ETEngineStart(
    network: *const c_char,
    secret: *const c_char,
    ipv4: *const c_char,
    peers: *const c_char,
    listen_port: i32,
    hostname: *const c_char,
) -> *mut c_char {
    guarded("FAILED | engine start crashed", || {
        let network = match cstr_arg(network, "network") {
            Ok(value) => value,
            Err(err) => return format!("FAILED | {}", err),
        };
        let secret = match cstr_arg(secret, "secret") {
            Ok(value) => value,
            Err(_) => String::new(),
        };
        let ipv4 = match cstr_arg(ipv4, "ipv4") {
            Ok(value) => value,
            Err(err) => return format!("FAILED | {}", err),
        };
        let peers = match cstr_arg(peers, "peers") {
            Ok(value) => value,
            Err(_) => String::new(),
        };
        let hostname = match cstr_arg(hostname, "hostname") {
            Ok(value) => value,
            Err(_) => String::new(),
        };
        match start_inner(&network, &secret, &ipv4, &peers, listen_port, &hostname) {
            Ok(detail) => format!("OK | {}", detail),
            Err(err) => {
                log_error(&format!("ETEngineStart FAILED: {}", err));
                format!("FAILED | {}", err)
            }
        }
    })
}

/// 节点状态（JSON）。
#[unsafe(no_mangle)]
pub extern "C" fn ETEngineStatus() -> *mut c_char {
    guarded(
        "{\"state\":\"failed\",\"ipv4\":\"\",\"peers\":0,\"error\":\"status crashed\"}",
        status_json,
    )
}

/// 让本机 127.0.0.1:<localPort> 的 TCP 连接经虚拟网转发到 <targetHost>:<targetPort>。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ETEngineForward(
    local_port: i32,
    target_host: *const c_char,
    target_port: i32,
) -> *mut c_char {
    guarded("FAILED | engine forward crashed", || {
        let target_host = match cstr_arg(target_host, "targetHost") {
            Ok(value) => value,
            Err(err) => return format!("FAILED | {}", err),
        };
        match forward_inner(local_port, &target_host, target_port) {
            Ok(detail) => format!("OK | {}", detail),
            Err(err) => {
                log_error(&format!("ETEngineForward FAILED: {}", err));
                format!("FAILED | {}", err)
            }
        }
    })
}

/// 停止节点并释放转发。
#[unsafe(no_mangle)]
pub extern "C" fn ETEngineStop() -> *mut c_char {
    guarded("FAILED | engine stop crashed", || {
        let result = stop_inner();
        {
            let mut st = lock_state();
            st.phase = "stopped".to_owned();
            st.peers = 0;
            st.forward = None;
            st.error.clear();
        }
        match result {
            Ok(()) => {
                log_info("ETEngineStop OK");
                "OK | stopped".to_owned()
            }
            Err(err) => {
                log_error(&format!("ETEngineStop FAILED: {}", err));
                format!("FAILED | {}", err)
            }
        }
    })
}

/// 释放引擎分配的字符串。
#[unsafe(no_mangle)]
pub unsafe extern "C" fn ETEngineFreeString(value: *mut c_char) {
    if value.is_null() {
        return;
    }
    drop(unsafe { CString::from_raw(value) });
}

// 启动顺序探针：确保某次构建真的把本文件编进来了（避免空 cdylib）。
static INIT_PROBE: AtomicI32 = AtomicI32::new(0);

#[unsafe(no_mangle)]
pub extern "C" fn ETEngineProbe() -> i32 {
    INIT_PROBE.fetch_add(1, Ordering::Relaxed) + 1
}

mod cidr_parse_probe {
    /// 轻量 IPv4 文本校验（只用于 Start 入参预检）。
    pub struct Ipv4AddrProbe;
    impl std::str::FromStr for Ipv4AddrProbe {
        type Err = ();
        fn from_str(value: &str) -> Result<Self, Self::Err> {
            let octets: Vec<&str> = value.split('.').collect();
            if octets.len() != 4 {
                return Err(());
            }
            for octet in octets {
                let parsed: u32 = octet.parse().map_err(|_| ())?;
                if parsed > 255 {
                    return Err(());
                }
            }
            Ok(Ipv4AddrProbe)
        }
    }
}
