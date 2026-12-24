//! 贾维斯核心（1.1 spike）：本机配对 + 回环反射 + 隧道 + DDI + 拉起 Runner。
//! 未真机验证。idevice API 据 docs.rs latest(0.1.68) 源码核对，与
//! Cargo.toml pin 的 commit 对应关系未独立证明——云编译报错照原始日志改。
//! 规矩：能真做的步真做（配对 host、pair-verify、TLS-PSK 隧道、RSD、
//! cryptexd 查/装 DDI），还没接上的（WireGuard 反射、xctest 拉起桥接）
//! 如实回原始报错，绝不假装成功。错误带 stage + raw 回 Swift 原样显示。
//! 配对文件与令牌永不进日志、不外传。

use std::ffi::{c_char, c_void, CStr, CString};
use std::net::{IpAddr, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use idevice::provider::RsdProvider;
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, PairableHost, PairableHostInfo, RemotePairingClient,
    RpPairingFile, RpPairingSocket,
};
use idevice::rsd::RsdHandshake;
use idevice::services::cryptexd::{install_ddi, installed_ddi, Cryptex1Assets};
use idevice::tcp::adapter::Adapter;
use idevice::tcp::handle::AdapterHandle;

pub type EventCb = extern "C" fn(*const c_char, *mut c_void);

static STOP: AtomicBool = AtomicBool::new(false);
static LOOPBACK: Mutex<Option<UdpSocket>> = Mutex::new(None);

/// 常驻 tokio 运行时：隧道 Adapter 的后台任务活在它上面，不能每步新建。
fn runtime() -> &'static tokio::runtime::Runtime {
    static RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

/// 已建好的开发者隧道会话：DDI/拉起复用。一次只建一条。
struct Session {
    handle: AdapterHandle,
    handshake: RsdHandshake,
}
static SESSION: Mutex<Option<Session>> = Mutex::new(None);

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

fn emit(cb: EventCb, ctx: *mut c_void, json: &str) {
    if let Ok(s) = CString::new(json) {
        cb(s.as_ptr(), ctx);
    }
}
fn progress(cb: EventCb, ctx: *mut c_void, stage: &str, detail: &str) {
    emit(
        cb,
        ctx,
        &format!(
            r#"{{"event":"progress","stage":"{}","detail":"{}"}}"#,
            json_escape(stage),
            json_escape(detail)
        ),
    );
}
fn err(cb: EventCb, ctx: *mut c_void, stage: &str, raw: &str) -> i32 {
    emit(
        cb,
        ctx,
        &format!(
            r#"{{"event":"error","stage":"{}","raw":"{}"}}"#,
            json_escape(stage),
            json_escape(raw)
        ),
    );
    -1
}
unsafe fn path_str<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    CStr::from_ptr(p).to_str().ok()
}

/// 主机 altIRK 必须跨运行持久化（与配对文件一起存），否则 authTag 对不上。
/// 存配对文件旁的 sidecar（hex），不进日志。
fn load_or_create_host_alt_irk(pairing_path: &str) -> [u8; 16] {
    let sidecar = format!("{pairing_path}.host-alt-irk");
    if let Ok(hex) = std::fs::read_to_string(&sidecar) {
        let hex = hex.trim();
        if hex.len() == 32 {
            let mut out = [0u8; 16];
            let mut ok = true;
            for i in 0..16 {
                match u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16) {
                    Ok(b) => out[i] = b,
                    Err(_) => ok = false,
                }
            }
            if ok {
                return out;
            }
        }
    }
    // 用时间+进程号混合生成并落盘；正式版应换系统随机源复核。
    let seed = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0)
        ^ ((std::process::id() as u128) << 64);
    let mut out = [0u8; 16];
    let mut x = seed | 1;
    for b in out.iter_mut() {
        // xorshift128 风格混合，仅作 spike 持久标识生成
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        *b = (x & 0xff) as u8;
    }
    let hex: String = out.iter().map(|b| format!("{b:02x}")).collect();
    let _ = std::fs::write(&sidecar, hex);
    out
}

/// 1. 配对 host：生成主机身份 → 绑监听 → cb 回 advertise（Swift 做
/// Bonjour 广播，service_id 与 TXT identifier 必须一致）→ 设备连入后
/// PairableHost::accept 跑 SRP pair-setup，PIN 经 cb 回 pin，
/// 成功把 RPPairing 文件写入 pairing_path 并回 paired。
#[no_mangle]
pub extern "C" fn jarvis_pair_host(
    pairing_path: *const c_char,
    cb: EventCb,
    ctx: *mut c_void,
) -> i32 {
    let Some(path) = (unsafe { path_str(pairing_path) }) else {
        return err(cb, ctx, "pairing", "pairing_path 为空");
    };
    let path = path.to_string();
    STOP.store(false, Ordering::SeqCst);
    let cb_addr = cb as usize;
    let ctx_addr = ctx as usize;
    runtime().block_on(async move {
        let cb: EventCb = unsafe { std::mem::transmute(cb_addr) };
        let ctx = ctx_addr as *mut c_void;
        let mut pairing_file = RpPairingFile::generate("Jarvis");
        let service_id = pairing_file.identifier().to_string();
        // model 保持 Mac 标识，iOS 才把 host 当电脑（idevice 文档要求）。
        let mut host_info = PairableHostInfo::generate("Jarvis", "MacBookPro18,3");
        host_info.alt_irk = load_or_create_host_alt_irk(&path);
        // 设备经本地网络连入，监听必须绑所有接口，不能只绑 127.0.0.1。
        let listener = match tokio::net::TcpListener::bind("0.0.0.0:0").await {
            Ok(l) => l,
            Err(e) => return err(cb, ctx, "pairing", &format!("配对监听绑定失败: {e}")),
        };
        let port = match listener.local_addr() {
            Ok(a) => a.port(),
            Err(e) => return err(cb, ctx, "pairing", &format!("读监听端口失败: {e}")),
        };
        let txt: Vec<String> = host_info
            .mdns_txt_records(&service_id)
            .iter()
            .map(|(k, v)| format!(r#""{}":"{}""#, json_escape(k), json_escape(v)))
            .collect();
        progress(cb, ctx, "pairing", &format!("配对监听已绑 0.0.0.0:{port}，等广播"));
        emit(
            cb,
            ctx,
            &format!(
                r#"{{"event":"advertise","service_id":"{}","port":{},"txt":{{{}}}}}"#,
                json_escape(&service_id),
                port,
                txt.join(",")
            ),
        );
        // 最多等 180 秒设备连入，用户点停止立即退出。
        let mut stream = None;
        for _ in 0..180 {
            if STOP.load(Ordering::SeqCst) {
                return err(cb, ctx, "pairing", "配对已被停止");
            }
            match tokio::time::timeout(Duration::from_secs(1), listener.accept()).await {
                Ok(Ok((s, addr))) => {
                    progress(cb, ctx, "pairing", &format!("设备已连入 {addr}"));
                    stream = Some(s);
                    break;
                }
                Ok(Err(e)) => return err(cb, ctx, "pairing", &format!("accept 失败: {e}")),
                Err(_) => continue,
            }
        }
        let Some(stream) = stream else {
            return err(
                cb,
                ctx,
                "pairing",
                "180 秒内没有设备连入：确认开发者模式里点了「与贾维斯配对」、本地网络权限已给、Wi-Fi 开着",
            );
        };
        let mut host = PairableHost::new(RpPairingSocket::new_device(stream), host_info);
        let pin_cb = move |pin: String| async move {
            let cb: EventCb = unsafe { std::mem::transmute(cb_addr) };
            let ctx = ctx_addr as *mut c_void;
            emit(
                cb,
                ctx,
                &format!(r#"{{"event":"pin","pin":"{}"}}"#, json_escape(&pin)),
            );
        };
        match host.accept(&mut pairing_file, pin_cb).await {
            Ok(peer) => {
                progress(
                    cb,
                    ctx,
                    "pairing",
                    &format!("配对握手完成：{}（{}）", peer.name, peer.model),
                );
                match pairing_file.write_to_file(&path).await {
                    Ok(()) => {
                        emit(cb, ctx, r#"{"event":"paired"}"#);
                        0
                    }
                    Err(e) => err(cb, ctx, "pairing", &format!("配对文件落盘失败: {e:?}")),
                }
            }
            Err(e) => err(cb, ctx, "pairing", &format!("PairableHost accept 失败: {e:?}")),
        }
    })
}

/// 2. 回环应答端：绑 UDP 127.0.0.1:51820 收 WireGuard 隧道包并计数。
/// TODO(spike): Noise_IKpsk2 应答 + ChaCha20-Poly1305 解密 + 地址对调
/// 反射自写（SideStore 隧道同款固定密钥，只听本机）。没反射之前隧道
/// TCP 通不了，jarvis_tunnel_connect 会如实报超时，不假装。
/// 端口被 siboot 等占用如实报错，不抢。
#[no_mangle]
pub extern "C" fn jarvis_loopback_start(cb: EventCb, ctx: *mut c_void) -> i32 {
    {
        let guard = LOOPBACK.lock().unwrap();
        if guard.is_some() {
            progress(cb, ctx, "loopback", "回环应答端已在跑");
            return 0;
        }
    }
    let socket = match UdpSocket::bind("127.0.0.1:51820") {
        Ok(s) => s,
        Err(e) => {
            return err(
                cb,
                ctx,
                "loopback",
                &format!("UDP 127.0.0.1:51820 绑定失败（多半是 siboot/a-Shell 还占着，先关掉）: {e}"),
            )
        }
    };
    let _ = socket.set_read_timeout(Some(Duration::from_millis(500)));
    let counter = match socket.try_clone() {
        Ok(s) => s,
        Err(e) => return err(cb, ctx, "loopback", &format!("回环 socket 克隆失败: {e}")),
    };
    *LOOPBACK.lock().unwrap() = Some(socket);
    STOP.store(false, Ordering::SeqCst);
    let cb_addr = cb as usize;
    let ctx_addr = ctx as usize;
    std::thread::spawn(move || {
        let cb: EventCb = unsafe { std::mem::transmute(cb_addr) };
        let ctx = ctx_addr as *mut c_void;
        let mut buf = [0u8; 2048];
        let mut count: u64 = 0;
        while !STOP.load(Ordering::SeqCst) {
            match counter.recv_from(&mut buf) {
                Ok((n, from)) => {
                    count += 1;
                    if count == 1 || count % 50 == 0 {
                        progress(
                            cb,
                            ctx,
                            "loopback",
                            &format!("收到第 {count} 个隧道包（{n} 字节，来自 {from}）"),
                        );
                    }
                }
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock
                        || e.kind() == std::io::ErrorKind::TimedOut => {}
                Err(e) => {
                    progress(cb, ctx, "loopback", &format!("回环收包报错: {e}"));
                    break;
                }
            }
        }
    });
    progress(
        cb,
        ctx,
        "loopback",
        "回环 UDP 127.0.0.1:51820 已绑（WireGuard 解密反射 spike 未完成，隧道包只计数不反射）",
    );
    0
}

#[no_mangle]
pub extern "C" fn jarvis_loopback_stop() {
    STOP.store(true, Ordering::SeqCst);
    *LOOPBACK.lock().unwrap() = None;
}

/// 3. 建隧道：读配对文件 → 连 10.7.0.1:49152 pair-verify →
/// create_tcp_listener → TLS-PSK/CDTunnel → 用户态 TCP 栈 → RSD 握手。
/// 成功后会话常驻 SESSION，DDI/拉起复用。
#[no_mangle]
pub extern "C" fn jarvis_tunnel_connect(
    pairing_path: *const c_char,
    cb: EventCb,
    ctx: *mut c_void,
) -> i32 {
    let Some(path) = (unsafe { path_str(pairing_path) }) else {
        return err(cb, ctx, "loopback", "pairing_path 为空");
    };
    let path = path.to_string();
    let cb_addr = cb as usize;
    let ctx_addr = ctx as usize;
    runtime().block_on(async move {
        let cb: EventCb = unsafe { std::mem::transmute(cb_addr) };
        let ctx = ctx_addr as *mut c_void;
        let mut pairing_file = match RpPairingFile::read_from_file(&path).await {
            Ok(f) => f,
            Err(e) => return err(cb, ctx, "pairing", &format!("读配对文件失败: {e:?}")),
        };
        progress(cb, ctx, "loopback", "TCP 连 10.7.0.1:49152（remotepairingd）…");
        let stream = match tokio::time::timeout(
            Duration::from_secs(15),
            tokio::net::TcpStream::connect("10.7.0.1:49152"),
        )
        .await
        {
            Ok(Ok(s)) => s,
            Ok(Err(e)) => {
                return err(
                    cb,
                    ctx,
                    "loopback",
                    &format!("TCP 连 10.7.0.1:49152 失败: {e}（查 WireGuard Loopback、Wi-Fi；回环反射未接上时这里本来就通不了）"),
                )
            }
            Err(_) => {
                return err(
                    cb,
                    ctx,
                    "loopback",
                    "TCP 连 10.7.0.1:49152 超时 15 秒（回环反射未接上或 WireGuard 没开）",
                )
            }
        };
        let mut client =
            RemotePairingClient::new(RpPairingSocket::new(stream), "Jarvis");
        if let Err(e) = client.validate_pairing(&mut pairing_file).await {
            return err(cb, ctx, "pairing", &format!("pair-verify 失败: {e:?}"));
        }
        progress(cb, ctx, "loopback", "pair-verify 通过");
        // validate 可能更新 alt_irk，写回配对文件保住。
        if let Err(e) = pairing_file.write_to_file(&path).await {
            progress(cb, ctx, "pairing", &format!("配对文件写回失败（不阻断）: {e:?}"));
        }
        let listener_port = match client.create_tcp_listener().await {
            Ok(p) => p,
            Err(e) => {
                return err(cb, ctx, "loopback", &format!("create_tcp_listener 失败: {e:?}"))
            }
        };
        let key = client.encryption_key().to_vec();
        progress(
            cb,
            ctx,
            "loopback",
            &format!("设备隧道监听端口 {listener_port}，建 TLS-PSK 隧道…"),
        );
        let tunnel_stream = match tokio::time::timeout(
            Duration::from_secs(15),
            tokio::net::TcpStream::connect(("10.7.0.1", listener_port)),
        )
        .await
        {
            Ok(Ok(s)) => s,
            Ok(Err(e)) => {
                return err(cb, ctx, "loopback", &format!("连隧道端口 {listener_port} 失败: {e}"))
            }
            Err(_) => {
                return err(cb, ctx, "loopback", &format!("连隧道端口 {listener_port} 超时 15 秒"))
            }
        };
        let tunnel = match connect_tls_psk_tunnel_native(tunnel_stream, &key).await {
            Ok(t) => t,
            Err(e) => return err(cb, ctx, "loopback", &format!("TLS-PSK/CDTunnel 握手失败: {e:?}")),
        };
        let client_address = tunnel.info.client_address.clone();
        let server_address = tunnel.info.server_address.clone();
        let mtu = tunnel.info.mtu;
        let server_rsd_port = tunnel.info.server_rsd_port;
        let client_ip: IpAddr = match client_address.parse() {
            Ok(ip) => ip,
            Err(e) => return err(cb, ctx, "loopback", &format!("隧道 client_address 解析失败: {e}")),
        };
        let server_ip: IpAddr = match server_address.parse() {
            Ok(ip) => ip,
            Err(e) => return err(cb, ctx, "loopback", &format!("隧道 server_address 解析失败: {e}")),
        };
        progress(
            cb,
            ctx,
            "loopback",
            &format!(
                "隧道通了：本机 {} 设备 {} RSD 端口 {}",
                client_address, server_address, server_rsd_port
            ),
        );
        // Adapter 是 jktcp 的（idevice::tcp 转出），参数要
        // Box<dyn jktcp::ReadWrite>；与 idevice::ReadWrite 是两个不同
        // trait 对象，显式 cast 成后者会类型对不上。去掉 cast，让
        // 编译器按参数推断成 jktcp 的（内层流满足其 blanket bounds：
        // AsyncRead+AsyncWrite+Unpin+Send+Sync+Debug）。也不要为此
        // 直加 jktcp 依赖，版本与 idevice 内置的不一致会再撞 trait 身份。
        let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), client_ip, server_ip);
        adapter.set_mss((mtu as usize).saturating_sub(60));
        let mut handle = adapter.to_async_handle();
        let rsd_stream = match handle.connect_to_service_port(server_rsd_port).await {
            Ok(s) => s,
            Err(e) => return err(cb, ctx, "loopback", &format!("连 RSD 端口失败: {e:?}")),
        };
        let handshake = match RsdHandshake::new(rsd_stream).await {
            Ok(h) => h,
            Err(e) => return err(cb, ctx, "loopback", &format!("RSD 握手失败: {e:?}")),
        };
        let mut names: Vec<&String> = handshake.services.keys().collect();
        names.sort();
        progress(
            cb,
            ctx,
            "loopback",
            &format!("RSD 服务 {} 个：{}", names.len(), names.iter().map(|s| s.as_str()).collect::<Vec<_>>().join(",")),
        );
        *SESSION.lock().unwrap() = Some(Session { handle, handshake });
        0
    })
}

/// 4. 确保 DDI：cryptexd 查 com.apple.MobileAsset.DDI，已装跳过；
/// 未装则加载 Swift 已下载校验的镜像做个性化安装（install_ddi）。
#[no_mangle]
pub extern "C" fn jarvis_ensure_ddi(
    ddi_dir: *const c_char,
    cb: EventCb,
    ctx: *mut c_void,
) -> i32 {
    let Some(dir) = (unsafe { path_str(ddi_dir) }) else {
        return err(cb, ctx, "ddi", "ddi_dir 为空");
    };
    let dir = dir.to_string();
    let cb_addr = cb as usize;
    let ctx_addr = ctx as usize;
    runtime().block_on(async move {
        let cb: EventCb = unsafe { std::mem::transmute(cb_addr) };
        let ctx = ctx_addr as *mut c_void;
        let Some(mut session) = SESSION.lock().unwrap().take() else {
            return err(cb, ctx, "ddi", "隧道会话不在，先点连接（建隧道）再装 DDI");
        };
        let result = async {
            match installed_ddi(&mut session.handle, &mut session.handshake).await {
                Ok(Some(inst)) => {
                    progress(
                        cb,
                        ctx,
                        "ddi",
                        &format!("DDI 已装：{} {}", inst.identifier, inst.version),
                    );
                    return 0;
                }
                Ok(None) => progress(cb, ctx, "ddi", "DDI 未装，准备个性化安装"),
                Err(e) => return err(cb, ctx, "ddi", &format!("cryptexd 查已装 DDI 失败: {e:?}")),
            }
            let assets = match Cryptex1Assets::load(&dir).await {
                Ok(a) => a,
                Err(e) => {
                    return err(
                        cb,
                        ctx,
                        "ddi",
                        &format!("Cryptex1Assets::load({dir}) 失败: {e:?}（目录结构与期望的 Restore 布局可能对不上，照此报错调 DDIStore 下载布局）"),
                    )
                }
            };
            match install_ddi(&mut session.handle, &mut session.handshake, &assets).await {
                Ok(inst) => {
                    progress(
                        cb,
                        ctx,
                        "ddi",
                        &format!("DDI 安装完成：{} {}", inst.identifier, inst.version),
                    );
                    0
                }
                Err(e) => err(cb, ctx, "ddi", &format!("install_ddi 失败: {e:?}")),
            }
        }
        .await;
        *SESSION.lock().unwrap() = Some(session);
        result
    })
}

/// 5. 拉起 Runner：先探 8100 是否已在线。
/// TODO(spike): idevice XCUITestService::new 收 Arc<dyn IdeviceProvider>
/// （lockdown 世界），本机配对只有 RpPairingFile+tunnel/RSD，需要自研
/// tunnel-backed IdeviceProvider 桥接（connect(port) 映射到 RSD、
/// get_pairing_file 语义），库内无现成实现——这是拉起一步的最大未知。
/// 桥接接上后：installation_proxy 按 xctrunner 后缀查实际 Bundle ID
/// （不写死，防 siboot 加团队后缀），TestConfig.runner_env 注入
/// JARVIS_RUNNER_TOKEN（字符串值），XCUITestService::run 常驻。
#[no_mangle]
pub extern "C" fn jarvis_launch_runner(
    token: *const c_char,
    cb: EventCb,
    ctx: *mut c_void,
) -> i32 {
    let Some(token) = (unsafe { path_str(token) }) else {
        return err(cb, ctx, "launch", "token 为空");
    };
    if token.len() < 32 {
        return err(cb, ctx, "token", "令牌太短，拒绝拉起");
    }
    let has_session = SESSION.lock().unwrap().is_some();
    progress(
        cb,
        ctx,
        "launch",
        &format!("隧道会话{}", if has_session { "在" } else { "不在" }),
    );
    let addr: std::net::SocketAddr = "127.0.0.1:8100".parse().unwrap();
    match std::net::TcpStream::connect_timeout(&addr, Duration::from_secs(2)) {
        Ok(_) => {
            progress(cb, ctx, "launch", "127.0.0.1:8100 已有服务在听，交给 Swift 探活确认是不是 Runner");
            0
        }
        Err(e) => err(
            cb,
            ctx,
            "launch",
            &format!(
                "127.0.0.1:8100 没人听（{e}），且经 testmanagerd 拉起的 IdeviceProvider 桥接还没接上（spike 未完成，见 core/src/lib.rs TODO）"
            ),
        ),
    }
}

/// 停会话/隧道（急停、锁屏、用户说停时调用）。
#[no_mangle]
pub extern "C" fn jarvis_session_stop() {
    STOP.store(true, Ordering::SeqCst);
    *SESSION.lock().unwrap() = None;
}
