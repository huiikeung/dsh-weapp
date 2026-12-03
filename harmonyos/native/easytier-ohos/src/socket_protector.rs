//! HarmonyOS 原生 socket 保护（对齐 EasyTier upstream #2903 / easytier-ohrs）。
//!
//! 背景：鸿蒙在「Wi-Fi ↔ 蜂窝」切换、或存在 VPN/TUN 时，进程新建的 socket 可能仍然
//! 绑定在旧网络（或 VPN 网卡）上；EasyTier 的隧道/中继 socket 一旦落到错误网络，
//! 就会表现为「切网后一直重连不上」。
//!
//! 这里实现 EasyTier core 的 `NativeSocketProtector` 钩子：
//!   1. 通过 libnet_connection 的 OH_NetConn_* 找到「物理默认网络」（排除 VPN bearer）；
//!   2. 监听网络可用/丢失回调，缓存当前物理 netId；
//!   3. EasyTier 每建一个隧道 socket，就调用 OH_NetConn_BindSocket 把它绑到物理网络。
//!
//! 无物理网（如飞行模式）时静默跳过，不影响本地 localhost 转发（no_tun 模式）。
#![allow(clippy::missing_safety_doc)]

use std::io;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::{Arc, OnceLock};

use async_trait::async_trait;
use easytier::socket_protector::{set_native_socket_protector, NativeSocketProtector};

static INSTALLED: AtomicBool = AtomicBool::new(false);
static PHYSICAL_NET_ID: AtomicI32 = AtomicI32::new(0);
static BIND_ERR_LOGGED: AtomicBool = AtomicBool::new(false);
static LOGGER: OnceLock<Box<dyn Fn(&str) + Send + Sync>> = OnceLock::new();

fn log_line(message: &str) {
    if let Some(logger) = LOGGER.get() {
        logger(message);
    }
}

pub fn current_physical_net_id() -> i32 {
    PHYSICAL_NET_ID.load(Ordering::Acquire)
}

struct OhosSocketProtector;

#[async_trait]
impl NativeSocketProtector for OhosSocketProtector {
    async fn protect(&self, socket_handle: u64) -> io::Result<()> {
        let fd = i32::try_from(socket_handle)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid socket fd"))?;
        if fd < 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "negative socket fd"));
        }
        net_bind_socket(fd)
    }
}

/// 安装 socket 保护钩子（进程内幂等）。必须在 run_network_instance 之前调用。
pub fn install(logger: Box<dyn Fn(&str) + Send + Sync>) {
    let _ = LOGGER.set(logger);
    if INSTALLED.swap(true, Ordering::AcqRel) {
        return;
    }
    #[cfg(target_env = "ohos")]
    ohos::ensure_callback_registered();
    set_native_socket_protector(Some(Arc::new(OhosSocketProtector)));
    let net_id = {
        #[cfg(target_env = "ohos")]
        {
            ohos::query_physical_net_id()
        }
        #[cfg(not(target_env = "ohos"))]
        {
            current_physical_net_id()
        }
    };
    log_line(&format!(
        "native socket protector installed (physical netId={})",
        net_id
    ));
}

#[cfg(not(target_env = "ohos"))]
fn net_bind_socket(_fd: i32) -> io::Result<()> {
    Ok(())
}

#[cfg(target_env = "ohos")]
fn net_bind_socket(fd: i32) -> io::Result<()> {
    ohos::bind_socket_to_physical(fd)
}

#[cfg(target_env = "ohos")]
mod ohos {
    use super::*;
    use std::ffi::CStr;
    use std::os::raw::c_char;
    use std::sync::Mutex;

    const NETCONN_MAX_NET_SIZE: usize = 32;
    const NETCONN_MAX_BEARER_TYPE_SIZE: usize = 32;
    const NETCONN_MAX_CAP_SIZE: usize = 32;
    const NETCONN_MAX_ADDR_SIZE: usize = 32;
    const NETCONN_MAX_ROUTE_SIZE: usize = 64;
    const NETCONN_MAX_EXCLUSION_SIZE: usize = 256;
    const NETCONN_MAX_STR_LEN: usize = 256;

    const NETCONN_CAP_INTERNET: i32 = 12;
    const NETCONN_BEARER_VPN: i32 = 4;

    #[repr(C)]
    #[derive(Clone, Copy, Debug, Default)]
    struct NetConnNetHandle {
        net_id: i32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NetConnNetCapabilities {
        link_up_bandwidth_kbps: u32,
        link_down_bandwidth_kbps: u32,
        net_caps: [i32; NETCONN_MAX_CAP_SIZE],
        net_caps_size: i32,
        bearer_types: [i32; NETCONN_MAX_BEARER_TYPE_SIZE],
        bearer_types_size: i32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NetConnNetAddr {
        family: u8,
        prefixlen: u8,
        port: u8,
        address: [c_char; NETCONN_MAX_STR_LEN],
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NetConnRoute {
        iface: [c_char; NETCONN_MAX_STR_LEN],
        destination: NetConnNetAddr,
        gateway: NetConnNetAddr,
        has_gateway: i32,
        is_default_route: i32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct NetConnHttpProxy {
        host: [c_char; NETCONN_MAX_STR_LEN],
        exclusion_list: [[c_char; NETCONN_MAX_STR_LEN]; NETCONN_MAX_EXCLUSION_SIZE],
        exclusion_list_size: i32,
        port: u16,
    }

    #[repr(C)]
    struct NetConnConnectionProperties {
        iface_name: [c_char; NETCONN_MAX_STR_LEN],
        domain: [c_char; NETCONN_MAX_STR_LEN],
        tcp_buffer_sizes: [c_char; NETCONN_MAX_STR_LEN],
        mtu: u16,
        net_addr_list: [NetConnNetAddr; NETCONN_MAX_ADDR_SIZE],
        net_addr_list_size: i32,
        dns_list: [NetConnNetAddr; NETCONN_MAX_ADDR_SIZE],
        dns_list_size: i32,
        route_list: [NetConnRoute; NETCONN_MAX_ROUTE_SIZE],
        route_list_size: i32,
        http_proxy: NetConnHttpProxy,
    }

    #[repr(C)]
    struct NetConnNetHandleList {
        net_handles: [NetConnNetHandle; NETCONN_MAX_NET_SIZE],
        net_handle_list_size: i32,
    }

    #[repr(C)]
    struct NetConnNetConnCallback {
        on_network_available: Option<unsafe extern "C" fn(*mut NetConnNetHandle)>,
        on_net_capabilities_change: Option<unsafe extern "C" fn(*mut NetConnNetHandle, *mut NetConnNetCapabilities)>,
        on_connetion_properties: Option<unsafe extern "C" fn(*mut NetConnNetHandle, *mut NetConnConnectionProperties)>,
        on_net_lost: Option<unsafe extern "C" fn(*mut NetConnNetHandle)>,
        on_net_unavailable: Option<unsafe extern "C" fn()>,
        on_net_block_status_change: Option<unsafe extern "C" fn(*mut NetConnNetHandle, bool)>,
    }

    #[link(name = "net_connection")]
    unsafe extern "C" {
        fn OH_NetConn_GetDefaultNet(net_handle: *mut NetConnNetHandle) -> i32;
        fn OH_NetConn_GetAllNets(net_handle_list: *mut NetConnNetHandleList) -> i32;
        fn OH_NetConn_GetNetCapabilities(
            net_handle: *mut NetConnNetHandle,
            net_capabilities: *mut NetConnNetCapabilities,
        ) -> i32;
        fn OH_NetConn_BindSocket(socket_fd: i32, net_handle: *mut NetConnNetHandle) -> i32;
        fn OH_NetConn_RegisterDefaultNetConnCallback(
            callback: *mut NetConnNetConnCallback,
            callback_id: *mut u32,
        ) -> i32;
        fn OH_NetConn_UnregisterNetConnCallback(callback_id: u32) -> i32;
    }

    static CALLBACK_ID: Mutex<Option<u32>> = Mutex::new(None);

    fn is_non_vpn_physical(net_id: i32, require_internet: bool) -> bool {
        if net_id <= 0 {
            return false;
        }
        let mut handle = NetConnNetHandle { net_id };
        let mut caps: NetConnNetCapabilities = unsafe { std::mem::zeroed() };
        let rc = unsafe { OH_NetConn_GetNetCapabilities(&mut handle, &mut caps) };
        if rc != 0 {
            return !require_internet;
        }
        let bearer_len = (caps.bearer_types_size.max(0) as usize).min(NETCONN_MAX_BEARER_TYPE_SIZE);
        for &bearer in &caps.bearer_types[..bearer_len] {
            if bearer == NETCONN_BEARER_VPN {
                return false;
            }
        }
        if !require_internet {
            return true;
        }
        let cap_len = (caps.net_caps_size.max(0) as usize).min(NETCONN_MAX_CAP_SIZE);
        caps.net_caps[..cap_len].contains(&NETCONN_CAP_INTERNET)
    }

    pub fn query_physical_net_id() -> i32 {
        let mut handle = NetConnNetHandle { net_id: 0 };
        let rc = unsafe { OH_NetConn_GetDefaultNet(&mut handle) };
        if rc == 0 && handle.net_id > 0 && is_non_vpn_physical(handle.net_id, false) {
            PHYSICAL_NET_ID.store(handle.net_id, Ordering::Release);
            return handle.net_id;
        }
        let mut list: NetConnNetHandleList = unsafe { std::mem::zeroed() };
        let rc_all = unsafe { OH_NetConn_GetAllNets(&mut list) };
        if rc_all == 0 {
            let count = (list.net_handle_list_size.max(0) as usize).min(NETCONN_MAX_NET_SIZE);
            for item in &list.net_handles[..count] {
                if is_non_vpn_physical(item.net_id, true) {
                    PHYSICAL_NET_ID.store(item.net_id, Ordering::Release);
                    return item.net_id;
                }
            }
        }
        PHYSICAL_NET_ID.store(0, Ordering::Release);
        0
    }

    unsafe extern "C" fn on_network_available(net_handle: *mut NetConnNetHandle) {
        if net_handle.is_null() {
            return;
        }
        let net_id = unsafe { (*net_handle).net_id };
        if net_id > 0 && is_non_vpn_physical(net_id, false) {
            PHYSICAL_NET_ID.store(net_id, Ordering::Release);
        }
    }

    unsafe extern "C" fn on_net_lost(net_handle: *mut NetConnNetHandle) {
        if net_handle.is_null() {
            return;
        }
        let lost_id = unsafe { (*net_handle).net_id };
        let _ = PHYSICAL_NET_ID.compare_exchange(lost_id, 0, Ordering::AcqRel, Ordering::Acquire);
    }

    unsafe extern "C" fn on_net_unavailable() {
        PHYSICAL_NET_ID.store(0, Ordering::Release);
    }

    pub fn ensure_callback_registered() {
        let Ok(mut guard) = CALLBACK_ID.lock() else {
            return;
        };
        if guard.is_some() {
            return;
        }
        let mut cb = NetConnNetConnCallback {
            on_network_available: Some(on_network_available),
            on_net_capabilities_change: None,
            on_connetion_properties: None,
            on_net_lost: Some(on_net_lost),
            on_net_unavailable: Some(on_net_unavailable),
            on_net_block_status_change: None,
        };
        let mut id: u32 = 0;
        let rc = unsafe { OH_NetConn_RegisterDefaultNetConnCallback(&mut cb, &mut id) };
        if rc == 0 {
            *guard = Some(id);
        } else {
            super::log_line(&format!("RegisterDefaultNetConnCallback failed rc={rc}"));
        }
    }

    #[allow(dead_code)]
    pub fn unregister_callback() {
        let Ok(mut guard) = CALLBACK_ID.lock() else {
            return;
        };
        if let Some(id) = guard.take() {
            let _ = unsafe { OH_NetConn_UnregisterNetConnCallback(id) };
        }
    }

    pub fn bind_socket_to_physical(fd: i32) -> io::Result<()> {
        let mut net_id = PHYSICAL_NET_ID.load(Ordering::Acquire);
        if net_id <= 0 {
            net_id = query_physical_net_id();
        }
        if net_id <= 0 {
            // 当前没有物理网络（飞行模式等）：不阻断 socket 创建。
            return Ok(());
        }
        let mut handle = NetConnNetHandle { net_id };
        let mut rc = unsafe { OH_NetConn_BindSocket(fd, &mut handle) };
        if rc != 0 {
            let refreshed = query_physical_net_id();
            if refreshed > 0 && refreshed != net_id {
                let mut retry_handle = NetConnNetHandle { net_id: refreshed };
                rc = unsafe { OH_NetConn_BindSocket(fd, &mut retry_handle) };
                net_id = refreshed;
            }
        }
        if rc == 0 {
            Ok(())
        } else {
            if !BIND_ERR_LOGGED.swap(true, Ordering::Relaxed) {
                super::log_line(&format!(
                    "OH_NetConn_BindSocket(fd={fd}, netId={net_id}) failed rc={rc}"
                ));
            }
            Err(io::Error::other(format!(
                "OH_NetConn_BindSocket(fd={fd}, netId={net_id}) failed rc={rc}"
            )))
        }
    }
}
