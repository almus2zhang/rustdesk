//! Built-in HTTP `.avi` disguised Web Remote Desktop server.
//!
//! Runs on a dedicated TCP port (default `21120`) completely isolated from
//! RustDesk's native `21118` protocol, so existing desktop/mobile connections
//! are unaffected.
//!
//! Login uses a single-use random `nonce` + `HMAC-SHA256(h1, nonce)`, where
//! `h1 = SHA256(web password + salt)`. A Web login stays pending until it is
//! approved in the CM window; streams and input are rejected before approval.
//! `/live.avi` video frames and `/api/input` payloads use per-session
//! `ChaCha20` derived from `SHA256(h1 || nonce)`.

use std::{
    collections::HashMap,
    net::SocketAddr,
    sync::{
        atomic::{AtomicBool, AtomicI32, AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex, Once,
    },
    time::{Duration, Instant},
};

use hbb_common::{
    base64::{engine::general_purpose::STANDARD as BASE64_STD, Engine as _},
    config::{Config, LocalConfig},
    log,
    message_proto::{message, ControlKey, KeyEvent, MouseEvent},
    rand::{self, RngCore},
    sodiumoxide::utils::memcmp,
    tokio::{
        self,
        io::{AsyncBufRead, AsyncBufReadExt, AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt, BufReader},
        net::{TcpListener, TcpStream},
        sync::mpsc,
    },
};
use sha2::{Digest, Sha256};

#[cfg(feature = "hwcodec")]
use scrap::{
    codec::{EncoderApi, EncoderCfg},
    hwcodec::{HwRamEncoder, HwRamEncoderConfig},
};

use crate::common::input::{
    MOUSE_BUTTON_LEFT, MOUSE_BUTTON_RIGHT, MOUSE_BUTTON_WHEEL, MOUSE_TYPE_DOWN, MOUSE_TYPE_MOVE,
    MOUSE_TYPE_MOVE_RELATIVE, MOUSE_TYPE_UP, MOUSE_TYPE_WHEEL,
};
use crate::server::input_service::{handle_key, handle_mouse};

const DEFAULT_WEB_AVI_PORT: u16 = 21120;
const WEB_CLIENT_HTML: &str = include_str!("web_client.html");
const AVI_MAGIC_HEADER: &[u8; 12] = b"RIFF\xff\xff\xff\x7fAVI ";
const WEB_PASSWORD_H1_OPTION: &str = "web-password-h1";
const WEB_PASSWORD_SALT_OPTION: &str = "web-password-salt";
const WEB_EMAIL_AUTH_OPTION: &str = "web-email-auth";
const WEB_EMAIL_ADDRESS_OPTION: &str = "web-email-address";
const WEB_EMAIL_TOKEN_OPTION: &str = "web-email-token";
const WEB_EMAIL_SMTP_HOST_OPTION: &str = "web-email-smtp-host";
const WEB_EMAIL_SMTP_PORT_OPTION: &str = "web-email-smtp-port";
const WEB_EMAIL_KEY_BASE_URL_OPTION: &str = "web-email-key-base-url";
const WEB_REMEMBER_AUTH_OPTION: &str = "web-remember-auth";
const WEB_TRUSTED_CLIENTS_OPTION: &str = "web-trusted-clients";
const WEB_ACCESS_HISTORY_OPTION: &str = "web-access-history";
const WEB_KICK_RECORDS_OPTION: &str = "web-kick-records";
const DEFAULT_WEB_EMAIL: &str = "9705333@qq.com";
const WEB_AUTH_PENDING_TTL_SECS: u64 = 300;
const WEB_VERIFY_COOLDOWN_SECS: u64 = 60;
const WEB_SESSION_IDLE_TTL_SECS: u64 = 43200;
const BOT_BG_W: u32 = 280;
const BOT_BG_H: u32 = 130;
const BOT_PIECE_SIZE: u32 = 44;

fn parse_option_from_toml(path: &std::path::Path, key: &str) -> String {
    let Ok(text) = std::fs::read_to_string(path) else {
        return String::new();
    };
    for line in text.lines() {
        let line = line.trim();
        if let Some((k, v)) = line.split_once('=') {
            if k.trim() == key {
                return v.trim().trim_matches('\'').trim_matches('"').to_owned();
            }
        }
    }
    String::new()
}

fn find_user_local_toml_with_web_password() -> Option<(String, String)> {
    #[cfg(windows)]
    {
        if let Ok(entries) = std::fs::read_dir(r"C:\Users") {
            for entry in entries.flatten() {
                let p = entry
                    .path()
                    .join(r"AppData\Roaming\RustDesk\config\RustDesk_local.toml");
                if p.exists() {
                    let h1 = parse_option_from_toml(&p, WEB_PASSWORD_H1_OPTION);
                    if from_hex_32(&h1).is_some() {
                        let salt = parse_option_from_toml(&p, WEB_PASSWORD_SALT_OPTION);
                        return Some((h1, salt));
                    }
                }
            }
        }
    }
    None
}

fn get_web_password_storage_and_salt() -> (String, String) {
    let h1_mem = LocalConfig::get_option(WEB_PASSWORD_H1_OPTION);
    if from_hex_32(&h1_mem).is_some() {
        return (h1_mem, LocalConfig::get_option(WEB_PASSWORD_SALT_OPTION));
    }
    let h1_disk = LocalConfig::get_option_from_file(WEB_PASSWORD_H1_OPTION);
    if from_hex_32(&h1_disk).is_some() {
        return (
            h1_disk,
            LocalConfig::get_option_from_file(WEB_PASSWORD_SALT_OPTION),
        );
    }
    if let Some(pair) = find_user_local_toml_with_web_password() {
        return pair;
    }
    (String::new(), String::new())
}

pub fn is_web_password_set() -> bool {
    let (h1, _) = get_web_password_storage_and_salt();
    from_hex_32(&h1).is_some()
}

#[cfg(feature = "flutter")]
fn push_cm_event(evt: String) {
    let _ = crate::flutter::push_global_event(crate::flutter::APP_TYPE_CM, evt);
}

#[cfg(not(feature = "flutter"))]
fn push_cm_event(_evt: String) {}

#[cfg(feature = "flutter")]
async fn show_web_login_cm(data: crate::ipc::Data) {
    // Windows: 弹一个独立的 Yes/No 系统窗口，不依赖 CM 窗口状态。
    // CM 窗口在被控中会被置灰/隐藏，用户可能看不到授权卡片。
    #[cfg(windows)]
    if let crate::ipc::Data::Login { id, peer_id, .. } = &data {
        let cm_id = *id;
        let peer = peer_id.clone();
        std::thread::spawn(move || {
            let text = format!(
                "有 Web 浏览器请求远程连接本机（{}）。\n\n是否允许该连接？",
                peer
            );
            let approved = crate::platform::message_box_yesno(&text, "RustDesk Web 授权");
            resolve_web_login(cm_id, approved);
        });
    }
    if let Ok(mut c) = crate::ipc::connect(1000, "_cm").await {
        // IPC 发送也可能在 CM 繁忙/不消费时阻塞，加超时避免拖死认证请求。
        let _ = tokio::time::timeout(Duration::from_millis(1500), c.send(&data)).await;
    }
}

#[cfg(not(feature = "flutter"))]
async fn show_web_login_cm(_data: crate::ipc::Data) {}

/// Web UI password is independent from the RustDesk permanent password.
/// Stored as hex(SHA256(password + salt)) in ordinary options.
pub fn set_web_password(password: &str) {
    if password.is_empty() {
        LocalConfig::set_option(WEB_PASSWORD_H1_OPTION.to_owned(), "".to_owned());
        LocalConfig::set_option(WEB_PASSWORD_SALT_OPTION.to_owned(), "".to_owned());
        return;
    }
    let mut salt = LocalConfig::get_option(WEB_PASSWORD_SALT_OPTION);
    if salt.is_empty() {
        salt = Config::get_auto_password(6);
    }
    let mut hasher = Sha256::new();
    hasher.update(password.as_bytes());
    hasher.update(salt.as_bytes());
    let mut h1 = [0u8; 32];
    h1.copy_from_slice(&hasher.finalize());
    let h1_hex = to_hex(&h1);
    LocalConfig::set_option(WEB_PASSWORD_H1_OPTION.to_owned(), h1_hex.clone());
    LocalConfig::set_option(WEB_PASSWORD_SALT_OPTION.to_owned(), salt.clone());
    let _ = std::thread::spawn(move || {
        let rt = hbb_common::tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build();
        if let Ok(rt) = rt {
            rt.block_on(async move {
                let _ = crate::ipc::set_config_async("web-password-h1", h1_hex).await;
                let _ = crate::ipc::set_config_async("web-password-salt", salt).await;
            });
        }
    });
}

struct ChallengeEntry {
    created_at: Instant,
}

#[derive(Clone)]
struct WebSession {
    stream_key: [u8; 32],
    last_active: Instant,
    last_input_seq: u32,
    pending_trust: Option<(String, String)>,
    record_id: String,
    connect_ts: i64,
}

struct PendingWebLogin {
    stream_key: [u8; 32],
    cm_id: i32,
    created_at: Instant,
    totp_ok: bool,
    bot_verified: bool,
    bot_target_x: i32,
    bot_attempts: u8,
    bot_refreshes: u8,
    client: String,
    client_id: String,
    req_host: String,
    req_proto: String,
}

#[derive(Default)]
struct ClientRateState {
    last_email_at: Option<Instant>,
    blocked_until: Option<Instant>,
    password_fails: u8,
}

const WEB_2FA_TRUSTED_OPTION: &str = "web-2fa-trusted";

fn web_client_key(peer: &str) -> String {
    peer.rsplit_once(':')
        .map(|(host, _)| host.to_owned())
        .unwrap_or_else(|| peer.to_owned())
}

#[allow(dead_code)]
fn is_web_2fa_trusted(client: &str) -> bool {
    LocalConfig::get_option_from_file(WEB_2FA_TRUSTED_OPTION)
        .split(',')
        .any(|x| x == client)
}

fn trust_web_2fa(client: &str) {
    let mut list: Vec<String> = LocalConfig::get_option_from_file(WEB_2FA_TRUSTED_OPTION)
        .split(',')
        .filter(|x| !x.is_empty() && *x != client)
        .map(|x| x.to_owned())
        .collect();
    list.push(client.to_owned());
    LocalConfig::set_option(WEB_2FA_TRUSTED_OPTION.to_owned(), list.join(","));
}

#[derive(Clone)]
struct ActiveTunnel {
    tx_in: mpsc::Sender<Vec<u8>>,
    last_seq: Arc<AtomicU64>,
}

lazy_static::lazy_static! {
    static ref CHALLENGES: Mutex<HashMap<String, ChallengeEntry>> = Mutex::new(HashMap::new());
    static ref WEB_SESSIONS: Mutex<HashMap<String, WebSession>> = Mutex::new(HashMap::new());
    static ref WEB_PENDING: Mutex<HashMap<String, PendingWebLogin>> = Mutex::new(HashMap::new());
    static ref WEB_LOGIN_IDS: Mutex<HashMap<i32, String>> = Mutex::new(HashMap::new());
    static ref WEB_EMAIL_KEYS: Mutex<HashMap<String, (String, Instant)>> = Mutex::new(HashMap::new());
    static ref AUTH_RATE_LIMITS: Mutex<HashMap<String, ClientRateState>> = Mutex::new(HashMap::new());
    static ref LAST_EMAIL_SENT_AT: Mutex<Option<Instant>> = Mutex::new(None);
    static ref WEB_META_LOCK: Mutex<()> = Mutex::new(());
    static ref IP_GEO_CACHE: Mutex<HashMap<String, String>> = Mutex::new(HashMap::new());
    static ref DISPLAY_SIZE: Mutex<(i32, i32)> = Mutex::new((1920, 1080));
    // (window origin x/y, crop left/top) for mapping web input back to screen coordinates.
    static ref CROP_ORIGIN: Mutex<(i32, i32, i32, i32)> = Mutex::new((0, 0, 0, 0));
    static ref TUNNEL_PENDING: Mutex<HashMap<String, (Instant, TcpStream, bool)>> = Mutex::new(HashMap::new());
    static ref TUNNEL_ACTIVE: Mutex<HashMap<String, ActiveTunnel>> = Mutex::new(HashMap::new());
}

static STARTED: Once = Once::new();
static ACTIVE_STREAMS: AtomicUsize = AtomicUsize::new(0);
static ACTIVE_AUDIO_STREAMS: AtomicUsize = AtomicUsize::new(0);
const MAX_AUDIO_STREAMS: usize = 4;
static WEB_CM_ID: AtomicI32 = AtomicI32::new(-1);

/// Called by the CM Accept/Reject buttons through `cm_login_res`.
/// Returns true when this id belongs to a pending Web login.
pub fn resolve_web_login(cm_id: i32, approved: bool) -> bool {
    let token = WEB_LOGIN_IDS.lock().unwrap().remove(&cm_id);
    let Some(token) = token else {
        return false;
    };
    let pending = WEB_PENDING.lock().unwrap().remove(&token);
    if let Some(p) = pending {
        if approved {
            let pending_trust =
                issue_trusted_client_secret(&p.client_id, &p.client, "弹窗授权");
            let (record_id, connect_ts) =
                record_access_start(&p.client_id, &p.client, "弹窗授权");
            WEB_SESSIONS.lock().unwrap().insert(
                token.clone(),
                WebSession {
                    stream_key: p.stream_key,
                    last_active: Instant::now(),
                    last_input_seq: 0,
                    pending_trust,
                    record_id,
                    connect_ts,
                },
            );
        }
    }
    let evt = serde_json::json!({
        "name": "on_client_remove",
        "id": cm_id.to_string(),
        "close": "true",
    })
    .to_string();
    push_cm_event(evt);
    true
}

fn current_web_avi_port() -> u16 {
    Config::get_option("web-avi-port")
        .parse::<u16>()
        .ok()
        .filter(|&p| p > 0)
        .unwrap_or(DEFAULT_WEB_AVI_PORT)
}

fn is_web_ui_enabled() -> bool {
    Config::get_option("enable-web-avi") != "N"
}

/// When enabled, the Web client is view-only: every interactive request
/// (input, input_stream) is rejected, so the remote desktop cannot be touched.
fn is_web_view_only() -> bool {
    Config::get_option("enable-web-view-only") == "Y"
}

/// Number of active, controllable Web sessions.
/// When the Web side is view-only it cannot touch the desktop, so it is not
/// counted (the local settings page must not lock for a pure viewer).
pub fn active_web_session_count() -> usize {
    if is_web_view_only() {
        return 0;
    }
    WEB_SESSIONS.lock().unwrap().len()
}

fn avi_backend_port(public_port: u16) -> u16 {
    if public_port <= 55000 {
        public_port + 10000
    } else {
        public_port - 10000
    }
}

/// Runs in Windows `--service` (Session 0), which never restarts across
/// Console / LogonUI / RDP / UAC session switches.
/// - Handles AVI RDP tunnels (`target=rdp`) directly in Session 0 -> `127.0.0.1:<rdp_port>`.
/// - Transparently forwards all other HTTP/AVI traffic to `--server` on `127.0.0.1:<backend_port>`.
#[cfg(windows)]
pub fn start_service_avi_gateway() {
    static SERVICE_STARTED: Once = Once::new();
    SERVICE_STARTED.call_once(|| {
        tokio::spawn(async move {
            loop {
                let port = current_web_avi_port();
                let backend_port = avi_backend_port(port);
                let addr = SocketAddr::from(([0, 0, 0, 0], port));
                let listener = match crate::stun_nat::listen_any_reusable(port).await {
                    Ok(l) => {
                        log::info!(
                            "Service AVI gateway listening on http://0.0.0.0:{} (backend 127.0.0.1:{})",
                            port,
                            backend_port
                        );
                        l
                    }
                    Err(e) => {
                        log::warn!("Failed to bind Service AVI gateway on {}: {}", addr, e);
                        tokio::time::sleep(Duration::from_secs(5)).await;
                        continue;
                    }
                };
                loop {
                    tokio::select! {
                        res = listener.accept() => {
                            match res {
                                Ok((stream, peer)) => {
                                    let _ = stream.set_nodelay(true);
                                    tokio::spawn(async move {
                                        if let Err(e) = handle_service_gateway_conn(stream, peer, backend_port).await {
                                            log::debug!("Service AVI gateway conn {} closed: {}", peer, e);
                                        }
                                    });
                                }
                                Err(e) => {
                                    log::warn!("Service AVI gateway accept error: {}", e);
                                    tokio::time::sleep(Duration::from_millis(200)).await;
                                }
                            }
                        }
                        _ = tokio::time::sleep(Duration::from_secs(2)) => {
                            if current_web_avi_port() != port {
                                log::info!("Service AVI gateway port changed, rebinding listener");
                                break;
                            }
                        }
                    }
                }
            }
        });
    });
}

#[cfg(windows)]
async fn handle_service_gateway_conn(
    mut stream: TcpStream,
    peer: SocketAddr,
    backend_port: u16,
) -> std::io::Result<()> {
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 4096];
    let header_end = loop {
        match tokio::time::timeout(Duration::from_secs(10), stream.read(&mut tmp)).await {
            Ok(Ok(0)) => return Ok(()),
            Ok(Ok(n)) => {
                buf.extend_from_slice(&tmp[..n]);
                if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                    break pos + 4;
                }
                if buf.len() > 65536 {
                    return send_http_response(
                        &mut stream,
                        "431 Request Header Fields Too Large",
                        "text/plain",
                        b"Header too large",
                    )
                    .await;
                }
            }
            Ok(Err(e)) => return Err(e),
            Err(_) => return Ok(()),
        }
    };

    let header_str = String::from_utf8_lossy(&buf[..header_end]);
    let mut lines = header_str.lines();
    let req_line = lines.next().unwrap_or("");
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let raw_target = parts.next().unwrap_or("/");
    let (path, query) = raw_target.split_once('?').unwrap_or((raw_target, ""));

    // Route AVI RDP tunnels directly inside Session 0 so --server restarts never drop RDP.
    // Match `sid.starts_with("rdp-")` so downlink URL stays pure `/t/rdp-<id>/live.avi`
    // (no query string after `.avi`, preserving ISP AVI QoS bypass), while keeping
    // backward compatibility with `?target=rdp`.
    // Only allow unauthenticated raw-RDP AVI tunnel when explicitly opted in.
    // By default, `avi:` RDP peers authenticate through Rdesk PortForward over `/t/<id>/live.avi`.
    let allow_raw_rdp_avi =
        hbb_common::config::Config::get_option("allow-direct-rdp-mux") == "Y";
    if allow_raw_rdp_avi
        && method == "GET"
        && path.starts_with("/t/")
        && path.ends_with("/live.avi")
    {
        let sid = path.trim_start_matches("/t/").trim_end_matches("/live.avi");
        if sid.starts_with("rdp-") || parse_query_param(query, "target") == Some("rdp") {
            return handle_tunnel_down_sid(stream, sid, true).await;
        }
    }
    if allow_raw_rdp_avi
        && method == "POST"
        && (path == "/api/t_up" || (path.starts_with("/t/") && path.ends_with("/up.avi")))
    {
        let sid = if path == "/api/t_up" {
            parse_query_param(query, "sid").unwrap_or("").to_owned()
        } else {
            path.trim_start_matches("/t/")
                .trim_end_matches("/up.avi")
                .to_owned()
        };
        if sid.starts_with("rdp-") || parse_query_param(query, "target") == Some("rdp") {
            let first_seq: u64 = parse_query_param(query, "seq")
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
            let req_rdp_port: u16 = parse_query_param(query, "rdp_port")
                .and_then(|s| s.parse().ok())
                .unwrap_or(0);
            let rdp_port: u16 = if req_rdp_port == 0 || req_rdp_port == 3389 {
                crate::rendezvous_mediator::get_local_rdp_port()
            } else {
                req_rdp_port
            };
            let mut content_length: usize = 0;
            for line in lines {
                if let Some((k, v)) = line.split_once(':') {
                    if k.trim().eq_ignore_ascii_case("content-length") {
                        content_length = v.trim().parse().unwrap_or(0);
                    }
                }
            }
            return handle_tunnel_up_keepalive(
                None,
                stream,
                peer,
                sid,
                first_seq,
                buf[header_end..].to_vec(),
                content_length,
                Some(rdp_port),
            )
            .await;
        }
    }

    // All other traffic (Web Client, RustDesk AVI tunnel) -> forward to --server backend.
    let backend_addr = SocketAddr::from(([127, 0, 0, 1], backend_port));
    match tokio::time::timeout(Duration::from_secs(5), TcpStream::connect(backend_addr)).await {
        Ok(Ok(mut backend)) => {
            let _ = backend.set_nodelay(true);
            backend.write_all(&buf).await?;
            let _ = tokio::io::copy_bidirectional(&mut stream, &mut backend).await;
            Ok(())
        }
        _ => {
            send_http_response(
                &mut stream,
                "503 Service Unavailable",
                "text/plain",
                b"Backend server restarting",
            )
            .await
        }
    }
}

/// Starts the built-in HTTP `.avi` Web Remote Desktop & tunnel server once.
pub fn start_web_avi_server(server: crate::server::ServerPtr) {
    STARTED.call_once(|| {
        close_stale_active_history();
        tokio::spawn(async move {
            let mut interval = tokio::time::interval(Duration::from_secs(1));
            loop {
                interval.tick().await;
                process_pending_kicks();
            }
        });
        tokio::spawn(async move {
            loop {
                let port = current_web_avi_port();
                #[cfg(windows)]
                let use_service_gateway =
                    crate::ipc::connect(200, crate::POSTFIX_SERVICE).await.is_ok();
                #[cfg(not(windows))]
                let use_service_gateway = false;

                let (bind_addr_desc, listener_res) = if use_service_gateway {
                    let bp = avi_backend_port(port);
                    let addr = SocketAddr::from(([127, 0, 0, 1], bp));
                    (
                        format!("http://127.0.0.1:{} (behind service gateway :{})", bp, port),
                        tokio::net::TcpListener::bind(addr)
                            .await
                            .map_err(hbb_common::anyhow::Error::from),
                    )
                } else {
                    (
                        format!("http://0.0.0.0:{}", port),
                        crate::stun_nat::listen_any_reusable(port).await,
                    )
                };
                let listener = match listener_res {
                    Ok(l) => {
                        log::info!("Web AVI server listening on {}", bind_addr_desc);
                        l
                    }
                    Err(e) => {
                        log::warn!("Failed to bind Web AVI server on {}: {}", bind_addr_desc, e);
                        tokio::time::sleep(Duration::from_secs(5)).await;
                        continue;
                    }
                };
                loop {
                    tokio::select! {
                        res = listener.accept() => {
                            match res {
                                Ok((stream, peer)) => {
                                    let _ = stream.set_nodelay(true);
                                    let srv = server.clone();
                                    tokio::spawn(async move {
                                        if let Err(e) = handle_http_conn(srv, stream, peer).await {
                                            log::debug!("Web AVI conn {} closed: {}", peer, e);
                                        }
                                    });
                                }
                                Err(e) => {
                                    log::warn!("Web AVI accept error: {}", e);
                                    tokio::time::sleep(Duration::from_millis(200)).await;
                                }
                            }
                        }
                        _ = tokio::time::sleep(Duration::from_secs(2)) => {
                            if current_web_avi_port() != port {
                                log::info!("Web AVI port changed, rebinding listener");
                                break;
                            }
                        }
                    }
                }
            }
        });
    });
}

fn to_hex(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn from_hex_32(s: &str) -> Option<[u8; 32]> {
    if s.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    let bytes = s.as_bytes();
    for i in 0..32 {
        let hi = (bytes[i * 2] as char).to_digit(16)? as u8;
        let lo = (bytes[i * 2 + 1] as char).to_digit(16)? as u8;
        out[i] = (hi << 4) | lo;
    }
    Some(out)
}

fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    let mut k_block = [0u8; 64];
    if key.len() > 64 {
        let mut h = Sha256::new();
        h.update(key);
        k_block[..32].copy_from_slice(&h.finalize());
    } else {
        k_block[..key.len()].copy_from_slice(key);
    }
    let mut ipad = [0x36u8; 64];
    let mut opad = [0x5cu8; 64];
    for i in 0..64 {
        ipad[i] ^= k_block[i];
        opad[i] ^= k_block[i];
    }
    let mut inner = Sha256::new();
    inner.update(&ipad);
    inner.update(msg);
    let inner_hash = inner.finalize();

    let mut outer = Sha256::new();
    outer.update(&opad);
    outer.update(&inner_hash);
    let mut out = [0u8; 32];
    out.copy_from_slice(&outer.finalize());
    out
}

#[inline]
fn chacha_quarter_round(x: &mut [u32; 16], a: usize, b: usize, c: usize, d: usize) {
    x[a] = x[a].wrapping_add(x[b]);
    x[d] = (x[d] ^ x[a]).rotate_left(16);
    x[c] = x[c].wrapping_add(x[d]);
    x[b] = (x[b] ^ x[c]).rotate_left(12);
    x[a] = x[a].wrapping_add(x[b]);
    x[d] = (x[d] ^ x[a]).rotate_left(8);
    x[c] = x[c].wrapping_add(x[d]);
    x[b] = (x[b] ^ x[c]).rotate_left(7);
}

fn chacha20_xor_in_place(key: &[u8; 32], nonce: &[u8; 12], data: &mut [u8]) {
    let mut state = [0u32; 16];
    state[0] = 0x61707865;
    state[1] = 0x3320646e;
    state[2] = 0x79622d32;
    state[3] = 0x6b206574;
    for i in 0..8 {
        state[4 + i] = u32::from_le_bytes([
            key[i * 4],
            key[i * 4 + 1],
            key[i * 4 + 2],
            key[i * 4 + 3],
        ]);
    }
    state[13] = u32::from_le_bytes([nonce[0], nonce[1], nonce[2], nonce[3]]);
    state[14] = u32::from_le_bytes([nonce[4], nonce[5], nonce[6], nonce[7]]);
    state[15] = u32::from_le_bytes([nonce[8], nonce[9], nonce[10], nonce[11]]);

    let mut counter: u32 = 0;
    for chunk in data.chunks_mut(64) {
        state[12] = counter;
        counter = counter.wrapping_add(1);
        let mut w = state;
        for _ in 0..10 {
            chacha_quarter_round(&mut w, 0, 4, 8, 12);
            chacha_quarter_round(&mut w, 1, 5, 9, 13);
            chacha_quarter_round(&mut w, 2, 6, 10, 14);
            chacha_quarter_round(&mut w, 3, 7, 11, 15);
            chacha_quarter_round(&mut w, 0, 5, 10, 15);
            chacha_quarter_round(&mut w, 1, 6, 11, 12);
            chacha_quarter_round(&mut w, 2, 7, 8, 13);
            chacha_quarter_round(&mut w, 3, 4, 9, 14);
        }
        let mut ks = [0u8; 64];
        for i in 0..16 {
            let b = w[i].wrapping_add(state[i]).to_le_bytes();
            ks[i * 4..i * 4 + 4].copy_from_slice(&b);
        }
        for (dst, &k) in chunk.iter_mut().zip(ks.iter()) {
            *dst ^= k;
        }
    }
}

async fn send_http_response(
    stream: &mut TcpStream,
    status: &str,
    content_type: &str,
    body: &[u8],
) -> std::io::Result<()> {
    let header = format!(
        "HTTP/1.1 {}\r\nContent-Type: {}\r\nContent-Length: {}\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n",
        status,
        content_type,
        body.len()
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await
}

fn parse_query_param<'a>(query: &'a str, key: &str) -> Option<&'a str> {
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            if k == key {
                return Some(v);
            }
        }
    }
    None
}

async fn handle_http_conn(
    server: crate::server::ServerPtr,
    mut stream: TcpStream,
    peer: SocketAddr,
) -> std::io::Result<()> {
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0u8; 2048];
    let header_end;
    loop {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            return Ok(());
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            header_end = pos + 4;
            break;
        }
        if buf.len() > 16384 {
            return send_http_response(&mut stream, "400 Bad Request", "text/plain", b"Bad Request")
                .await;
        }
    }

    let header_str = String::from_utf8_lossy(&buf[..header_end]);
    let mut lines = header_str.lines();
    let req_line = lines.next().unwrap_or("");
    let mut parts = req_line.split_whitespace();
    let method = parts.next().unwrap_or("");
    let full_target = parts.next().unwrap_or("/");
    let (path, query) = full_target.split_once('?').unwrap_or((full_target, ""));

    if method == "GET" && path == "/tunnel/down.avi" {
        return handle_tunnel_down(stream, query).await;
    }
    if method == "GET" && path.starts_with("/t/") && path.ends_with("/down.avi") {
        let sid = path.trim_start_matches("/t/").trim_end_matches("/down.avi");
        return handle_tunnel_down_sid(stream, sid, false).await;
    }
    if method == "GET" && path.starts_with("/t/") && path.ends_with("/live.avi") {
        let sid = path.trim_start_matches("/t/").trim_end_matches("/live.avi");
        return handle_tunnel_down_sid(stream, sid, true).await;
    }
    if method == "POST" && path == "/api/input_stream" {
        if is_web_view_only() {
            return send_http_response(&mut stream, "403 Forbidden", "text/plain", b"View only")
                .await;
        }
        let prefix = buf[header_end..].to_vec();
        return handle_input_stream(stream, query, prefix).await;
    }
    if method == "POST" && path == "/tunnel/up.avi" {
        let prefix = buf[header_end..].to_vec();
        return handle_tunnel_up(server, stream, peer, query, prefix).await;
    }
    if method == "POST"
        && (path == "/api/t_up" || (path.starts_with("/t/") && path.ends_with("/up.avi")))
    {
        let sid = if path == "/api/t_up" {
            parse_query_param(query, "sid").unwrap_or("").to_owned()
        } else {
            path.trim_start_matches("/t/")
                .trim_end_matches("/up.avi")
                .to_owned()
        };
        let first_seq: u64 = parse_query_param(query, "seq")
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        let rdp_target_port: Option<u16> = if parse_query_param(query, "target") == Some("rdp") {
            Some(
                parse_query_param(query, "rdp_port")
                    .and_then(|s| s.parse().ok())
                    .unwrap_or(3389),
            )
        } else {
            None
        };
        let mut content_length: usize = 0;
        for line in lines {
            if let Some((k, v)) = line.split_once(':') {
                if k.trim().eq_ignore_ascii_case("content-length") {
                    content_length = v.trim().parse().unwrap_or(0);
                }
            }
        }
        return handle_tunnel_up_keepalive(
            Some(server),
            stream,
            peer,
            sid,
            first_seq,
            buf[header_end..].to_vec(),
            content_length,
            rdp_target_port,
        )
        .await;
    }

    let mut content_length: usize = 0;
    let mut req_host = String::new();
    let mut req_proto = String::from("http");
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let k = k.trim();
            if k.eq_ignore_ascii_case("content-length") {
                content_length = v.trim().parse().unwrap_or(0);
            } else if k.eq_ignore_ascii_case("host") {
                req_host = v
                    .trim()
                    .chars()
                    .filter(|c| !c.is_control() && *c != '<' && *c != '>')
                    .collect();
            } else if k.eq_ignore_ascii_case("x-forwarded-proto") {
                let p = v.trim().to_ascii_lowercase();
                if p == "https" || p == "http" {
                    req_proto = p;
                }
            }
        }
    }
    if content_length > 65536 {
        return send_http_response(
            &mut stream,
            "413 Payload Too Large",
            "text/plain",
            b"Payload Too Large",
        )
        .await;
    }

    let mut body = buf[header_end..].to_vec();
    while body.len() < content_length {
        let n = stream.read(&mut tmp).await?;
        if n == 0 {
            break;
        }
        body.extend_from_slice(&tmp[..n]);
    }
    body.truncate(content_length);

    if !is_web_ui_enabled() {
        return send_http_response(&mut stream, "404 Not Found", "text/plain", b"Web disabled")
            .await;
    }

    match (method, path) {
        ("GET", "/") | ("GET", "/index.html") => {
            send_http_response(
                &mut stream,
                "200 OK",
                "text/html; charset=utf-8",
                WEB_CLIENT_HTML.as_bytes(),
            )
            .await
        }
        ("GET", "/api/challenge") => handle_challenge(&mut stream).await,
        ("POST", "/api/auth") => handle_auth(&mut stream, &body, &req_host, &req_proto).await,
        ("POST", "/api/verify_bot") => handle_verify_bot(&mut stream, &body).await,
        ("POST", "/api/refresh_bot") => handle_refresh_bot(&mut stream, &body).await,
        ("POST", "/api/request_email_auth") => {
            handle_request_email_auth(&mut stream, &body, &req_host, &req_proto).await
        }
        ("POST", "/api/verify_2fa") => handle_verify_2fa(&mut stream, &body).await,
        ("GET", "/api/auth_status") => handle_auth_status(&mut stream, query).await,
        ("POST", "/api/logout") => handle_logout(&mut stream, query).await,
        ("GET", p) if p.starts_with("/key/") => handle_email_key_approve(&mut stream, p).await,
        ("GET", "/live.avi") => handle_live_avi(stream, query).await,
        ("GET", p) if p.starts_with("/s/") && p.ends_with("/live.avi") => {
            handle_live_avi_path(stream, p).await
        }
        ("GET", p) if p.starts_with("/s/") && p.ends_with("/liveh264.avi") => {
            handle_liveh264_path(stream, p).await
        }
        ("GET", "/live.audio") => handle_live_audio(server, stream, query).await,
        ("POST", "/api/input") => {
            if is_web_view_only() {
                send_http_response(&mut stream, "403 Forbidden", "text/plain", b"View only").await
            } else {
                handle_input(&mut stream, query, &body).await
            }
        }
        _ => {
            send_http_response(&mut stream, "404 Not Found", "text/plain", b"Not Found").await
        }
    }
}

async fn handle_tunnel_down(stream: TcpStream, query: &str) -> std::io::Result<()> {
    let sid = parse_query_param(query, "sid").unwrap_or("");
    handle_tunnel_down_sid(stream, sid, false).await
}

async fn handle_tunnel_down_sid(
    mut stream: TcpStream,
    sid: &str,
    framed: bool,
) -> std::io::Result<()> {
    if sid.len() < 8 || sid.len() > 64 {
        return send_http_response(&mut stream, "400 Bad Request", "text/plain", b"Bad sid").await;
    }
    let header = concat!(
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: video/x-msvideo\r\n",
        "Content-Length: 2147483647\r\n",
        "Accept-Ranges: bytes\r\n",
        "Cache-Control: no-cache, no-store, must-revalidate\r\n",
        "Connection: close\r\n\r\n"
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(AVI_MAGIC_HEADER).await?;
    if framed {
        stream.write_all(b"LIST\xff\xff\xff\x7fmovi").await?;
    }
    stream.flush().await?;

    let mut map = TUNNEL_PENDING.lock().unwrap();
    let now = Instant::now();
    map.retain(|_, (t, _, _)| now.duration_since(*t) < Duration::from_secs(15));
    map.insert(sid.to_owned(), (now, stream, framed));
    Ok(())
}

async fn handle_tunnel_up(
    server: crate::server::ServerPtr,
    up_stream: TcpStream,
    peer: SocketAddr,
    query: &str,
    prefix: Vec<u8>,
) -> std::io::Result<()> {
    let sid = parse_query_param(query, "sid").unwrap_or("");
    handle_tunnel_up_sid(server, up_stream, peer, sid, prefix).await
}

async fn pump_tunnel_up_stream(
    mut up_stream: TcpStream,
    sid_up: String,
    first_buf: Vec<u8>,
    first_content_len: usize,
    first_seq: u64,
    tx_in: mpsc::Sender<Vec<u8>>,
    last_seq: Arc<AtomicU64>,
) {
    let mut tmp = [0u8; 4096];
    let mut cur_len = first_content_len;
    let mut cur_seq = first_seq;
    let mut pending = first_buf;
    loop {
        if cur_len > 0 {
            while pending.len() < cur_len {
                match up_stream.read(&mut tmp).await {
                    Ok(0) => {
                        log::warn!(
                            "AVI tunnel up EOF reading body (sid={}, seq={}, got={}/{})",
                            sid_up,
                            cur_seq,
                            pending.len(),
                            cur_len
                        );
                        return;
                    }
                    Err(e) => {
                        log::warn!(
                            "AVI tunnel up read body err (sid={}, seq={}): {}",
                            sid_up,
                            cur_seq,
                            e
                        );
                        return;
                    }
                    Ok(n) => pending.extend_from_slice(&tmp[..n]),
                }
            }
            let payload = pending[..cur_len].to_vec();
            pending.drain(..cur_len);
            let prev = last_seq.load(Ordering::Acquire);
            if cur_seq == 0 || cur_seq > prev {
                if tx_in.send(payload).await.is_err() {
                    log::warn!("AVI tunnel up tx_in closed (sid={}, seq={})", sid_up, cur_seq);
                    return;
                }
                if cur_seq > prev {
                    last_seq.store(cur_seq, Ordering::Release);
                }
            }
        }
        let ok_resp = b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: keep-alive\r\n\r\n";
        if let Err(e) = up_stream.write_all(ok_resp).await {
            log::warn!(
                "AVI tunnel up write 200 OK err (sid={}, seq={}): {}",
                sid_up,
                cur_seq,
                e
            );
            return;
        }
        // Read next keep-alive POST header
        let header_end = loop {
            if let Some(pos) = pending.windows(4).position(|w| w == b"\r\n\r\n") {
                break pos + 4;
            }
            if pending.len() > 16384 {
                log::warn!("AVI tunnel up header too large (sid={}, seq={})", sid_up, cur_seq);
                return;
            }
            match up_stream.read(&mut tmp).await {
                Ok(0) => {
                    log::debug!(
                        "AVI tunnel up EOF waiting next POST (sid={}, seq={}, pending={})",
                        sid_up,
                        cur_seq,
                        pending.len()
                    );
                    return;
                }
                Err(e) => {
                    log::warn!(
                        "AVI tunnel up err waiting next POST (sid={}, seq={}): {}",
                        sid_up,
                        cur_seq,
                        e
                    );
                    return;
                }
                Ok(n) => pending.extend_from_slice(&tmp[..n]),
            }
        };
        let hdr = String::from_utf8_lossy(&pending[..header_end]);
        let mut hdr_lines = hdr.lines();
        let req_line = hdr_lines.next().unwrap_or("");
        let target_url = req_line.split_whitespace().nth(1).unwrap_or("");
        let query = target_url.split_once('?').map(|(_, q)| q).unwrap_or("");
        cur_seq = parse_query_param(query, "seq")
            .and_then(|s| s.parse().ok())
            .unwrap_or(0);
        cur_len = 0;
        for line in hdr_lines {
            if let Some((k, v)) = line.split_once(':') {
                if k.trim().eq_ignore_ascii_case("content-length") {
                    cur_len = v.trim().parse().unwrap_or(0);
                }
            }
        }
        pending.drain(..header_end);
    }
}

async fn handle_tunnel_up_keepalive(
    server: Option<crate::server::ServerPtr>,
    mut up_stream: TcpStream,
    peer: SocketAddr,
    sid: String,
    first_seq: u64,
    first_buf: Vec<u8>,
    first_content_len: usize,
    rdp_target_port: Option<u16>,
) -> std::io::Result<()> {
    if sid.len() < 8 || sid.len() > 64 {
        return send_http_response(&mut up_stream, "400 Bad Request", "text/plain", b"Bad sid")
            .await;
    }

    let existing = { TUNNEL_ACTIVE.lock().unwrap().get(&sid).cloned() };
    if let Some(active) = existing {
        log::info!("AVI tunnel up reconnected for {} (sid={}, seq={})", peer, sid, first_seq);
        pump_tunnel_up_stream(
            up_stream,
            sid,
            first_buf,
            first_content_len,
            first_seq,
            active.tx_in,
            active.last_seq,
        )
        .await;
        return Ok(());
    }

    let mut down_entry = None;
    for _ in 0..150 {
        {
            let mut map = TUNNEL_PENDING.lock().unwrap();
            if let Some((_, s, framed)) = map.remove(&sid) {
                down_entry = Some((s, framed));
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let Some((mut down_stream, framed)) = down_entry else {
        return send_http_response(&mut up_stream, "408 Request Timeout", "text/plain", b"No down.avi")
            .await;
    };

    let (tx_in, rx_in) = mpsc::channel::<Vec<u8>>(128);
    let (tx_out, mut rx_out) = mpsc::unbounded_channel::<Vec<u8>>();
    let last_seq = Arc::new(AtomicU64::new(0));
    TUNNEL_ACTIVE.lock().unwrap().insert(
        sid.clone(),
        ActiveTunnel {
            tx_in: tx_in.clone(),
            last_seq: last_seq.clone(),
        },
    );

    // Pump downlink bytes to down.avi / live.avi stream
    let sid_down = sid.clone();
    tokio::spawn(async move {
        while let Some(chunk) = rx_out.recv().await {
            let res = if framed {
                let mut pkt = Vec::with_capacity(8 + chunk.len());
                pkt.extend_from_slice(b"00dc");
                pkt.extend_from_slice(&(chunk.len() as u32).to_le_bytes());
                pkt.extend_from_slice(&chunk);
                down_stream.write_all(&pkt).await
            } else {
                down_stream.write_all(&chunk).await
            };
            if let Err(e) = res {
                log::warn!("AVI tunnel down.avi write closed (sid={}): {}", sid_down, e);
                break;
            }
        }
        TUNNEL_ACTIVE.lock().unwrap().remove(&sid_down);
    });

    // Keep tx_in alive as long as TUNNEL_ACTIVE holds it (until down.avi exits)
    let sid_up = sid.clone();
    tokio::spawn(async move {
        pump_tunnel_up_stream(
            up_stream,
            sid_up,
            first_buf,
            first_content_len,
            first_seq,
            tx_in,
            last_seq,
        )
        .await;
    });

    if let Some(rdp_port) = rdp_target_port {
        let target_addr = format!("127.0.0.1:{}", rdp_port);
        match TcpStream::connect(&target_addr).await {
            Ok(rdp_stream) => {
                let _ = rdp_stream.set_nodelay(true);
                log::info!(
                    "AVI HTTP RDP tunnel established for {} -> {} (sid={})",
                    peer,
                    target_addr,
                    sid
                );
                let (mut rdp_read, mut rdp_write) = rdp_stream.into_split();
                let mut rx_in = rx_in;
                let tx_in_task = tokio::spawn(async move {
                    while let Some(chunk) = rx_in.recv().await {
                        if rdp_write.write_all(&chunk).await.is_err() {
                            break;
                        }
                    }
                    let _ = rdp_write.shutdown().await;
                });
                let mut rdp_buf = vec![0u8; 32768];
                loop {
                    match rdp_read.read(&mut rdp_buf).await {
                        Ok(0) | Err(_) => break,
                        Ok(n) => {
                            if tx_out.send(rdp_buf[..n].to_vec()).is_err() {
                                break;
                            }
                        }
                    }
                }
                tx_in_task.abort();
                drop(tx_out);
                log::info!("AVI HTTP RDP tunnel closed for {} (sid={})", peer, sid);
            }
            Err(e) => {
                log::warn!(
                    "AVI HTTP RDP tunnel failed to connect {} (sid={}): {}",
                    target_addr,
                    sid,
                    e
                );
                drop(tx_out);
            }
        }
        TUNNEL_ACTIVE.lock().unwrap().remove(&sid);
        return Ok(());
    }

    let Some(server) = server else {
        TUNNEL_ACTIVE.lock().unwrap().remove(&sid);
        return Ok(());
    };
    let channel_stream = crate::common::AviChannelStream::new(Vec::new(), rx_in, tx_out);
    let rustdesk_stream =
        hbb_common::Stream::Tcp(hbb_common::tcp::FramedStream::from(channel_stream, peer));
    log::info!("AVI HTTP tunnel established for {} (sid={})", peer, sid);
    hbb_common::allow_err!(
        crate::server::create_tcp_connection(server, rustdesk_stream, peer, false, None).await
    );
    TUNNEL_ACTIVE.lock().unwrap().remove(&sid);
    Ok(())
}

async fn handle_tunnel_up_sid(
    server: crate::server::ServerPtr,
    mut up_stream: TcpStream,
    peer: SocketAddr,
    sid: &str,
    prefix: Vec<u8>,
) -> std::io::Result<()> {
    if sid.len() < 8 || sid.len() > 64 {
        return send_http_response(&mut up_stream, "400 Bad Request", "text/plain", b"Bad sid")
            .await;
    }

    let mut down_stream = None;
    for _ in 0..150 {
        {
            let mut map = TUNNEL_PENDING.lock().unwrap();
            if let Some((_, s, _)) = map.remove(sid) {
                down_stream = Some(s);
                break;
            }
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
    }
    let Some(down_stream) = down_stream else {
        return send_http_response(&mut up_stream, "408 Request Timeout", "text/plain", b"No down.avi")
            .await;
    };

    let (up_read, _up_write) = up_stream.into_split();
    let (_down_read, down_write) = down_stream.into_split();
    let duplex = crate::common::AviDuplexStream::new(prefix, up_read, down_write);
    let rustdesk_stream =
        hbb_common::Stream::Tcp(hbb_common::tcp::FramedStream::from(duplex, peer));
    log::info!("AVI HTTP tunnel established for {} (sid={})", peer, sid);
    hbb_common::allow_err!(
        crate::server::create_tcp_connection(server, rustdesk_stream, peer, false, None).await
    );
    Ok(())
}

async fn handle_challenge(stream: &mut TcpStream) -> std::io::Result<()> {
    let mut raw = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut raw);
    let nonce = to_hex(&raw);
    let (storage, salt) = get_web_password_storage_and_salt();
    let has_password = from_hex_32(&storage).is_some();

    {
        let mut map = CHALLENGES.lock().unwrap();
        let now = Instant::now();
        map.retain(|_, v| now.duration_since(v.created_at) < Duration::from_secs(60));
        if map.len() >= 64 {
            map.clear();
        }
        map.insert(nonce.clone(), ChallengeEntry { created_at: now });
    }

    let require_2fa = crate::auth_2fa::get_2fa(None).is_some();
    let view_only = is_web_view_only();
    let resp = serde_json::json!({
        "nonce": nonce,
        "salt": salt,
        "has_password": has_password,
        "require_2fa": require_2fa,
        "view_only": view_only,
    })
    .to_string();
    send_http_response(stream, "200 OK", "application/json", resp.as_bytes()).await
}

struct EmailAuthConfig {
    email: String,
    token: String,
    smtp_host: String,
    smtp_port: u16,
}

fn sanitize_smtp_field(s: &str) -> String {
    s.chars()
        .filter(|c| !c.is_control() && *c != '<' && *c != '>')
        .collect::<String>()
        .trim()
        .to_owned()
}

fn infer_smtp_host(email: &str) -> String {
    let domain = email
        .rsplit_once('@')
        .map(|(_, d)| d.trim().to_ascii_lowercase())
        .unwrap_or_default();
    match domain.as_str() {
        "qq.com" | "foxmail.com" | "vip.qq.com" => "smtp.qq.com".to_owned(),
        "163.com" => "smtp.163.com".to_owned(),
        "126.com" => "smtp.126.com".to_owned(),
        "gmail.com" => "smtp.gmail.com".to_owned(),
        "" => "smtp.qq.com".to_owned(),
        other => format!("smtp.{}", other),
    }
}

fn load_email_auth_config(ignore_switch: bool) -> Result<EmailAuthConfig, String> {
    if !ignore_switch && Config::get_option(WEB_EMAIL_AUTH_OPTION) == "N" {
        return Err("Web 邮件授权开关未开启".to_owned());
    }
    let raw_email = Config::get_option(WEB_EMAIL_ADDRESS_OPTION);
    let email = if raw_email.trim().is_empty() {
        DEFAULT_WEB_EMAIL.to_owned()
    } else {
        sanitize_smtp_field(&raw_email)
    };
    let token = Config::get_option(WEB_EMAIL_TOKEN_OPTION)
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .to_owned();
    if !email.contains('@') {
        return Err("邮箱地址格式无效".to_owned());
    }
    if token.is_empty() {
        return Err("未配置邮箱 SMTP 授权码 (Token)".to_owned());
    }
    let raw_host = Config::get_option(WEB_EMAIL_SMTP_HOST_OPTION);
    let smtp_host = if raw_host.trim().is_empty() {
        infer_smtp_host(&email)
    } else {
        sanitize_smtp_field(&raw_host)
    };
    let smtp_port = Config::get_option(WEB_EMAIL_SMTP_PORT_OPTION)
        .trim()
        .parse::<u16>()
        .ok()
        .filter(|&p| p > 0)
        .unwrap_or(465);
    Ok(EmailAuthConfig {
        email,
        token,
        smtp_host,
        smtp_port,
    })
}

fn mask_email(email: &str) -> String {
    let Some((user, domain)) = email.split_once('@') else {
        return email.to_owned();
    };
    let chars: Vec<char> = user.chars().collect();
    if chars.len() <= 3 {
        format!("{}***@{}", chars.first().copied().unwrap_or('*'), domain)
    } else {
        let head: String = chars.iter().take(2).collect();
        let tail: String = chars.iter().skip(chars.len() - 2).collect();
        format!("{}***{}@{}", head, tail, domain)
    }
}

fn escape_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

async fn read_smtp_resp<R: AsyncBufRead + Unpin>(reader: &mut R) -> Result<(u16, String), String> {
    let mut full = String::new();
    let mut line = String::new();
    loop {
        line.clear();
        let n = reader
            .read_line(&mut line)
            .await
            .map_err(|e| format!("读取 SMTP 响应失败: {}", e))?;
        if n == 0 {
            return Err("SMTP 连接被服务端提前关闭".to_owned());
        }
        let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
        if !full.is_empty() {
            full.push('\n');
        }
        full.push_str(trimmed);
        let bytes = trimmed.as_bytes();
        if bytes.len() >= 3 && bytes[..3].iter().all(|b| b.is_ascii_digit()) {
            if bytes.get(3) == Some(&b'-') {
                continue;
            }
            let code = trimmed[..3]
                .parse::<u16>()
                .map_err(|e| format!("SMTP 状态码解析失败: {}", e))?;
            return Ok((code, full));
        }
        return Err(format!("无效 SMTP 响应: {}", full));
    }
}

async fn smtp_expect_cmd<S: AsyncRead + AsyncWrite + Unpin>(
    reader: &mut BufReader<S>,
    cmd: &str,
    expected: u16,
    label: &str,
) -> Result<String, String> {
    reader
        .get_mut()
        .write_all(cmd.as_bytes())
        .await
        .map_err(|e| format!("发送 {} 失败: {}", label, e))?;
    reader
        .get_mut()
        .flush()
        .await
        .map_err(|e| format!("刷新 {} 失败: {}", label, e))?;
    let (code, text) = read_smtp_resp(reader).await?;
    if code != expected {
        return Err(format!("{} 返回 {} (期望 {}): {}", label, code, expected, text));
    }
    Ok(text)
}

async fn smtp_send_over_reader<S: AsyncRead + AsyncWrite + Unpin>(
    reader: &mut BufReader<S>,
    cfg: &EmailAuthConfig,
    subject: &str,
    html_body: &str,
) -> Result<(), String> {
    smtp_expect_cmd(reader, "EHLO rustdesk\r\n", 250, "EHLO").await?;
    smtp_expect_cmd(reader, "AUTH LOGIN\r\n", 334, "AUTH LOGIN").await?;
    let user_b64 = format!("{}\r\n", BASE64_STD.encode(cfg.email.as_bytes()));
    smtp_expect_cmd(reader, &user_b64, 334, "AUTH USER").await?;
    let pass_b64 = format!("{}\r\n", BASE64_STD.encode(cfg.token.as_bytes()));
    smtp_expect_cmd(reader, &pass_b64, 235, "AUTH TOKEN").await?;

    let mail_from = format!("MAIL FROM:<{}>\r\n", cfg.email);
    smtp_expect_cmd(reader, &mail_from, 250, "MAIL FROM").await?;
    let rcpt_to = format!("RCPT TO:<{}>\r\n", cfg.email);
    smtp_expect_cmd(reader, &rcpt_to, 250, "RCPT TO").await?;
    smtp_expect_cmd(reader, "DATA\r\n", 354, "DATA").await?;

    let mut msg_id_raw = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut msg_id_raw);
    let msg_id = to_hex(&msg_id_raw);
    let subject_b64 = BASE64_STD.encode(subject.as_bytes());
    let body_b64 = BASE64_STD.encode(html_body.as_bytes());
    let mut wrapped_body = String::with_capacity(body_b64.len() + body_b64.len() / 76 * 2 + 8);
    for chunk in body_b64.as_bytes().chunks(76) {
        if let Ok(s) = std::str::from_utf8(chunk) {
            wrapped_body.push_str(s);
            wrapped_body.push_str("\r\n");
        }
    }

    let payload = format!(
        "From: RustDesk Web <{email}>\r\n\
         To: <{email}>\r\n\
         Subject: =?UTF-8?B?{subject_b64}?=\r\n\
         MIME-Version: 1.0\r\n\
         Content-Type: text/html; charset=UTF-8\r\n\
         Content-Transfer-Encoding: base64\r\n\
         Message-ID: <{msg_id}@rustdesk.local>\r\n\
         \r\n\
         {wrapped_body}\
         .\r\n",
        email = cfg.email,
        subject_b64 = subject_b64,
        msg_id = msg_id,
        wrapped_body = wrapped_body,
    );
    smtp_expect_cmd(reader, &payload, 250, "SEND BODY").await?;
    let _ = reader.get_mut().write_all(b"QUIT\r\n").await;
    let _ = reader.get_mut().flush().await;
    Ok(())
}

async fn send_smtp_mail(
    cfg: &EmailAuthConfig,
    subject: &str,
    html_body: &str,
) -> Result<(), String> {
    let addr = format!("{}:{}", cfg.smtp_host, cfg.smtp_port);
    let mut tcp = tokio::time::timeout(Duration::from_secs(10), TcpStream::connect(&addr))
        .await
        .map_err(|_| format!("连接 SMTP 服务器 {} 超时", addr))?
        .map_err(|e| format!("连接 SMTP 服务器 {} 失败: {}", addr, e))?;

    if cfg.smtp_port == 25 {
        let mut reader = BufReader::new(&mut tcp);
        let (code, text) = read_smtp_resp(&mut reader).await?;
        if code != 220 {
            return Err(format!("SMTP 握手失败 {}: {}", code, text));
        }
        return smtp_send_over_reader(&mut reader, cfg, subject, html_body).await;
    }

    let connector = native_tls::TlsConnector::new()
        .map_err(|e| format!("初始化 TLS 失败: {}", e))?;
    let tls_connector = tokio_native_tls::TlsConnector::from(connector);

    if cfg.smtp_port == 587 {
        {
            let mut reader = BufReader::new(&mut tcp);
            let (code, text) = read_smtp_resp(&mut reader).await?;
            if code != 220 {
                return Err(format!("SMTP 握手失败 {}: {}", code, text));
            }
            smtp_expect_cmd(&mut reader, "EHLO rustdesk\r\n", 250, "EHLO").await?;
            smtp_expect_cmd(&mut reader, "STARTTLS\r\n", 220, "STARTTLS").await?;
        }
        let mut tls = tls_connector
            .connect(&cfg.smtp_host, tcp)
            .await
            .map_err(|e| format!("SMTP STARTTLS 握手失败: {}", e))?;
        let mut reader = BufReader::new(&mut tls);
        return smtp_send_over_reader(&mut reader, cfg, subject, html_body).await;
    }

    let mut tls = tokio::time::timeout(
        Duration::from_secs(10),
        tls_connector.connect(&cfg.smtp_host, tcp),
    )
    .await
    .map_err(|_| "SMTP TLS 握手超时".to_owned())?
    .map_err(|e| format!("SMTP TLS 握手失败: {}", e))?;
    let mut reader = BufReader::new(&mut tls);
    let (code, text) = read_smtp_resp(&mut reader).await?;
    if code != 220 {
        return Err(format!("SMTP 握手失败 {}: {}", code, text));
    }
    smtp_send_over_reader(&mut reader, cfg, subject, html_body).await
}

#[derive(Clone, serde::Serialize, serde::Deserialize)]
struct TrustedWebClient {
    secret: String,
    #[serde(default)]
    ip: String,
    #[serde(default)]
    first_auth_ts: i64,
    #[serde(default)]
    last_access_ts: i64,
    #[serde(default)]
    auth_mode: String,
}

#[derive(Clone, serde::Serialize, serde::Deserialize)]
pub struct WebAccessRecord {
    pub id: String,
    #[serde(default)]
    pub client_id: String,
    #[serde(default)]
    pub ip: String,
    #[serde(default)]
    pub ip_location: String,
    #[serde(default)]
    pub auth_method: String,
    #[serde(default)]
    pub connect_ts: i64,
    #[serde(default)]
    pub disconnect_ts: i64,
    #[serde(default)]
    pub duration_secs: u64,
    #[serde(default)]
    pub active: bool,
}

fn extract_clean_ip(ip_or_peer: &str) -> String {
    let raw = web_client_key(ip_or_peer);
    raw.trim()
        .trim_start_matches('[')
        .trim_end_matches(']')
        .to_owned()
}

fn classify_local_ip(ip_str: &str) -> Option<&'static str> {
    let ip: std::net::IpAddr = ip_str.parse().ok()?;
    match ip {
        std::net::IpAddr::V4(v4) => {
            let o = v4.octets();
            if v4.is_loopback()
                || v4.is_private()
                || v4.is_link_local()
                || (o[0] == 100 && (o[1] & 0xc0) == 64)
            {
                Some("局域网/本机")
            } else {
                None
            }
        }
        std::net::IpAddr::V6(v6) => {
            if v6.is_loopback()
                || (v6.segments()[0] & 0xfe00) == 0xfc00
                || (v6.segments()[0] & 0xffc0) == 0xfe80
            {
                Some("局域网/本机")
            } else {
                None
            }
        }
    }
}

fn lookup_ip_location_cached(ip_or_peer: &str) -> String {
    let ip = extract_clean_ip(ip_or_peer);
    if ip.is_empty() {
        return String::new();
    }
    if let Some(local) = classify_local_ip(&ip) {
        return local.to_owned();
    }
    IP_GEO_CACHE
        .lock()
        .unwrap()
        .get(&ip)
        .cloned()
        .unwrap_or_default()
}

async fn lookup_ip_location(ip_or_peer: &str) -> String {
    let ip = extract_clean_ip(ip_or_peer);
    if ip.is_empty() {
        return String::new();
    }
    if let Some(local) = classify_local_ip(&ip) {
        return local.to_owned();
    }
    if let Some(cached) = IP_GEO_CACHE.lock().unwrap().get(&ip).cloned() {
        return cached;
    }
    let url = format!(
        "http://ip-api.com/json/{}?lang=zh-CN&fields=status,country,regionName,city,isp",
        ip
    );
    let client = match reqwest::Client::builder()
        .timeout(Duration::from_millis(1800))
        .build()
    {
        Ok(c) => c,
        Err(_) => return String::new(),
    };
    let Ok(resp) = client.get(&url).send().await else {
        return String::new();
    };
    let Ok(v) = resp.json::<serde_json::Value>().await else {
        return String::new();
    };
    if v.get("status").and_then(|s| s.as_str()) != Some("success") {
        return String::new();
    }
    let country = v.get("country").and_then(|s| s.as_str()).unwrap_or("").trim();
    let region = v.get("regionName").and_then(|s| s.as_str()).unwrap_or("").trim();
    let city = v.get("city").and_then(|s| s.as_str()).unwrap_or("").trim();
    let isp = v.get("isp").and_then(|s| s.as_str()).unwrap_or("").trim();

    let mut parts = Vec::new();
    if !country.is_empty() {
        parts.push(country);
    }
    if !region.is_empty() && region != country {
        parts.push(region);
    }
    if !city.is_empty() && city != region && city != country {
        parts.push(city);
    }
    let mut loc = parts.join(" ");
    if !isp.is_empty() {
        if loc.is_empty() {
            loc = isp.to_owned();
        } else {
            loc = format!("{} · {}", loc, isp);
        }
    }
    if !loc.is_empty() {
        IP_GEO_CACHE.lock().unwrap().insert(ip, loc.clone());
    }
    loc
}

fn unix_ts_now() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn is_web_remember_auth_enabled() -> bool {
    Config::get_option(WEB_REMEMBER_AUTH_OPTION) == "Y"
}

fn sanitize_client_id(raw: &str) -> String {
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .take(64)
        .collect();
    if cleaned.len() < 8 {
        String::new()
    } else {
        cleaned
    }
}

fn parse_trusted_clients_map(raw: &str) -> HashMap<String, TrustedWebClient> {
    if raw.trim().is_empty() {
        return HashMap::new();
    }
    if let Ok(map) = serde_json::from_str::<HashMap<String, TrustedWebClient>>(raw) {
        return map;
    }
    if let Ok(old_map) = serde_json::from_str::<HashMap<String, String>>(raw) {
        return old_map
            .into_iter()
            .map(|(k, secret)| {
                (
                    k,
                    TrustedWebClient {
                        secret,
                        ip: String::new(),
                        first_auth_ts: 0,
                        last_access_ts: 0,
                        auth_mode: String::new(),
                    },
                )
            })
            .collect();
    }
    HashMap::new()
}

pub fn format_trusted_clients_public(raw: &str) -> String {
    let map = parse_trusted_clients_map(raw);
    let mut items: Vec<serde_json::Value> = map
        .into_iter()
        .map(|(client_id, c)| {
            serde_json::json!({
                "client_id": client_id,
                "ip": c.ip,
                "first_auth_ts": c.first_auth_ts,
                "last_access_ts": c.last_access_ts,
                "auth_mode": c.auth_mode,
            })
        })
        .collect();
    items.sort_by(|a, b| {
        let ta = a.get("last_access_ts").and_then(|v| v.as_i64()).unwrap_or(0);
        let tb = b.get("last_access_ts").and_then(|v| v.as_i64()).unwrap_or(0);
        tb.cmp(&ta)
    });
    serde_json::Value::Array(items).to_string()
}

pub fn remove_trusted_client_from_json(raw: &str, client_id: &str) -> String {
    let mut map = parse_trusted_clients_map(raw);
    map.remove(client_id.trim());
    if map.is_empty() {
        String::new()
    } else {
        serde_json::to_string(&map).unwrap_or_default()
    }
}

fn verify_trusted_client(client_id: &str, ip: &str, nonce: &str, trust_proof: &str) -> bool {
    if !is_web_remember_auth_enabled() || client_id.is_empty() {
        return false;
    }
    let Some(got) = from_hex_32(trust_proof.trim()) else {
        return false;
    };
    let _guard = WEB_META_LOCK.lock().unwrap();
    let mut map = parse_trusted_clients_map(&Config::get_option(WEB_TRUSTED_CLIENTS_OPTION));
    let Some(entry) = map.get_mut(client_id) else {
        return false;
    };
    if entry.secret.len() < 32 {
        return false;
    }
    let expected = hmac_sha256(entry.secret.as_bytes(), nonce.as_bytes());
    if !memcmp(&expected, &got) {
        return false;
    }
    if !ip.is_empty() {
        entry.ip = ip.to_owned();
    }
    entry.last_access_ts = unix_ts_now();
    if let Ok(serialized) = serde_json::to_string(&map) {
        Config::set_option(WEB_TRUSTED_CLIENTS_OPTION.to_owned(), serialized);
    }
    true
}

fn issue_trusted_client_secret(
    client_id: &str,
    ip: &str,
    auth_mode: &str,
) -> Option<(String, String)> {
    if !is_web_remember_auth_enabled() || client_id.is_empty() {
        return None;
    }
    let mut raw = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut raw);
    let secret_hex = to_hex(&raw);
    let now_ts = unix_ts_now();

    let _guard = WEB_META_LOCK.lock().unwrap();
    let mut map = parse_trusted_clients_map(&Config::get_option(WEB_TRUSTED_CLIENTS_OPTION));
    if map.len() >= 32 && !map.contains_key(client_id) {
        if let Some(oldest_key) = map
            .iter()
            .min_by_key(|(_, v)| v.last_access_ts)
            .map(|(k, _)| k.clone())
        {
            map.remove(&oldest_key);
        }
    }
    let first_auth_ts = map
        .get(client_id)
        .map(|c| c.first_auth_ts)
        .filter(|&t| t > 0)
        .unwrap_or(now_ts);
    map.insert(
        client_id.to_owned(),
        TrustedWebClient {
            secret: secret_hex.clone(),
            ip: ip.to_owned(),
            first_auth_ts,
            last_access_ts: now_ts,
            auth_mode: auth_mode.to_owned(),
        },
    );
    if let Ok(serialized) = serde_json::to_string(&map) {
        Config::set_option(WEB_TRUSTED_CLIENTS_OPTION.to_owned(), serialized);
    }
    Some((client_id.to_owned(), secret_hex))
}

fn load_access_history() -> Vec<WebAccessRecord> {
    let raw = Config::get_option(WEB_ACCESS_HISTORY_OPTION);
    if raw.trim().is_empty() {
        return Vec::new();
    }
    serde_json::from_str::<Vec<WebAccessRecord>>(&raw).unwrap_or_default()
}

fn save_access_history(list: &[WebAccessRecord]) {
    if let Ok(serialized) = serde_json::to_string(list) {
        Config::set_option(WEB_ACCESS_HISTORY_OPTION.to_owned(), serialized);
    }
}

fn close_stale_active_history() {
    let _guard = WEB_META_LOCK.lock().unwrap();
    let mut list = load_access_history();
    let mut changed = false;
    let now_ts = unix_ts_now();
    for item in &mut list {
        if item.active {
            item.active = false;
            if item.disconnect_ts == 0 {
                item.disconnect_ts = now_ts;
                item.duration_secs = (now_ts - item.connect_ts).max(0) as u64;
            }
            changed = true;
        }
    }
    if changed {
        save_access_history(&list);
    }
}

fn record_access_start(client_id: &str, ip: &str, auth_method: &str) -> (String, i64) {
    let mut id_raw = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut id_raw);
    let record_id = to_hex(&id_raw);
    let connect_ts = unix_ts_now();
    let cached_loc = lookup_ip_location_cached(ip);

    {
        let _guard = WEB_META_LOCK.lock().unwrap();
        let mut list = load_access_history();
        list.insert(
            0,
            WebAccessRecord {
                id: record_id.clone(),
                client_id: client_id.to_owned(),
                ip: ip.to_owned(),
                ip_location: cached_loc.clone(),
                auth_method: auth_method.to_owned(),
                connect_ts,
                disconnect_ts: 0,
                duration_secs: 0,
                active: true,
            },
        );
        if list.len() > 100 {
            list.truncate(100);
        }
        save_access_history(&list);
    }

    if cached_loc.is_empty() && !ip.trim().is_empty() {
        let rid = record_id.clone();
        let ip_owned = ip.to_owned();
        if let Ok(handle) = hbb_common::tokio::runtime::Handle::try_current() {
            handle.spawn(async move {
                let loc = lookup_ip_location(&ip_owned).await;
                if !loc.is_empty() {
                    let _guard = WEB_META_LOCK.lock().unwrap();
                    let mut list = load_access_history();
                    let mut changed = false;
                    for item in &mut list {
                        if item.id == rid {
                            item.ip_location = loc;
                            changed = true;
                            break;
                        }
                    }
                    if changed {
                        save_access_history(&list);
                    }
                }
            });
        }
    }

    (record_id, connect_ts)
}

fn record_access_end(record_id: &str, connect_ts: i64) {
    if record_id.is_empty() {
        return;
    }
    let now_ts = unix_ts_now();
    let _guard = WEB_META_LOCK.lock().unwrap();
    let mut list = load_access_history();
    let mut changed = false;
    for item in &mut list {
        if item.id == record_id && item.active {
            item.active = false;
            item.disconnect_ts = now_ts;
            item.duration_secs = (now_ts - connect_ts).max(0) as u64;
            changed = true;
            break;
        }
    }
    if changed {
        save_access_history(&list);
    }
}

pub fn format_access_history_public(raw: &str) -> String {
    if raw.trim().is_empty() {
        return "[]".to_owned();
    }
    let mut list = serde_json::from_str::<Vec<WebAccessRecord>>(raw).unwrap_or_default();
    let now_ts = unix_ts_now();
    for item in &mut list {
        if item.active && item.connect_ts > 0 {
            item.duration_secs = (now_ts - item.connect_ts).max(0) as u64;
        }
    }
    serde_json::to_string(&list).unwrap_or_else(|_| "[]".to_owned())
}

pub fn mark_access_records_disconnected(raw: &str, target: &str) -> String {
    if raw.trim().is_empty() {
        return String::new();
    }
    let target = target.trim();
    if target.is_empty() {
        return raw.to_owned();
    }
    let mut list = serde_json::from_str::<Vec<WebAccessRecord>>(raw).unwrap_or_default();
    let now_ts = unix_ts_now();
    let mut changed = false;
    for item in &mut list {
        if item.active && (target == "ALL" || item.id == target) {
            item.active = false;
            item.disconnect_ts = now_ts;
            if item.connect_ts > 0 {
                item.duration_secs = (now_ts - item.connect_ts).max(0) as u64;
            }
            changed = true;
        }
    }
    if changed {
        serde_json::to_string(&list).unwrap_or_else(|_| raw.to_owned())
    } else {
        raw.to_owned()
    }
}

pub fn clear_disconnected_access_history(raw: &str) -> String {
    if raw.trim().is_empty() {
        return String::new();
    }
    let list = serde_json::from_str::<Vec<WebAccessRecord>>(raw).unwrap_or_default();
    let kept: Vec<WebAccessRecord> = list.into_iter().filter(|item| item.active).collect();
    if kept.is_empty() {
        String::new()
    } else {
        serde_json::to_string(&kept).unwrap_or_default()
    }
}

fn process_pending_kicks() {
    let raw = Config::get_option(WEB_KICK_RECORDS_OPTION);
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return;
    }
    Config::set_option(WEB_KICK_RECORDS_OPTION.to_owned(), String::new());
    let targets: Vec<&str> = trimmed
        .split(',')
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    if targets.is_empty() {
        return;
    }
    let kick_all = targets.iter().any(|&t| t == "ALL");
    let mut kicked = Vec::new();
    {
        let mut sessions = WEB_SESSIONS.lock().unwrap();
        sessions.retain(|_, s| {
            let should_kick = kick_all || targets.iter().any(|&t| t == s.record_id);
            if should_kick {
                kicked.push((s.record_id.clone(), s.connect_ts));
                false
            } else {
                true
            }
        });
    }
    for (rec_id, connect_ts) in kicked {
        record_access_end(&rec_id, connect_ts);
    }
}

fn is_session_still_valid(token: &str) -> bool {
    process_pending_kicks();
    WEB_SESSIONS.lock().unwrap().contains_key(token)
}

fn resolve_email_auth_base_url() -> String {
    let raw = Config::get_option(WEB_EMAIL_KEY_BASE_URL_OPTION);
    let cleaned: String = raw
        .trim()
        .chars()
        .filter(|c| !c.is_control() && !matches!(c, '<' | '>' | '"' | '\'' | ' '))
        .collect();
    let trimmed = cleaned.trim_end_matches('/');
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        trimmed.to_owned()
    } else {
        format!("https://{}", trimmed)
    }
}

async fn send_login_auth_email(
    cfg: &EmailAuthConfig,
    peer: &str,
    client_id: &str,
    req_host: &str,
    req_proto: &str,
    key: &str,
) -> Result<(), String> {
    let rel_path = format!("key/{}", key);
    let configured_base = resolve_email_auth_base_url();
    let full_url = if !configured_base.is_empty() {
        format!("{}/{}", configured_base, rel_path)
    } else if req_host.is_empty() {
        format!("/{}", rel_path)
    } else {
        format!("{}://{}/{}", req_proto, req_host, rel_path)
    };
    let ip_loc = lookup_ip_location(peer).await;
    let peer_display = if ip_loc.is_empty() {
        peer.to_owned()
    } else {
        format!("{} ({})", peer, ip_loc)
    };
    let peer_esc = escape_html(&peer_display);
    let cid_esc = escape_html(if client_id.is_empty() { "未提供" } else { client_id });
    let url_esc = escape_html(&full_url);
    let rel_esc = escape_html(&rel_path);
    let key_esc = escape_html(key);
    let html = format!(
        "<div style=\"font-family:sans-serif;max-width:560px;margin:16px auto;padding:20px;border:1px solid #d0d7de;border-radius:10px;background:#ffffff;color:#1f2328;\">\
         <h2 style=\"margin-top:0;color:#0969da;\">RustDesk Web 登录授权</h2>\
         <p>有浏览器正在尝试访问您的 RustDesk Web 远程桌面，密码已验证通过。</p>\
         <p><b>请求来源：</b>{peer}</p>\
         <p><b>客户端 ID：</b><code>{cid}</code></p>\
         <p><b>授权路径：</b><code>{rel}</code></p>\
         <p><b>32位随机 Key：</b><code>{key}</code></p>\
         <p style=\"margin:20px 0;\"><a href=\"{url}\" style=\"display:inline-block;padding:10px 18px;background:#238636;color:#ffffff;text-decoration:none;border-radius:6px;font-weight:bold;\">点击授权此 Web 登录</a></p>\
         <p style=\"font-size:13px;color:#57606a;\">或在浏览器打开完整地址：<br><code>{url}</code></p>\
         <p style=\"font-size:12px;color:#8c959f;\">该授权码单次有效，5 分钟内未点击将自动失效。</p>\
         </div>",
        peer = peer_esc,
        cid = cid_esc,
        rel = rel_esc,
        key = key_esc,
        url = url_esc,
    );
    send_smtp_mail(cfg, "RustDesk Web 远程桌面登录授权", &html).await
}

pub fn send_test_email() -> String {
    let cfg = match load_email_auth_config(true) {
        Ok(c) => c,
        Err(e) => return format!("error:{}", e),
    };
    let handle = std::thread::spawn(move || -> Result<(), String> {
        let rt = hbb_common::tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .map_err(|e| format!("创建异步运行时失败: {}", e))?;
        rt.block_on(async move {
            let html = "<div style=\"font-family:sans-serif;padding:16px;\"><h3>RustDesk Web 邮件授权测试</h3><p>如果您收到这封邮件，说明邮箱和授权码配置正确，可以正常用于 Web 登录授权。</p></div>";
            tokio::time::timeout(
                Duration::from_secs(15),
                send_smtp_mail(&cfg, "RustDesk Web 邮件授权测试", html),
            )
            .await
            .map_err(|_| "发送邮件超时 (15s)".to_owned())?
        })
    });
    match handle.join() {
        Ok(Ok(())) => "ok".to_owned(),
        Ok(Err(e)) => format!("error:{}", e),
        Err(_) => "error:发送邮件线程异常退出".to_owned(),
    }
}

struct BotPuzzlePayload {
    target_x: i32,
    y: i32,
    bg_b64: String,
    piece_b64: String,
}

fn generate_bot_puzzle() -> Result<BotPuzzlePayload, String> {
    use image::codecs::jpeg::JpegEncoder;
    use image::{Rgb, RgbImage};

    let mut rnd = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut rnd);
    let mut seed = u64::from_le_bytes(rnd);
    let mut next_u32 = || -> u32 {
        seed ^= seed << 13;
        seed ^= seed >> 7;
        seed ^= seed << 17;
        (seed >> 16) as u32
    };

    let target_x = 105 + (next_u32() % 111) as i32; // 105..=215
    let target_y = 18 + (next_u32() % 51) as i32; // 18..=68

    let base_r = 40 + (next_u32() % 110) as i32;
    let base_g = 60 + (next_u32() % 110) as i32;
    let base_b = 90 + (next_u32() % 120) as i32;
    let accent_r = 140 + (next_u32() % 100) as i32;
    let accent_g = 90 + (next_u32() % 130) as i32;
    let accent_b = 70 + (next_u32() % 130) as i32;
    let phase1 = (next_u32() % 628) as f32 / 100.0;
    let phase2 = (next_u32() % 628) as f32 / 100.0;

    let mut bg = RgbImage::new(BOT_BG_W, BOT_BG_H);
    for y in 0..BOT_BG_H {
        for x in 0..BOT_BG_W {
            let fx = x as f32 / BOT_BG_W as f32;
            let fy = y as f32 / BOT_BG_H as f32;
            let w1 = ((fx * 7.5 + phase1).sin() + (fy * 5.5 + phase2).cos()) * 0.5;
            let w2 = (((fx + fy) * 9.0 + phase2).sin()) * 0.5;
            let t = ((fx * 0.6 + fy * 0.4 + w1 * 0.25 + w2 * 0.15) * 255.0).clamp(0.0, 255.0)
                / 255.0;
            let stripe = if ((x + y) / 14) % 2 == 0 { 10 } else { -8 };
            let r = (base_r as f32 * (1.0 - t) + accent_r as f32 * t + stripe as f32)
                .clamp(0.0, 255.0) as u8;
            let g = (base_g as f32 * (1.0 - t) + accent_g as f32 * t + stripe as f32)
                .clamp(0.0, 255.0) as u8;
            let b = (base_b as f32 * (1.0 - t) + accent_b as f32 * t - stripe as f32)
                .clamp(0.0, 255.0) as u8;
            bg.put_pixel(x, y, Rgb([r, g, b]));
        }
    }

    // Draw 4 decorative circles to add texture
    for _ in 0..4 {
        let cx = (next_u32() % BOT_BG_W) as i32;
        let cy = (next_u32() % BOT_BG_H) as i32;
        let rad = 16 + (next_u32() % 24) as i32;
        let cr = 120 + (next_u32() % 120) as u8;
        let cg = 120 + (next_u32() % 120) as u8;
        let cb = 120 + (next_u32() % 120) as u8;
        for dy in -rad..=rad {
            for dx in -rad..=rad {
                if dx * dx + dy * dy <= rad * rad {
                    let px = cx + dx;
                    let py = cy + dy;
                    if px >= 0 && px < BOT_BG_W as i32 && py >= 0 && py < BOT_BG_H as i32 {
                        let p = bg.get_pixel(px as u32, py as u32);
                        bg.put_pixel(
                            px as u32,
                            py as u32,
                            Rgb([
                                ((p[0] as u16 * 2 + cr as u16) / 3) as u8,
                                ((p[1] as u16 * 2 + cg as u16) / 3) as u8,
                                ((p[2] as u16 * 2 + cb as u16) / 3) as u8,
                            ]),
                        );
                    }
                }
            }
        }
    }

    let mut piece = RgbImage::new(BOT_PIECE_SIZE, BOT_PIECE_SIZE);
    for py in 0..BOT_PIECE_SIZE {
        for px in 0..BOT_PIECE_SIZE {
            let bx = target_x as u32 + px;
            let by = target_y as u32 + py;
            let orig = *bg.get_pixel(bx, by);
            let is_outer_border =
                px < 2 || py < 2 || px >= BOT_PIECE_SIZE - 2 || py >= BOT_PIECE_SIZE - 2;
            let is_inner_border = !is_outer_border
                && (px == 2 || py == 2 || px == BOT_PIECE_SIZE - 3 || py == BOT_PIECE_SIZE - 3);
            if is_outer_border {
                piece.put_pixel(px, py, Rgb([255, 255, 255]));
            } else if is_inner_border {
                piece.put_pixel(px, py, Rgb([30, 35, 45]));
            } else {
                piece.put_pixel(px, py, orig);
            }

            // Cutout socket in bg image
            if px == 0 || py == 0 || px == BOT_PIECE_SIZE - 1 || py == BOT_PIECE_SIZE - 1 {
                bg.put_pixel(bx, by, Rgb([220, 230, 245]));
            } else {
                let hatch = if (px + py) % 6 < 2 { 16u8 } else { 0u8 };
                bg.put_pixel(
                    bx,
                    by,
                    Rgb([
                        (orig[0] / 4).saturating_add(hatch),
                        (orig[1] / 4).saturating_add(hatch),
                        (orig[2] / 4).saturating_add(hatch),
                    ]),
                );
            }
        }
    }

    let mut bg_buf = Vec::new();
    JpegEncoder::new_with_quality(&mut bg_buf, 82)
        .encode(
            bg.as_raw(),
            BOT_BG_W,
            BOT_BG_H,
            image::ColorType::Rgb8,
        )
        .map_err(|e| format!("编码背景图失败: {}", e))?;

    let mut piece_buf = Vec::new();
    JpegEncoder::new_with_quality(&mut piece_buf, 85)
        .encode(
            piece.as_raw(),
            BOT_PIECE_SIZE,
            BOT_PIECE_SIZE,
            image::ColorType::Rgb8,
        )
        .map_err(|e| format!("编码滑块图失败: {}", e))?;

    Ok(BotPuzzlePayload {
        target_x,
        y: target_y,
        bg_b64: BASE64_STD.encode(&bg_buf),
        piece_b64: BASE64_STD.encode(&piece_buf),
    })
}

fn check_client_blocked(client: &str) -> u64 {
    let now = Instant::now();
    let mut map = AUTH_RATE_LIMITS.lock().unwrap();
    if let Some(st) = map.get_mut(client) {
        if let Some(until) = st.blocked_until {
            if until > now {
                return until.duration_since(now).as_secs().max(1);
            }
            st.blocked_until = None;
        }
    }
    0
}

fn block_client_cooldown(client: &str) {
    let now = Instant::now();
    let mut map = AUTH_RATE_LIMITS.lock().unwrap();
    let st = map.entry(client.to_owned()).or_default();
    st.blocked_until = Some(now + Duration::from_secs(WEB_VERIFY_COOLDOWN_SECS));
    st.password_fails = 0;
}

fn record_password_failure(client: &str) -> u64 {
    let now = Instant::now();
    let mut map = AUTH_RATE_LIMITS.lock().unwrap();
    let st = map.entry(client.to_owned()).or_default();
    st.password_fails = st.password_fails.saturating_add(1);
    if st.password_fails >= 3 {
        st.password_fails = 0;
        st.blocked_until = Some(now + Duration::from_secs(WEB_VERIFY_COOLDOWN_SECS));
        return WEB_VERIFY_COOLDOWN_SECS;
    }
    0
}

fn clear_password_failures(client: &str) {
    let mut map = AUTH_RATE_LIMITS.lock().unwrap();
    if let Some(st) = map.get_mut(client) {
        st.password_fails = 0;
    }
}

fn email_cooldown_remaining(client: &str) -> u64 {
    let now = Instant::now();
    let mut rem = 0u64;
    if let Some(last) = *LAST_EMAIL_SENT_AT.lock().unwrap() {
        let elapsed = now.duration_since(last).as_secs();
        if elapsed < WEB_VERIFY_COOLDOWN_SECS {
            rem = rem.max(WEB_VERIFY_COOLDOWN_SECS - elapsed);
        }
    }
    let map = AUTH_RATE_LIMITS.lock().unwrap();
    if let Some(st) = map.get(client) {
        if let Some(last) = st.last_email_at {
            let elapsed = now.duration_since(last).as_secs();
            if elapsed < WEB_VERIFY_COOLDOWN_SECS {
                rem = rem.max(WEB_VERIFY_COOLDOWN_SECS - elapsed);
            }
        }
    }
    rem
}

fn try_acquire_email_cooldown(client: &str) -> Result<(), u64> {
    let now = Instant::now();
    let mut global_last = LAST_EMAIL_SENT_AT.lock().unwrap();
    let mut map = AUTH_RATE_LIMITS.lock().unwrap();
    let mut rem = 0u64;
    if let Some(last) = *global_last {
        let elapsed = now.duration_since(last).as_secs();
        if elapsed < WEB_VERIFY_COOLDOWN_SECS {
            rem = rem.max(WEB_VERIFY_COOLDOWN_SECS - elapsed);
        }
    }
    let st = map.entry(client.to_owned()).or_default();
    if let Some(last) = st.last_email_at {
        let elapsed = now.duration_since(last).as_secs();
        if elapsed < WEB_VERIFY_COOLDOWN_SECS {
            rem = rem.max(WEB_VERIFY_COOLDOWN_SECS - elapsed);
        }
    }
    if rem > 0 {
        return Err(rem);
    }
    *global_last = Some(now);
    st.last_email_at = Some(now);
    Ok(())
}

async fn handle_auth(
    stream: &mut TcpStream,
    body: &[u8],
    req_host: &str,
    req_proto: &str,
) -> std::io::Result<()> {
    #[derive(serde::Deserialize)]
    struct AuthReq {
        nonce: String,
        proof: String,
        #[serde(default)]
        totp: String,
        #[serde(default)]
        client_id: String,
        #[serde(default)]
        trust_proof: String,
    }
    let req: AuthReq = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(_) => {
            return send_http_response(
                stream,
                "400 Bad Request",
                "application/json",
                br#"{"ok":false,"error":"invalid json"}"#,
            )
            .await;
        }
    };

    let peer = stream
        .peer_addr()
        .map(|a| a.to_string())
        .unwrap_or_default();
    let client = web_client_key(&peer);

    let blocked_secs = check_client_blocked(&client);
    if blocked_secs > 0 {
        let resp = serde_json::json!({
            "ok": false,
            "retry_after": blocked_secs,
            "error": format!("请求过于频繁，请 {} 秒后再试（最短一分钟一次）", blocked_secs),
        })
        .to_string();
        return send_http_response(
            stream,
            "429 Too Many Requests",
            "application/json",
            resp.as_bytes(),
        )
        .await;
    }

    let valid_nonce = {
        let mut map = CHALLENGES.lock().unwrap();
        map.remove(&req.nonce)
            .map(|e| e.created_at.elapsed() < Duration::from_secs(60))
            .unwrap_or(false)
    };
    if !valid_nonce {
        return send_http_response(
            stream,
            "401 Unauthorized",
            "application/json",
            br#"{"ok":false,"error":"challenge expired"}"#,
        )
        .await;
    }

    let (storage, _salt) = get_web_password_storage_and_salt();
    let Some(stored_h1) = from_hex_32(&storage) else {
        return send_http_response(
            stream,
            "403 Forbidden",
            "application/json",
            br#"{"ok":false,"error":"web password not set"}"#,
        )
        .await;
    };

    let expected_proof = hmac_sha256(&stored_h1, req.nonce.as_bytes());
    let Some(got_proof) = from_hex_32(&req.proof) else {
        return send_http_response(
            stream,
            "401 Unauthorized",
            "application/json",
            br#"{"ok":false,"error":"invalid proof format"}"#,
        )
        .await;
    };

    if !memcmp(&expected_proof, &got_proof) {
        let wait_secs = record_password_failure(&client);
        if wait_secs > 0 {
            let resp = serde_json::json!({
                "ok": false,
                "retry_after": wait_secs,
                "error": format!("密码错误次数过多，请 {} 秒后再试", wait_secs),
            })
            .to_string();
            return send_http_response(
                stream,
                "429 Too Many Requests",
                "application/json",
                resp.as_bytes(),
            )
            .await;
        }
        return send_http_response(
            stream,
            "401 Unauthorized",
            "application/json",
            br#"{"ok":false,"error":"wrong password"}"#,
        )
        .await;
    }
    clear_password_failures(&client);

    let client_id = sanitize_client_id(&req.client_id);

    // Password + 2FA entered together, or trusted remembered client_id + secret.
    // If matched, open directly (no extra approval). Otherwise require email gate
    // (anti-bot + button) or CM popup.
    let has_2fa = crate::auth_2fa::get_2fa(None).is_some();
    let mut fully_authed = false;
    let mut direct_method = "";
    if has_2fa && !req.totp.trim().is_empty() {
        if let Some(totp) = crate::auth_2fa::get_2fa(None) {
            if totp.check_current(req.totp.trim()).unwrap_or(false) {
                fully_authed = true;
                direct_method = "2FA直连";
                trust_web_2fa(&client);
            }
        }
    }
    if !fully_authed && verify_trusted_client(&client_id, &client, &req.nonce, &req.trust_proof) {
        fully_authed = true;
        direct_method = "记忆免授权";
    }

    let mut sk_hasher = Sha256::new();
    sk_hasher.update(&stored_h1);
    sk_hasher.update(req.nonce.as_bytes());
    let mut stream_key = [0u8; 32];
    stream_key.copy_from_slice(&sk_hasher.finalize());

    let mut tok_raw = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut tok_raw);
    let token = to_hex(&tok_raw);

    let mut approval_mode = "none";
    let mut email_to = String::new();
    let mut bot_challenge = serde_json::Value::Null;
    let mut cooldown_remaining = 0u64;

    if fully_authed {
        // Strong credentials or remembered device verified: establish session now.
        let (record_id, connect_ts) =
            record_access_start(&client_id, &client, direct_method);
        WEB_SESSIONS.lock().unwrap().insert(
            token.clone(),
            WebSession {
                stream_key,
                last_active: Instant::now(),
                last_input_seq: 0,
                pending_trust: None,
                record_id,
                connect_ts,
            },
        );
    } else if let Ok(email_cfg) = load_email_auth_config(false) {
        let puzzle = match generate_bot_puzzle() {
            Ok(p) => p,
            Err(err) => {
                let resp = serde_json::json!({
                    "ok": false,
                    "error": err,
                })
                .to_string();
                return send_http_response(
                    stream,
                    "500 Internal Server Error",
                    "application/json",
                    resp.as_bytes(),
                )
                .await;
            }
        };
        let now = Instant::now();
        WEB_PENDING.lock().unwrap().insert(
            token.clone(),
            PendingWebLogin {
                stream_key,
                cm_id: 0,
                created_at: now,
                totp_ok: true,
                bot_verified: false,
                bot_target_x: puzzle.target_x,
                bot_attempts: 0,
                bot_refreshes: 0,
                client: client.clone(),
                client_id: client_id.clone(),
                req_host: req_host.to_owned(),
                req_proto: req_proto.to_owned(),
            },
        );
        approval_mode = "email_gate";
        email_to = mask_email(&email_cfg.email);
        cooldown_remaining = email_cooldown_remaining(&client);
        bot_challenge = serde_json::json!({
            "bg": puzzle.bg_b64,
            "piece": puzzle.piece_b64,
            "y": puzzle.y,
            "w": BOT_BG_W,
            "h": BOT_BG_H,
            "pw": BOT_PIECE_SIZE,
        });
    } else {
        approval_mode = "cm";
        // Weaker credentials: require approval on the controlled side.
        let cm_id = WEB_CM_ID.fetch_sub(1, Ordering::SeqCst);
        WEB_LOGIN_IDS.lock().unwrap().insert(cm_id, token.clone());
        WEB_PENDING.lock().unwrap().insert(
            token.clone(),
            PendingWebLogin {
                stream_key,
                cm_id,
                created_at: Instant::now(),
                totp_ok: true,
                bot_verified: true,
                bot_target_x: 0,
                bot_attempts: 0,
                bot_refreshes: 0,
                client: client.clone(),
                client_id: client_id.clone(),
                req_host: req_host.to_owned(),
                req_proto: req_proto.to_owned(),
            },
        );

        // Non-blocking pop-up; IPC stalls must not block the auth response.
        tokio::spawn(show_web_login_cm(crate::ipc::Data::Login {
            id: cm_id,
            is_file_transfer: false,
            is_view_camera: false,
            is_terminal: false,
            port_forward: "".to_owned(),
            peer_id: format!("web:{}", peer),
            name: "Web 浏览器".to_owned(),
            avatar: "".to_owned(),
            authorized: false,
            keyboard: !is_web_view_only(),
            clipboard: false,
            audio: true,
            file: false,
            file_transfer_enabled: false,
            restart: false,
            recording: false,
            block_input: false,
            privacy_mode: false,
            from_switch: false,
        }));
    }

    let resp = serde_json::json!({
        "ok": true,
        "token": token,
        "need_approval": !fully_authed,
        "approval_mode": approval_mode,
        "email_to": email_to,
        "bot_challenge": bot_challenge,
        "cooldown_remaining": cooldown_remaining,
    })
    .to_string();
    send_http_response(stream, "200 OK", "application/json", resp.as_bytes()).await
}

async fn handle_verify_bot(stream: &mut TcpStream, body: &[u8]) -> std::io::Result<()> {
    #[derive(serde::Deserialize)]
    struct BotVerifyReq {
        token: String,
        x: i32,
        duration_ms: u64,
        track_len: usize,
    }
    let req: BotVerifyReq = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(_) => {
            return send_http_response(
                stream,
                "400 Bad Request",
                "application/json",
                br#"{"ok":false,"error":"invalid json"}"#,
            )
            .await;
        }
    };

    let peer = stream
        .peer_addr()
        .map(|a| a.to_string())
        .unwrap_or_default();
    let client = web_client_key(&peer);

    let blocked_secs = check_client_blocked(&client);
    if blocked_secs > 0 {
        let resp = serde_json::json!({
            "ok": false,
            "retry_after": blocked_secs,
            "error": format!("人机验证操作过于频繁，请 {} 秒后再试", blocked_secs),
        })
        .to_string();
        return send_http_response(
            stream,
            "429 Too Many Requests",
            "application/json",
            resp.as_bytes(),
        )
        .await;
    }

    let now = Instant::now();
    enum BotOutcome {
        Passed,
        AlreadyPassed,
        Expired,
        LockedOut,
        Retry(BotPuzzlePayload),
    }

    let outcome = {
        let mut pending = WEB_PENDING.lock().unwrap();
        pending.retain(|_, p| {
            now.duration_since(p.created_at) < Duration::from_secs(WEB_AUTH_PENDING_TTL_SECS)
        });
        match pending.get_mut(&req.token) {
            None => BotOutcome::Expired,
            Some(p) if p.bot_verified => BotOutcome::AlreadyPassed,
            Some(p) => {
                let is_human_motion =
                    req.duration_ms >= 150 && req.duration_ms <= 120_000 && req.track_len >= 4;
                let aligned = (req.x - p.bot_target_x).abs() <= 7;
                if is_human_motion && aligned {
                    p.bot_verified = true;
                    BotOutcome::Passed
                } else {
                    p.bot_attempts = p.bot_attempts.saturating_add(1);
                    if p.bot_attempts >= 3 {
                        pending.remove(&req.token);
                        BotOutcome::LockedOut
                    } else {
                        match generate_bot_puzzle() {
                            Ok(np) => {
                                p.bot_target_x = np.target_x;
                                BotOutcome::Retry(np)
                            }
                            Err(_) => BotOutcome::Expired,
                        }
                    }
                }
            }
        }
    };

    match outcome {
        BotOutcome::Passed | BotOutcome::AlreadyPassed => {
            let cooldown = email_cooldown_remaining(&client);
            let resp = serde_json::json!({
                "ok": true,
                "cooldown_remaining": cooldown,
            })
            .to_string();
            send_http_response(stream, "200 OK", "application/json", resp.as_bytes()).await
        }
        BotOutcome::Expired => {
            let resp = serde_json::json!({
                "ok": false,
                "expired": true,
                "error": "登录会话已过期，请重新输入密码",
            })
            .to_string();
            send_http_response(stream, "404 Not Found", "application/json", resp.as_bytes()).await
        }
        BotOutcome::LockedOut => {
            block_client_cooldown(&client);
            let resp = serde_json::json!({
                "ok": false,
                "expired": true,
                "retry_after": WEB_VERIFY_COOLDOWN_SECS,
                "error": "人机验证连续失败，请 60 秒后重新登录",
            })
            .to_string();
            send_http_response(
                stream,
                "429 Too Many Requests",
                "application/json",
                resp.as_bytes(),
            )
            .await
        }
        BotOutcome::Retry(np) => {
            let resp = serde_json::json!({
                "ok": false,
                "error": "拼图未对齐或滑动过快，请重新拖动滑块对齐缺口",
                "bot_challenge": {
                    "bg": np.bg_b64,
                    "piece": np.piece_b64,
                    "y": np.y,
                    "w": BOT_BG_W,
                    "h": BOT_BG_H,
                    "pw": BOT_PIECE_SIZE,
                },
            })
            .to_string();
            send_http_response(stream, "400 Bad Request", "application/json", resp.as_bytes()).await
        }
    }
}

async fn handle_refresh_bot(stream: &mut TcpStream, body: &[u8]) -> std::io::Result<()> {
    #[derive(serde::Deserialize)]
    struct RefreshReq {
        token: String,
    }
    let req: RefreshReq = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(_) => {
            return send_http_response(
                stream,
                "400 Bad Request",
                "application/json",
                br#"{"ok":false,"error":"invalid json"}"#,
            )
            .await;
        }
    };

    let peer = stream
        .peer_addr()
        .map(|a| a.to_string())
        .unwrap_or_default();
    let client = web_client_key(&peer);
    let blocked_secs = check_client_blocked(&client);
    if blocked_secs > 0 {
        let resp = serde_json::json!({
            "ok": false,
            "retry_after": blocked_secs,
            "error": format!("操作过于频繁，请 {} 秒后再试", blocked_secs),
        })
        .to_string();
        return send_http_response(
            stream,
            "429 Too Many Requests",
            "application/json",
            resp.as_bytes(),
        )
        .await;
    }

    let now = Instant::now();
    let res = {
        let mut pending = WEB_PENDING.lock().unwrap();
        pending.retain(|_, p| {
            now.duration_since(p.created_at) < Duration::from_secs(WEB_AUTH_PENDING_TTL_SECS)
        });
        match pending.get_mut(&req.token) {
            None => Err((404, "登录会话已过期，请重新输入密码".to_owned())),
            Some(p) if p.bot_refreshes >= 5 => {
                pending.remove(&req.token);
                Err((429, "刷新验证过于频繁，请 60 秒后重试".to_owned()))
            }
            Some(p) => match generate_bot_puzzle() {
                Ok(np) => {
                    p.bot_refreshes = p.bot_refreshes.saturating_add(1);
                    p.bot_target_x = np.target_x;
                    Ok(np)
                }
                Err(e) => Err((500, e)),
            },
        }
    };

    match res {
        Ok(np) => {
            let resp = serde_json::json!({
                "ok": true,
                "bot_challenge": {
                    "bg": np.bg_b64,
                    "piece": np.piece_b64,
                    "y": np.y,
                    "w": BOT_BG_W,
                    "h": BOT_BG_H,
                    "pw": BOT_PIECE_SIZE,
                },
            })
            .to_string();
            send_http_response(stream, "200 OK", "application/json", resp.as_bytes()).await
        }
        Err((429, msg)) => {
            block_client_cooldown(&client);
            let resp = serde_json::json!({
                "ok": false,
                "expired": true,
                "retry_after": WEB_VERIFY_COOLDOWN_SECS,
                "error": msg,
            })
            .to_string();
            send_http_response(
                stream,
                "429 Too Many Requests",
                "application/json",
                resp.as_bytes(),
            )
            .await
        }
        Err((status, msg)) => {
            let status_line = if status == 404 {
                "404 Not Found"
            } else {
                "500 Internal Server Error"
            };
            let resp = serde_json::json!({
                "ok": false,
                "expired": status == 404,
                "error": msg,
            })
            .to_string();
            send_http_response(stream, status_line, "application/json", resp.as_bytes()).await
        }
    }
}

async fn handle_request_email_auth(
    stream: &mut TcpStream,
    body: &[u8],
    req_host: &str,
    req_proto: &str,
) -> std::io::Result<()> {
    #[derive(serde::Deserialize)]
    struct EmailAuthReq {
        token: String,
    }
    let req: EmailAuthReq = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(_) => {
            return send_http_response(
                stream,
                "400 Bad Request",
                "application/json",
                br#"{"ok":false,"error":"invalid json"}"#,
            )
            .await;
        }
    };

    let peer = stream
        .peer_addr()
        .map(|a| a.to_string())
        .unwrap_or_default();
    let client = web_client_key(&peer);
    let now = Instant::now();

    let pending_info = {
        let mut pending = WEB_PENDING.lock().unwrap();
        pending.retain(|_, p| {
            now.duration_since(p.created_at) < Duration::from_secs(WEB_AUTH_PENDING_TTL_SECS)
        });
        pending.get(&req.token).map(|p| {
            (
                p.bot_verified,
                p.client_id.clone(),
                p.req_host.clone(),
                p.req_proto.clone(),
            )
        })
    };
    let Some((bot_ok, client_id, saved_host, saved_proto)) = pending_info else {
        return send_http_response(
            stream,
            "404 Not Found",
            "application/json",
            r#"{"ok":false,"expired":true,"error":"登录会话已过期，请重新输入密码"}"#.as_bytes(),
        )
        .await;
    };

    if !bot_ok {
        return send_http_response(
            stream,
            "403 Forbidden",
            "application/json",
            r#"{"ok":false,"error":"请先完成人机阻拦验证"}"#.as_bytes(),
        )
        .await;
    }

    let email_cfg = match load_email_auth_config(false) {
        Ok(c) => c,
        Err(err) => {
            let resp = serde_json::json!({
                "ok": false,
                "error": err,
            })
            .to_string();
            return send_http_response(stream, "400 Bad Request", "application/json", resp.as_bytes())
                .await;
        }
    };

    if let Err(rem) = try_acquire_email_cooldown(&client) {
        let resp = serde_json::json!({
            "ok": false,
            "retry_after": rem,
            "error": format!("请求过于频繁，验证最短只能一分钟一次，请 {} 秒后再试", rem),
        })
        .to_string();
        return send_http_response(
            stream,
            "429 Too Many Requests",
            "application/json",
            resp.as_bytes(),
        )
        .await;
    }

    let mut key_raw = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut key_raw);
    let email_key = to_hex(&key_raw);

    WEB_EMAIL_KEYS
        .lock()
        .unwrap()
        .insert(email_key.clone(), (req.token.clone(), now));

    let effective_host = if req_host.is_empty() {
        saved_host.as_str()
    } else {
        req_host
    };
    let effective_proto = if req_host.is_empty() {
        saved_proto.as_str()
    } else {
        req_proto
    };

    let send_res = tokio::time::timeout(
        Duration::from_secs(15),
        send_login_auth_email(
            &email_cfg,
            &peer,
            &client_id,
            effective_host,
            effective_proto,
            &email_key,
        ),
    )
    .await;

    match send_res {
        Ok(Ok(())) => {
            let resp = serde_json::json!({
                "ok": true,
                "email_to": mask_email(&email_cfg.email),
                "cooldown": WEB_VERIFY_COOLDOWN_SECS,
            })
            .to_string();
            send_http_response(stream, "200 OK", "application/json", resp.as_bytes()).await
        }
        Ok(Err(err)) => {
            WEB_EMAIL_KEYS.lock().unwrap().remove(&email_key);
            let resp = serde_json::json!({
                "ok": false,
                "retry_after": WEB_VERIFY_COOLDOWN_SECS,
                "error": format!("授权邮件发送失败: {}", err),
            })
            .to_string();
            send_http_response(
                stream,
                "500 Internal Server Error",
                "application/json",
                resp.as_bytes(),
            )
            .await
        }
        Err(_) => {
            WEB_EMAIL_KEYS.lock().unwrap().remove(&email_key);
            let resp = serde_json::json!({
                "ok": false,
                "retry_after": WEB_VERIFY_COOLDOWN_SECS,
                "error": "授权邮件发送超时，请检查 SMTP 服务器和网络",
            })
            .to_string();
            send_http_response(
                stream,
                "504 Gateway Timeout",
                "application/json",
                resp.as_bytes(),
            )
            .await
        }
    }
}

async fn handle_email_key_approve(stream: &mut TcpStream, path: &str) -> std::io::Result<()> {
    let key = path.strip_prefix("/key/").unwrap_or("").trim_end_matches('/');
    let approved = if key.len() == 32 && key.bytes().all(|b| b.is_ascii_alphanumeric()) {
        let now = Instant::now();
        let token_opt = {
            let mut keys = WEB_EMAIL_KEYS.lock().unwrap();
            keys.retain(|_, (_, created)| {
                now.duration_since(*created) < Duration::from_secs(WEB_AUTH_PENDING_TTL_SECS)
            });
            keys.remove(key).map(|(t, _)| t)
        };
        if let Some(token) = token_opt {
            let pending = {
                let mut map = WEB_PENDING.lock().unwrap();
                map.retain(|_, p| {
                    now.duration_since(p.created_at) < Duration::from_secs(WEB_AUTH_PENDING_TTL_SECS)
                });
                map.remove(&token)
            };
            if let Some(p) = pending {
                if p.cm_id != 0 {
                    WEB_LOGIN_IDS.lock().unwrap().remove(&p.cm_id);
                }
                let pending_trust =
                    issue_trusted_client_secret(&p.client_id, &p.client, "邮件授权");
                let (record_id, connect_ts) =
                    record_access_start(&p.client_id, &p.client, "邮件授权");
                WEB_SESSIONS.lock().unwrap().insert(
                    token,
                    WebSession {
                        stream_key: p.stream_key,
                        last_active: Instant::now(),
                        last_input_seq: 0,
                        pending_trust,
                        record_id,
                        connect_ts,
                    },
                );
                true
            } else {
                false
            }
        } else {
            false
        }
    } else {
        false
    };

    if approved {
        let html = r#"<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>RustDesk Web 授权成功</title><style>body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;background:#0f1117;color:#e6edf3;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}.card{max-width:420px;padding:28px;border-radius:12px;background:#161b22;border:1px solid #238636;text-align:center}h2{margin:0 0 10px;color:#3fb950}p{margin:0;color:#8b949e;line-height:1.6}</style></head><body><div class="card"><h2>授权通过</h2><p>原浏览器页面将在 1 秒内自动连接远程桌面，您可以关闭此页面。</p></div></body></html>"#;
        send_http_response(stream, "200 OK", "text/html; charset=utf-8", html.as_bytes()).await
    } else {
        let html = r#"<!DOCTYPE html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>RustDesk Web 授权无效</title><style>body{margin:0;height:100vh;display:flex;align-items:center;justify-content:center;background:#0f1117;color:#e6edf3;font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif}.card{max-width:420px;padding:28px;border-radius:12px;background:#161b22;border:1px solid #f85149;text-align:center}h2{margin:0 0 10px;color:#f85149}p{margin:0;color:#8b949e;line-height:1.6}</style></head><body><div class="card"><h2>授权链接无效或已过期</h2><p>请返回 Web 登录页面重新输入密码获取新的授权链接。</p></div></body></html>"#;
        send_http_response(
            stream,
            "404 Not Found",
            "text/html; charset=utf-8",
            html.as_bytes(),
        )
        .await
    }
}

async fn handle_verify_2fa(stream: &mut TcpStream, body: &[u8]) -> std::io::Result<()> {
    #[derive(serde::Deserialize)]
    struct VerifyReq {
        token: String,
        totp: String,
    }
    let req: VerifyReq = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(_) => {
            return send_http_response(
                stream,
                "400 Bad Request",
                "application/json",
                br#"{"ok":false,"error":"invalid json"}"#,
            )
            .await;
        }
    };

    let Some(totp) = crate::auth_2fa::get_2fa(None) else {
        return send_http_response(
            stream,
            "200 OK",
            "application/json",
            br#"{"ok":true}"#,
        )
        .await;
    };
    if !totp.check_current(req.totp.trim()).unwrap_or(false) {
        return send_http_response(
            stream,
            "401 Unauthorized",
            "application/json",
            r#"{"ok":false,"error":"2FA 验证码错误"}"#.as_bytes(),
        )
        .await;
    }

    let info = {
        let pending = WEB_PENDING.lock().unwrap();
        pending.get(&req.token).map(|p| (p.totp_ok, p.client.clone()))
    };
    let Some((already_ok, client)) = info else {
        return send_http_response(
            stream,
            "404 Not Found",
            "application/json",
            br#"{"ok":false,"error":"login expired"}"#,
        )
        .await;
    };
    if !already_ok {
        trust_web_2fa(&client);
        let cm_id = WEB_CM_ID.fetch_sub(1, Ordering::SeqCst);
        {
            let mut pending = WEB_PENDING.lock().unwrap();
            if let Some(p) = pending.get_mut(&req.token) {
                p.totp_ok = true;
                p.cm_id = cm_id;
            }
        }
        WEB_LOGIN_IDS
            .lock()
            .unwrap()
            .insert(cm_id, req.token.clone());
        tokio::spawn(show_web_login_cm(crate::ipc::Data::Login {
            id: cm_id,
            is_file_transfer: false,
            is_view_camera: false,
            is_terminal: false,
            port_forward: "".to_owned(),
            peer_id: format!("web:{}", client),
            name: "Web 浏览器".to_owned(),
            avatar: "".to_owned(),
            authorized: false,
            keyboard: !is_web_view_only(),
            clipboard: false,
            audio: true,
            file: false,
            file_transfer_enabled: false,
            restart: false,
            recording: false,
            block_input: false,
            privacy_mode: false,
            from_switch: false,
        }));
    }

    send_http_response(stream, "200 OK", "application/json", br#"{"ok":true}"#).await
}

async fn handle_auth_status(stream: &mut TcpStream, query: &str) -> std::io::Result<()> {
    let token = parse_query_param(query, "token").unwrap_or("");
    let status = {
        let mut pending = WEB_PENDING.lock().unwrap();
        let now = Instant::now();
        let expired: Vec<i32> = pending
            .iter()
            .filter(|(_, p)| {
                now.duration_since(p.created_at) >= Duration::from_secs(WEB_AUTH_PENDING_TTL_SECS)
            })
            .filter(|(_, p)| p.cm_id != 0)
            .map(|(_, p)| p.cm_id)
            .collect();
        for id in expired {
            WEB_LOGIN_IDS.lock().unwrap().remove(&id);
            let evt = serde_json::json!({
                "name": "on_client_remove",
                "id": id.to_string(),
                "close": "true",
            })
            .to_string();
            push_cm_event(evt);
        }
        pending.retain(|_, p| {
            now.duration_since(p.created_at) < Duration::from_secs(WEB_AUTH_PENDING_TTL_SECS)
        });
        WEB_EMAIL_KEYS.lock().unwrap().retain(|_, (_, created)| {
            now.duration_since(*created) < Duration::from_secs(WEB_AUTH_PENDING_TTL_SECS)
        });
        if let Some(p) = pending.get(token) {
            if !p.totp_ok {
                "need_2fa"
            } else {
                "pending"
            }
        } else if WEB_SESSIONS.lock().unwrap().contains_key(token) {
            "approved"
        } else {
            "rejected"
        }
    };
    let remember = if status == "approved" {
        WEB_SESSIONS
            .lock()
            .unwrap()
            .get_mut(token)
            .and_then(|s| s.pending_trust.take())
    } else {
        None
    };
    let resp = if let Some((cid, secret)) = remember {
        serde_json::json!({
            "status": status,
            "remember": {
                "client_id": cid,
                "trust_secret": secret,
            },
        })
        .to_string()
    } else {
        serde_json::json!({ "status": status }).to_string()
    };
    send_http_response(stream, "200 OK", "application/json", resp.as_bytes()).await
}

async fn handle_logout(stream: &mut TcpStream, query: &str) -> std::io::Result<()> {
    let token = parse_query_param(query, "token").unwrap_or("");
    if !token.is_empty() {
        let removed = WEB_SESSIONS.lock().unwrap().remove(token);
        if let Some(s) = removed {
            record_access_end(&s.record_id, s.connect_ts);
        }
        WEB_PENDING.lock().unwrap().remove(token);
    }
    send_http_response(stream, "200 OK", "application/json", br#"{"ok":true}"#).await
}

fn get_session_key(token: &str) -> Option<[u8; 32]> {
    process_pending_kicks();
    let now = Instant::now();
    let mut expired_records = Vec::new();
    let key = {
        let mut sessions = WEB_SESSIONS.lock().unwrap();
        sessions.retain(|_, s| {
            let keep =
                now.duration_since(s.last_active) < Duration::from_secs(WEB_SESSION_IDLE_TTL_SECS);
            if !keep {
                expired_records.push((s.record_id.clone(), s.connect_ts));
            }
            keep
        });
        sessions.get_mut(token).map(|s| {
            s.last_active = now;
            s.stream_key
        })
    };
    for (rec_id, connect_ts) in expired_records {
        record_access_end(&rec_id, connect_ts);
    }
    key
}

async fn write_http_chunk(stream: &mut TcpStream, data: &[u8]) -> std::io::Result<()> {
    if data.is_empty() {
        return Ok(());
    }
    let prefix = format!("{:x}\r\n", data.len());
    stream.write_all(prefix.as_bytes()).await?;
    stream.write_all(data).await?;
    stream.write_all(b"\r\n").await
}

async fn handle_live_avi_path(stream: TcpStream, path: &str) -> std::io::Result<()> {
    let segs: Vec<&str> = path.trim_matches('/').split('/').collect();
    if segs.len() < 7 {
        return handle_live_avi_params(stream, "", 30, 70, 0.75, true).await;
    }
    let token = segs[1];
    let fps: u64 = segs[2].parse().unwrap_or(30).clamp(5, 60);
    let quality: u8 = segs[3].parse().unwrap_or(70).clamp(25, 95);
    let scale: f32 = segs[4].parse().unwrap_or(0.75f32).clamp(0.25, 1.0);
    let show_cursor: bool = segs[5] != "0";
    handle_live_avi_params(stream, token, fps, quality, scale, show_cursor).await
}

async fn handle_live_avi(stream: TcpStream, query: &str) -> std::io::Result<()> {
    let token = parse_query_param(query, "token").unwrap_or("");
    let fps: u64 = parse_query_param(query, "fps")
        .and_then(|v| v.parse().ok())
        .unwrap_or(30)
        .clamp(5, 60);
    let quality: u8 = parse_query_param(query, "q")
        .and_then(|v| v.parse().ok())
        .unwrap_or(70)
        .clamp(25, 95);
    let scale: f32 = parse_query_param(query, "s")
        .and_then(|v| v.parse().ok())
        .unwrap_or(0.75f32)
        .clamp(0.25, 1.0);
    let show_cursor: bool = parse_query_param(query, "cursor").unwrap_or("1") != "0";
    handle_live_avi_params(stream, token, fps, quality, scale, show_cursor).await
}

async fn handle_live_avi_params(
    mut stream: TcpStream,
    token: &str,
    fps: u64,
    quality: u8,
    scale: f32,
    show_cursor: bool,
) -> std::io::Result<()> {
    let Some(stream_key) = get_session_key(token) else {
        return send_http_response(
            &mut stream,
            "401 Unauthorized",
            "text/plain",
            b"Unauthorized",
        )
        .await;
    };

    // 限制并发视频流，避免前端频繁重连（切换画质/缩放/光标）时累积
    // 多个采集线程与屏幕采集器，耗尽资源导致整个 Web 服务无响应。
    const MAX_ACTIVE_STREAMS: usize = 4;
    if ACTIVE_STREAMS.load(Ordering::SeqCst) >= MAX_ACTIVE_STREAMS {
        return send_http_response(
            &mut stream,
            "503 Service Unavailable",
            "text/plain",
            b"Too many active streams",
        )
        .await;
    }

    let header = concat!(
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: video/x-msvideo\r\n",
        "Content-Length: 2147483647\r\n",
        "Accept-Ranges: bytes\r\n",
        "Cache-Control: no-cache, no-store, must-revalidate\r\n",
        "Connection: close\r\n\r\n"
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(AVI_MAGIC_HEADER).await?;

    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(2);
    let stop_flag = Arc::new(AtomicBool::new(false));
    let stop_clone = stop_flag.clone();

    ACTIVE_STREAMS.fetch_add(1, Ordering::SeqCst);
    std::thread::spawn(move || {
        capture_loop(fps, quality, scale, show_cursor, stream_key, tx, stop_clone);
    });

    let mut kick_check = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            pkt = rx.recv() => {
                let Some(pkt) = pkt else { break };
                if stream.write_all(&pkt).await.is_err() {
                    break;
                }
            }
            _ = kick_check.tick() => {
                if !is_session_still_valid(token) {
                    break;
                }
            }
            // capture_loop 至少每 2 秒发一次 keepalive；超过 10 秒无输出说明
            // 采集线程已卡死或退出，主动断开以释放 ACTIVE_STREAMS 名额。
            _ = tokio::time::sleep(Duration::from_secs(10)) => {
                break;
            }
        }
    }

    stop_flag.store(true, Ordering::SeqCst);
    ACTIVE_STREAMS.fetch_sub(1, Ordering::SeqCst);
    Ok(())
}

/// Audio frame sent to the Web client: [rate:u32][channels:u16][samples:u16][f32 PCM little-endian...].
/// `samples` is the count per channel.
async fn handle_live_audio(
    server: crate::server::ServerPtr,
    mut stream: TcpStream,
    query: &str,
) -> std::io::Result<()> {
    let token = parse_query_param(query, "token").unwrap_or("");
    if get_session_key(token).is_none() {
        return send_http_response(&mut stream, "401 Unauthorized", "text/plain", b"Unauthorized")
            .await;
    }

    if ACTIVE_AUDIO_STREAMS.load(Ordering::SeqCst) >= MAX_AUDIO_STREAMS {
        return send_http_response(
            &mut stream,
            "503 Service Unavailable",
            "text/plain",
            b"Too many audio streams",
        )
        .await;
    }
    ACTIVE_AUDIO_STREAMS.fetch_add(1, Ordering::SeqCst);

    let header = concat!(
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: application/octet-stream\r\n",
        "Cache-Control: no-cache, no-store, must-revalidate\r\n",
        "Connection: close\r\n\r\n"
    );
    if stream.write_all(header.as_bytes()).await.is_err() {
        ACTIVE_AUDIO_STREAMS.fetch_sub(1, Ordering::SeqCst);
        return Ok(());
    }

    // Subscribe to the audio service exactly like a native client connection does.
    let (tx_audio, mut rx_audio) = hbb_common::tokio::sync::mpsc::unbounded_channel();
    let conn_id = server.write().unwrap().get_new_id();
    let conn = crate::server::ConnInner::new(conn_id, Some(tx_audio), None);
    server
        .write()
        .unwrap()
        .subscribe(crate::server::audio_service::NAME, conn.clone(), true);

    // Unbounded queue: the Opus decoder thread never blocks on a slow HTTP
    // writer. The writer coalesces queued packets into a single write and drops
    // older frames when the queue grows, so latency does not accumulate.
    let (tx, mut rx) = mpsc::unbounded_channel::<Vec<u8>>();
    const MAX_AUDIO_BATCH: usize = 4;
    let stop = Arc::new(AtomicBool::new(false));
    let stop_clone = stop.clone();
    // Shared format so silence keepalive frames match the negotiated format.
    let fmt = Arc::new(Mutex::new((48_000u32, 2u16)));
    let fmt_clone = fmt.clone();

    std::thread::spawn(move || {
        use magnum_opus::{Channels, Decoder as OpusDecoder};
        let mut decoder: Option<OpusDecoder> = None;
        let mut rate: u32 = 48_000;
        let mut channels: u16 = 2;
        let mut pcm = vec![0f32; (rate * channels as u32) as usize];
        while !stop_clone.load(Ordering::SeqCst) {
            let (_, msg) = match rx_audio.blocking_recv() {
                Some(m) => m,
                None => break,
            };
            match &msg.union {
                Some(message::Union::Misc(misc)) if misc.has_audio_format() => {
                    let f = misc.audio_format();
                    if f.sample_rate > 0 && f.channels > 0 {
                        let new_rate = f.sample_rate;
                        let new_channels = f.channels as u16;
                        let ch = if new_channels > 1 {
                            Channels::Stereo
                        } else {
                            Channels::Mono
                        };
                        match OpusDecoder::new(new_rate, ch) {
                            Ok(d) => {
                                rate = new_rate;
                                channels = new_channels;
                                pcm = vec![0f32; (rate * channels as u32) as usize];
                                decoder = Some(d);
                                *fmt_clone.lock().unwrap() = (rate, channels);
                            }
                            Err(e) => log::warn!("Web AVI Opus decoder: {}", e),
                        }
                    }
                }
                Some(message::Union::AudioFrame(frame)) => {
                    if decoder.is_none() {
                        let ch = if channels > 1 {
                            Channels::Stereo
                        } else {
                            Channels::Mono
                        };
                        match OpusDecoder::new(rate, ch) {
                            Ok(d) => decoder = Some(d),
                            Err(e) => {
                                log::warn!("Web AVI Opus decoder: {}", e);
                                continue;
                            }
                        }
                    }
                    let Some(d) = decoder.as_mut() else { continue };
                    let Ok(n) = d.decode_float(&frame.data, &mut pcm, false) else {
                        continue;
                    };
                    if n == 0 {
                        continue;
                    }
                    let samples_per_ch = n.min(u16::MAX as usize) as u16;
                    let total = samples_per_ch as usize * channels as usize;
                    let mut pkt = Vec::with_capacity(8 + total * 4);
                    pkt.extend_from_slice(&rate.to_le_bytes());
                    pkt.extend_from_slice(&channels.to_le_bytes());
                    pkt.extend_from_slice(&samples_per_ch.to_le_bytes());
                    for s in &pcm[..total] {
                        pkt.extend_from_slice(&s.to_le_bytes());
                    }
                    if tx.send(pkt).is_err() {
                        break;
                    }
                }
                _ => {}
            }
        }
    });

    let mut kick_check = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            pkt = rx.recv() => {
                let Some(pkt) = pkt else { break };
                // Coalesce queued frames into a single write to avoid many small
                // TCP packets (TCP_NODELAY is enabled). Frames beyond the batch
                // limit are the oldest ones and are dropped, so a slow writer
                // cannot turn into ever-growing audio latency.
                let mut batch = Vec::with_capacity(pkt.len() * MAX_AUDIO_BATCH);
                batch.extend_from_slice(&pkt);
                let mut count = 1;
                while count < MAX_AUDIO_BATCH {
                    match rx.try_recv() {
                        Ok(more) => {
                            batch.extend_from_slice(&more);
                            count += 1;
                        }
                        Err(_) => break,
                    }
                }
                if stream.write_all(&batch).await.is_err() {
                    break;
                }
            }
            _ = kick_check.tick() => {
                if !is_session_still_valid(token) {
                    break;
                }
            }
            // The audio service gates silence; send a silent frame so the stream
            // stays alive (and the browser's audio graph stays fed) while quiet.
            _ = tokio::time::sleep(Duration::from_secs(2)) => {
                let (rate, channels) = *fmt.lock().unwrap();
                let samples = 960u16; // 20ms @ 48kHz
                let mut pkt = Vec::with_capacity(8 + samples as usize * channels as usize * 4);
                pkt.extend_from_slice(&rate.to_le_bytes());
                pkt.extend_from_slice(&channels.to_le_bytes());
                pkt.extend_from_slice(&samples.to_le_bytes());
                pkt.resize(8 + samples as usize * channels as usize * 4, 0);
                if stream.write_all(&pkt).await.is_err() {
                    break;
                }
            }
        }
    }

    stop.store(true, Ordering::SeqCst);
    server
        .write()
        .unwrap()
        .subscribe(crate::server::audio_service::NAME, conn, false);
    ACTIVE_AUDIO_STREAMS.fetch_sub(1, Ordering::SeqCst);
    Ok(())
}

fn fast_sample_hash(bgra: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    let step = (bgra.len() / 2048).max(4) & !3;
    let mut i = 0;
    while i + 3 < bgra.len() {
        let v = u32::from_le_bytes([bgra[i], bgra[i + 1], bgra[i + 2], bgra[i + 3]]) as u64;
        h ^= v;
        h = h.wrapping_mul(0x100000001b3);
        i += step;
    }
    h
}

fn draw_cursor_on_rgb(rgb: &mut [u8], w: usize, h: usize, cx: i32, cy: i32) {
    // Classic 12x18 arrow cursor bitmap: '.' = transparent, '#' = black border, 'W' = white fill
    const CURSOR: &[&[u8]] = &[
        b"#...........",
        b"##..........",
        b"#W#.........",
        b"#WW#........",
        b"#WWW#.......",
        b"#WWWW#......",
        b"#WWWWW#.....",
        b"#WWWWWW#....",
        b"#WWWWWWW#...",
        b"#WWWWWWWW#..",
        b"#WWWWWWWWW#.",
        b"#WWWWWW#####",
        b"#WWW#WW#....",
        b"#WW#.#WW#...",
        b"#W#..#WW#...",
        b"##....#WW#..",
        b"#.....#WW#..",
        b".......##...",
    ];
    for (dy, row) in CURSOR.iter().enumerate() {
        let py = cy + dy as i32;
        if py < 0 || py >= h as i32 {
            continue;
        }
        for (dx, &ch) in row.iter().enumerate() {
            if ch == b'.' {
                continue;
            }
            let px = cx + dx as i32;
            if px < 0 || px >= w as i32 {
                continue;
            }
            let off = (py as usize * w + px as usize) * 3;
            if off + 2 < rgb.len() {
                let c = if ch == b'W' { 255u8 } else { 0u8 };
                rgb[off] = c;
                rgb[off + 1] = c;
                rgb[off + 2] = c;
            }
        }
    }
}

fn resolve_avi_window_hwnd(spec: &str, cached_hwnd: &mut usize) -> usize {
    let rest = spec.strip_prefix("window:").unwrap_or("").trim();
    let (hwnd_str, proc_name) = match rest.split_once('|') {
        Some((h, n)) => (h.trim(), n.trim()),
        None => (rest, ""),
    };
    let parsed_hwnd = hwnd_str.parse::<usize>().unwrap_or(0);
    if *cached_hwnd != 0 {
        return *cached_hwnd;
    }
    if parsed_hwnd != 0 {
        let list = crate::platform::get_app_window_list();
        if list.iter().any(|w| w.hwnd == parsed_hwnd) {
            *cached_hwnd = parsed_hwnd;
            return parsed_hwnd;
        }
        if !proc_name.is_empty() {
            if let Some(found) = list
                .iter()
                .find(|w| w.name.eq_ignore_ascii_case(proc_name))
            {
                *cached_hwnd = found.hwnd;
                return found.hwnd;
            }
        }
        return parsed_hwnd;
    }
    if !proc_name.is_empty() {
        let list = crate::platform::get_app_window_list();
        if let Some(found) = list
            .iter()
            .find(|w| w.name.eq_ignore_ascii_case(proc_name))
        {
            *cached_hwnd = found.hwnd;
            return found.hwnd;
        }
    }
    0
}

/// Returns (left, top, right, bottom) crop for the current window target.
/// Values are absolute pixels stored per window under `web-avi-crop-hwnd:<hwnd>`
/// or, for older configs, per process name under `web-avi-crop:<name>`.
fn resolve_avi_crop(spec: &str) -> (usize, usize, usize, usize) {
    let rest = spec.strip_prefix("window:").unwrap_or("").trim();
    let (hwnd, proc_name) = match rest.split_once('|') {
        Some((h, n)) => (h.trim(), n.trim()),
        None => (rest, ""),
    };
    let mut raw = String::new();
    if !hwnd.is_empty() {
        raw = Config::get_option(&format!("web-avi-crop-hwnd:{}", hwnd));
    }
    if raw.trim().is_empty() && !proc_name.is_empty() {
        raw = Config::get_option(&format!("web-avi-crop:{}", proc_name));
    }
    if raw.trim().is_empty() {
        return (0, 0, 0, 0);
    }
    let parts: Vec<&str> = raw.split(',').collect();
    if parts.len() != 4 {
        return (0, 0, 0, 0);
    }
    let mut vals = [0usize; 4];
    for (i, p) in parts.iter().enumerate() {
        match p.trim().parse::<i64>() {
            Ok(v) if v >= 0 => vals[i] = v as usize,
            _ => return (0, 0, 0, 0),
        }
    }
    (vals[0], vals[1], vals[2], vals[3])
}

/// Clamp crop so the visible area keeps at least min_w x min_h pixels.
fn clamp_avi_crop(w: usize, h: usize, l: usize, t: usize, r: usize, b: usize) -> (usize, usize, usize, usize) {
    const MIN: usize = 200;
    if w <= MIN || h <= MIN {
        return (0, 0, 0, 0);
    }
    let (mut l, mut t, mut r, mut b) = (l, t, r, b);
    if l + r > w - MIN {
        let total = l + r;
        let keep = w - MIN;
        l = (l * keep / total).min(keep);
        r = keep - l;
    }
    if t + b > h - MIN {
        let total = t + b;
        let keep = h - MIN;
        t = (t * keep / total).min(keep);
        b = keep - t;
    }
    (l, t, r, b)
}

#[allow(clippy::too_many_arguments)]
fn encode_and_send_avi_frame(
    bgra: &[u8],
    w: usize,
    h: usize,
    stride: usize,
    disp_ox: i32,
    disp_oy: i32,
    quality: u8,
    scale: f32,
    show_cursor: bool,
    stream_key: &[u8; 32],
    last_hash: &mut u64,
    last_sent: &mut Instant,
    seq: &mut u32,
    rgb_buf: &mut Vec<u8>,
    jpg_buf: &mut Vec<u8>,
    tx: &mpsc::Sender<Vec<u8>>,
) -> bool {
    let cursor_pos = if show_cursor { crate::get_cursor_pos() } else { None };
    let mut cur_hash = fast_sample_hash(bgra);
    if let Some((cx, cy)) = cursor_pos {
        cur_hash ^= ((cx as u64) << 32) ^ (cy as u64 & 0xffff_ffff);
    }
    let unchanged = cur_hash == *last_hash && last_sent.elapsed() < Duration::from_secs(2);
    if unchanged {
        std::thread::sleep(Duration::from_millis(10));
        return true;
    }
    if cur_hash == *last_hash {
        let mut ka = Vec::with_capacity(12);
        ka.extend_from_slice(&0u16.to_le_bytes());
        ka.extend_from_slice(&0u16.to_le_bytes());
        ka.extend_from_slice(&0u32.to_le_bytes());
        ka.extend_from_slice(&seq.to_le_bytes());
        *seq = seq.wrapping_add(1);
        *last_sent = Instant::now();
        return tx.blocking_send(ka).is_ok();
    }

    *last_hash = cur_hash;
    let out_w = ((w as f32 * scale).round() as usize).max(160).min(w);
    let out_h = ((h as f32 * scale).round() as usize).max(90).min(h);
    rgb_buf.resize(out_w * out_h * 3, 0);

    for dy in 0..out_h {
        let sy = (dy * h) / out_h;
        let row_off = sy * stride;
        let dst_row = dy * out_w * 3;
        for dx in 0..out_w {
            let sx = (dx * w) / out_w;
            let s_off = row_off + sx * 4;
            let d_off = dst_row + dx * 3;
            rgb_buf[d_off] = bgra[s_off + 2];
            rgb_buf[d_off + 1] = bgra[s_off + 1];
            rgb_buf[d_off + 2] = bgra[s_off];
        }
    }

    if let Some((cx, cy)) = cursor_pos {
        let rx = ((cx - disp_ox) as isize * out_w as isize / w as isize) as i32;
        let ry = ((cy - disp_oy) as isize * out_h as isize / h as isize) as i32;
        draw_cursor_on_rgb(rgb_buf, out_w, out_h, rx, ry);
    }

    jpg_buf.clear();
    let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut *jpg_buf, quality);
    if enc
        .encode(rgb_buf, out_w as u32, out_h as u32, image::ColorType::Rgb8)
        .is_err()
    {
        return true;
    }

    let mut nonce = [0u8; 12];
    nonce[0..4].copy_from_slice(&seq.to_le_bytes());
    chacha20_xor_in_place(stream_key, &nonce, jpg_buf);

    let mut pkt = Vec::with_capacity(12 + jpg_buf.len());
    pkt.extend_from_slice(&(out_w as u16).to_le_bytes());
    pkt.extend_from_slice(&(out_h as u16).to_le_bytes());
    pkt.extend_from_slice(&(jpg_buf.len() as u32).to_le_bytes());
    pkt.extend_from_slice(&seq.to_le_bytes());
    pkt.extend_from_slice(jpg_buf);
    *seq = seq.wrapping_add(1);
    *last_sent = Instant::now();
    tx.blocking_send(pkt).is_ok()
}

fn capture_loop(
    fps: u64,
    quality: u8,
    scale: f32,
    show_cursor: bool,
    stream_key: [u8; 32],
    tx: mpsc::Sender<Vec<u8>>,
    stop: Arc<AtomicBool>,
) {
    use scrap::{TraitCapturer, TraitPixelBuffer};
    let interval = Duration::from_millis((1000 / fps).max(10));
    let mut last_hash: u64 = 0;
    let mut last_sent = Instant::now() - Duration::from_secs(10);
    let mut seq: u32 = 1;
    let mut rgb_buf: Vec<u8> = Vec::new();
    let mut jpg_buf: Vec<u8> = Vec::new();

    while !stop.load(Ordering::SeqCst) {
        let target_cfg = Config::get_option("web-avi-target").trim().to_string();
        if target_cfg.starts_with("window:") {
            let mut cached_hwnd = 0usize;
            while !stop.load(Ordering::SeqCst) {
                if Config::get_option("web-avi-target").trim() != target_cfg {
                    break;
                }
                let frame_start = Instant::now();
                let hwnd = resolve_avi_window_hwnd(&target_cfg, &mut cached_hwnd);
                if hwnd != 0 {
                    if let Some((wx, wy, w, h, bgra)) =
                        crate::platform::capture_window_bitmap(hwnd, true)
                    {
                        let (cl, ct, cr, cb) = {
                            let (l, t, r, b) = resolve_avi_crop(&target_cfg);
                            clamp_avi_crop(w, h, l, t, r, b)
                        };
                        // Slice from the crop origin but keep the original stride so
                        // sampling, hash and cursor math all use cropped coordinates.
                        // Even-align the visible size for the H264 encoder path.
                        let cw = ((w - cl - cr) & !1).max(200);
                        let ch = ((h - ct - cb) & !1).max(200);
                        let stride = w * 4;
                        let crop_off = ct * stride + cl * 4;
                        let cropped = &bgra[crop_off..];
                        *DISPLAY_SIZE.lock().unwrap() = (cw as i32, ch as i32);
                        *CROP_ORIGIN.lock().unwrap() = (wx, wy, cl as i32, ct as i32);
                        if !encode_and_send_avi_frame(
                            cropped,
                            cw,
                            ch,
                            stride,
                            wx + cl as i32,
                            wy + ct as i32,
                            quality,
                            scale,
                            show_cursor,
                            &stream_key,
                            &mut last_hash,
                            &mut last_sent,
                            &mut seq,
                            &mut rgb_buf,
                            &mut jpg_buf,
                            &tx,
                        ) {
                            return;
                        }
                    } else {
                        cached_hwnd = 0;
                        std::thread::sleep(Duration::from_millis(200));
                    }
                } else {
                    std::thread::sleep(Duration::from_millis(300));
                }
                let elapsed = frame_start.elapsed();
                if elapsed < interval {
                    std::thread::sleep(interval - elapsed);
                }
            }
            continue;
        }

        let mut displays = match scrap::Display::all() {
            Ok(d) => d,
            Err(e) => {
                log::warn!("Web AVI Display::all failed: {}", e);
                return;
            }
        };
        if displays.is_empty() {
            log::warn!("Web AVI Display::all returned 0 displays");
            return;
        }
        let idx = if let Some(idx_str) = target_cfg.strip_prefix("display:") {
            idx_str
                .trim()
                .parse::<usize>()
                .unwrap_or(0)
                .min(displays.len().saturating_sub(1))
        } else {
            displays.iter().position(|d| d.is_primary()).unwrap_or(0)
        };
        let display = displays.remove(idx);
        let disp_w = display.width() as i32;
        let disp_h = display.height() as i32;
        let (disp_ox, disp_oy) = display.origin();
        *DISPLAY_SIZE.lock().unwrap() = (disp_w, disp_h);
        *CROP_ORIGIN.lock().unwrap() = (0, 0, 0, 0);

        let mut capturer = match scrap::Capturer::new(display) {
            Ok(c) => c,
            Err(e) => {
                log::warn!("Web AVI Capturer::new failed: {}", e);
                return;
            }
        };

        while !stop.load(Ordering::SeqCst) {
            if Config::get_option("web-avi-target").trim() != target_cfg {
                break;
            }
            let frame_start = Instant::now();
            match capturer.frame(interval) {
                Ok(frame) if frame.valid() => {
                    let scrap::Frame::PixelBuffer(pixbuf) = frame else {
                        continue;
                    };
                    let w = pixbuf.width();
                    let h = pixbuf.height();
                    let Some(&stride) = pixbuf.stride().first() else {
                        continue;
                    };
                    if w == 0 || h == 0 || stride < w * 4 {
                        continue;
                    }
                    let bgra = pixbuf.data();
                    if !encode_and_send_avi_frame(
                        bgra,
                        w,
                        h,
                        stride,
                        disp_ox,
                        disp_oy,
                        quality,
                        scale,
                        show_cursor,
                        &stream_key,
                        &mut last_hash,
                        &mut last_sent,
                        &mut seq,
                        &mut rgb_buf,
                        &mut jpg_buf,
                        &tx,
                    ) {
                        return;
                    }
                }
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(e) => {
                    log::warn!("Web AVI capture error: {}", e);
                    std::thread::sleep(Duration::from_millis(200));
                }
            }
            let elapsed = frame_start.elapsed();
            if elapsed < interval {
                std::thread::sleep(interval - elapsed);
            }
        }
    }
}

async fn handle_liveh264_path(mut stream: TcpStream, path: &str) -> std::io::Result<()> {
    let segs: Vec<&str> = path.trim_matches('/').split('/').collect();
    if segs.len() < 7 {
        return send_http_response(&mut stream, "400 Bad Request", "text/plain", b"Bad Request")
            .await;
    }
    let token = segs[1];
    let fps: u64 = segs[2].parse().unwrap_or(30).clamp(5, 60);
    let quality: u8 = segs[3].parse().unwrap_or(70).clamp(25, 95);
    handle_liveh264_params(stream, token, fps, quality).await
}

#[cfg(not(feature = "hwcodec"))]
async fn handle_liveh264_params(
    mut stream: TcpStream,
    _token: &str,
    _fps: u64,
    _quality: u8,
) -> std::io::Result<()> {
    // 构建未启用 hwcodec：前端收到非 200 会自动回退到 live.avi (JPEG)。
    send_http_response(
        &mut stream,
        "501 Not Implemented",
        "text/plain",
        b"H264 unavailable",
    )
    .await
}

/// H264 Annex-B video stream over the same AVI-disguised HTTP response.
/// Packet: [w:u16][h:u16][len:u32][seq:u32] + ChaCha20([flags:u8][annexb...]),
/// flags bit0 = keyframe. The browser muxes it to fMP4 and plays through MSE.
#[cfg(feature = "hwcodec")]
async fn handle_liveh264_params(
    mut stream: TcpStream,
    token: &str,
    fps: u64,
    quality: u8,
) -> std::io::Result<()> {
    let Some(stream_key) = get_session_key(token) else {
        return send_http_response(
            &mut stream,
            "401 Unauthorized",
            "text/plain",
            b"Unauthorized",
        )
        .await;
    };
    let Some(info) = HwRamEncoder::try_get(scrap::CodecFormat::H264) else {
        return send_http_response(
            &mut stream,
            "501 Not Implemented",
            "text/plain",
            b"H264 unavailable",
        )
        .await;
    };

    const MAX_ACTIVE_STREAMS: usize = 4;
    if ACTIVE_STREAMS.load(Ordering::SeqCst) >= MAX_ACTIVE_STREAMS {
        return send_http_response(
            &mut stream,
            "503 Service Unavailable",
            "text/plain",
            b"Too many active streams",
        )
        .await;
    }

    let header = concat!(
        "HTTP/1.1 200 OK\r\n",
        "Content-Type: video/x-msvideo\r\n",
        "Content-Length: 2147483647\r\n",
        "Accept-Ranges: bytes\r\n",
        "Cache-Control: no-cache, no-store, must-revalidate\r\n",
        "Connection: close\r\n\r\n"
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(AVI_MAGIC_HEADER).await?;

    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(4);
    let stop_flag = Arc::new(AtomicBool::new(false));
    let stop_clone = stop_flag.clone();

    ACTIVE_STREAMS.fetch_add(1, Ordering::SeqCst);
    std::thread::spawn(move || {
        capture_loop_h264(
            fps,
            quality,
            info.name,
            info.mc_name,
            stream_key,
            tx,
            stop_clone,
        );
    });

    let mut kick_check = tokio::time::interval(Duration::from_secs(1));
    loop {
        tokio::select! {
            pkt = rx.recv() => {
                let Some(pkt) = pkt else { break };
                if stream.write_all(&pkt).await.is_err() {
                    break;
                }
            }
            _ = kick_check.tick() => {
                if !is_session_still_valid(token) {
                    break;
                }
            }
            _ = tokio::time::sleep(Duration::from_secs(10)) => {
                break;
            }
        }
    }

    stop_flag.store(true, Ordering::SeqCst);
    ACTIVE_STREAMS.fetch_sub(1, Ordering::SeqCst);
    Ok(())
}

#[cfg(feature = "hwcodec")]
struct H264Pipe {
    enc: Option<HwRamEncoder>,
    name: String,
    mc_name: Option<String>,
    ratio: f32,
    gop: usize,
    yuv: Vec<u8>,
    enc_w: usize,
    enc_h: usize,
    have_frame: bool,
    seq: u32,
    started: Instant,
    stream_key: [u8; 32],
}

#[cfg(feature = "hwcodec")]
impl H264Pipe {
    /// Convert a new BGRA frame to YUV (re-creating the encoder on size change).
    fn push_bgra(&mut self, bgra: &[u8], w: usize, h: usize, stride: usize) -> bool {
        let ew = (w + 1) & !1;
        let eh = (h + 1) & !1;
        if self.enc.is_none() || self.enc_w != ew || self.enc_h != eh {
            let cfg = EncoderCfg::HWRAM(HwRamEncoderConfig {
                name: self.name.clone(),
                mc_name: self.mc_name.clone(),
                width: ew,
                height: eh,
                quality: self.ratio,
                keyframe_interval: Some(self.gop),
            });
            match HwRamEncoder::new(cfg, false) {
                Ok(e) => {
                    self.enc = Some(e);
                    self.enc_w = ew;
                    self.enc_h = eh;
                }
                Err(e) => {
                    log::warn!("Web H264 encoder create failed: {}", e);
                    return false;
                }
            }
        }
        let Some(enc) = self.enc.as_ref() else {
            return false;
        };
        let fmt = enc.yuvfmt();
        if let Err(e) = scrap::convert_bgra_to_yuv(bgra, stride, w, h, &fmt, &mut self.yuv) {
            log::warn!("Web H264 yuv convert failed: {}", e);
            return false;
        }
        self.have_frame = true;
        true
    }

    /// Encode the latest YUV frame and push the packets. Returns false when the
    /// receiver is gone.
    fn emit(&mut self, tx: &mpsc::Sender<Vec<u8>>) -> bool {
        if !self.have_frame {
            return true;
        }
        let Some(enc) = self.enc.as_mut() else {
            return true;
        };
        let ms = self.started.elapsed().as_millis() as i64;
        let frames = match enc.encode(&self.yuv, ms) {
            Ok(v) => v,
            Err(_) => return true,
        };
        for f in frames {
            let mut payload = Vec::with_capacity(1 + f.data.len());
            payload.push(if f.key == 1 { 1u8 } else { 0u8 });
            payload.extend_from_slice(&f.data);
            let mut nonce = [0u8; 12];
            nonce[0..4].copy_from_slice(&self.seq.to_le_bytes());
            chacha20_xor_in_place(&self.stream_key, &nonce, &mut payload);
            let mut pkt = Vec::with_capacity(12 + payload.len());
            pkt.extend_from_slice(&(self.enc_w as u16).to_le_bytes());
            pkt.extend_from_slice(&(self.enc_h as u16).to_le_bytes());
            pkt.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            pkt.extend_from_slice(&self.seq.to_le_bytes());
            pkt.extend_from_slice(&payload);
            self.seq = self.seq.wrapping_add(1);
            if tx.blocking_send(pkt).is_err() {
                return false;
            }
        }
        true
    }
}

#[cfg(feature = "hwcodec")]
fn capture_loop_h264(
    fps: u64,
    quality: u8,
    name: String,
    mc_name: Option<String>,
    stream_key: [u8; 32],
    tx: mpsc::Sender<Vec<u8>>,
    stop: Arc<AtomicBool>,
) {
    use scrap::{TraitCapturer, TraitPixelBuffer};
    let interval = Duration::from_millis((1000 / fps).max(10));
    let mut pipe = H264Pipe {
        enc: None,
        name,
        mc_name,
        ratio: (quality as f32 / 100.0).clamp(0.25, 1.0),
        gop: (fps as usize) * 4,
        yuv: Vec::new(),
        enc_w: 0,
        enc_h: 0,
        have_frame: false,
        seq: 1,
        started: Instant::now(),
        stream_key,
    };

    while !stop.load(Ordering::SeqCst) {
        let target_cfg = Config::get_option("web-avi-target").trim().to_string();
        if target_cfg.starts_with("window:") {
            let mut cached_hwnd = 0usize;
            while !stop.load(Ordering::SeqCst) {
                if Config::get_option("web-avi-target").trim() != target_cfg {
                    break;
                }
                let frame_start = Instant::now();
                let hwnd = resolve_avi_window_hwnd(&target_cfg, &mut cached_hwnd);
                if hwnd != 0 {
                    if let Some((wx, wy, w, h, bgra)) =
                        crate::platform::capture_window_bitmap(hwnd, true)
                    {
                        let (cl, ct, cr, cb) = {
                            let (l, t, r, b) = resolve_avi_crop(&target_cfg);
                            clamp_avi_crop(w, h, l, t, r, b)
                        };
                        let cw = ((w - cl - cr) & !1).max(200);
                        let ch = ((h - ct - cb) & !1).max(200);
                        let stride = w * 4;
                        let cropped = &bgra[ct * stride + cl * 4..];
                        *DISPLAY_SIZE.lock().unwrap() = (cw as i32, ch as i32);
                        *CROP_ORIGIN.lock().unwrap() = (wx, wy, cl as i32, ct as i32);
                        if !pipe.push_bgra(cropped, cw, ch, stride) {
                            return;
                        }
                        if !pipe.emit(&tx) {
                            return;
                        }
                    } else {
                        cached_hwnd = 0;
                        std::thread::sleep(Duration::from_millis(200));
                    }
                } else {
                    std::thread::sleep(Duration::from_millis(300));
                }
                let elapsed = frame_start.elapsed();
                if elapsed < interval {
                    std::thread::sleep(interval - elapsed);
                }
            }
            continue;
        }

        let mut displays = match scrap::Display::all() {
            Ok(d) => d,
            Err(e) => {
                log::warn!("Web H264 Display::all failed: {}", e);
                return;
            }
        };
        if displays.is_empty() {
            log::warn!("Web H264 Display::all returned 0 displays");
            return;
        }
        let idx = if let Some(idx_str) = target_cfg.strip_prefix("display:") {
            idx_str
                .trim()
                .parse::<usize>()
                .unwrap_or(0)
                .min(displays.len().saturating_sub(1))
        } else {
            displays.iter().position(|d| d.is_primary()).unwrap_or(0)
        };
        let display = displays.remove(idx);
        *DISPLAY_SIZE.lock().unwrap() = (display.width() as i32, display.height() as i32);
        *CROP_ORIGIN.lock().unwrap() = (0, 0, 0, 0);

        let mut capturer = match scrap::Capturer::new(display) {
            Ok(c) => c,
            Err(e) => {
                log::warn!("Web H264 Capturer::new failed: {}", e);
                return;
            }
        };

        while !stop.load(Ordering::SeqCst) {
            if Config::get_option("web-avi-target").trim() != target_cfg {
                break;
            }
            let frame_start = Instant::now();
            match capturer.frame(interval) {
                Ok(frame) if frame.valid() => {
                    if let scrap::Frame::PixelBuffer(pixbuf) = frame {
                        let w = pixbuf.width();
                        let h = pixbuf.height();
                        if let Some(&stride) = pixbuf.stride().first() {
                            if w > 0 && h > 0 && stride >= w * 4 {
                                if !pipe.push_bgra(pixbuf.data(), w, h, stride) {
                                    return;
                                }
                            }
                        }
                    }
                }
                Ok(_) => {}
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
                Err(e) => {
                    log::warn!("Web H264 capture error: {}", e);
                    std::thread::sleep(Duration::from_millis(200));
                }
            }
            // 静止画面也按固定帧率重复编码上一帧(体积极小的 P 帧)，
            // 让浏览器 MSE 时间轴连续，不出现间隙卡住。
            if !pipe.emit(&tx) {
                return;
            }
            let elapsed = frame_start.elapsed();
            if elapsed < interval {
                std::thread::sleep(interval - elapsed);
            }
        }
    }
}

enum InputAuth {
    Ok([u8; 32]),
    Unauthorized,
    Replay,
}

fn authorize_input(token: &str, seq: u32) -> InputAuth {
    let mut sessions = WEB_SESSIONS.lock().unwrap();
    match sessions.get_mut(token) {
        None => InputAuth::Unauthorized,
        Some(s) if seq <= s.last_input_seq => InputAuth::Replay,
        Some(s) => {
            s.last_input_seq = seq;
            s.last_active = Instant::now();
            InputAuth::Ok(s.stream_key)
        }
    }
}

/// Decrypt one input frame (`[seq:u32][ciphertext]`) and dispatch it.
fn process_input_frame(stream_key: &[u8; 32], seq: u32, cipher: &[u8]) -> bool {
    let mut plain = cipher.to_vec();
    let mut nonce = [0u8; 12];
    nonce[0..4].copy_from_slice(&seq.to_le_bytes());
    nonce[11] = 0x5A;
    chacha20_xor_in_place(stream_key, &nonce, &mut plain);

    let Ok(val) = serde_json::from_slice::<serde_json::Value>(&plain) else {
        return false;
    };
    dispatch_web_input(&val);
    true
}

async fn handle_input(stream: &mut TcpStream, query: &str, body: &[u8]) -> std::io::Result<()> {
    let token = parse_query_param(query, "token").unwrap_or("");
    if body.len() < 4 {
        return send_http_response(stream, "400 Bad Request", "text/plain", b"Bad input").await;
    }
    let seq = u32::from_le_bytes([body[0], body[1], body[2], body[3]]);

    let stream_key = match authorize_input(token, seq) {
        InputAuth::Ok(k) => k,
        InputAuth::Unauthorized => {
            return send_http_response(stream, "401 Unauthorized", "text/plain", b"Unauthorized")
                .await;
        }
        InputAuth::Replay => {
            return send_http_response(stream, "403 Forbidden", "text/plain", b"Replay").await;
        }
    };

    if !process_input_frame(&stream_key, seq, &body[4..]) {
        return send_http_response(stream, "400 Bad Request", "text/plain", b"Bad JSON").await;
    }

    send_http_response(stream, "200 OK", "application/json", br#"{"ok":true}"#).await
}

#[derive(PartialEq)]
enum ChunkState {
    Size,
    Data,
    Trailer,
}

/// Incremental HTTP chunked-body decoder. Also falls back to raw passthrough
/// when the body is not chunked, so both fetch streaming and plain POST work.
struct ChunkDecoder {
    raw: Vec<u8>,
    state: ChunkState,
    chunk_len: usize,
    raw_mode: Option<bool>,
}

impl ChunkDecoder {
    fn new() -> Self {
        Self {
            raw: Vec::new(),
            state: ChunkState::Size,
            chunk_len: 0,
            raw_mode: None,
        }
    }

    fn feed(&mut self, bytes: &[u8], out: &mut Vec<u8>) {
        self.raw.extend_from_slice(bytes);
        loop {
            if self.raw_mode == Some(true) {
                out.append(&mut self.raw);
                return;
            }
            match self.state {
                ChunkState::Size => {
                    let Some(pos) = self.raw.windows(2).position(|w| w == b"\r\n") else {
                        return;
                    };
                    let line = String::from_utf8_lossy(&self.raw[..pos]);
                    let hex = line.split(';').next().unwrap_or("").trim();
                    match usize::from_str_radix(hex, 16) {
                        Ok(n) => {
                            if self.raw_mode.is_none() {
                                self.raw_mode = Some(false);
                            }
                            self.raw.drain(..pos + 2);
                            self.chunk_len = n;
                            self.state = if n == 0 {
                                ChunkState::Trailer
                            } else {
                                ChunkState::Data
                            };
                        }
                        Err(_) => {
                            self.raw_mode = Some(true);
                            out.append(&mut self.raw);
                            return;
                        }
                    }
                }
                ChunkState::Data => {
                    if self.raw.len() < self.chunk_len + 2 {
                        return;
                    }
                    out.extend_from_slice(&self.raw[..self.chunk_len]);
                    self.raw.drain(..self.chunk_len + 2);
                    self.state = ChunkState::Size;
                }
                ChunkState::Trailer => {
                    if self.raw.len() < 2 {
                        return;
                    }
                    if &self.raw[..2] == b"\r\n" {
                        self.raw.drain(..2);
                    }
                    return;
                }
            }
        }
    }
}

/// Long-lived input channel. The client POSTs with a fetch streaming body
/// (`Transfer-Encoding: chunked`), and streams frames of
/// `[seq:u32][len:u32][ciphertext]` continuously. This avoids a fresh
/// HTTP/TCP handshake for every mouse/key event.
async fn handle_input_stream(
    mut stream: TcpStream,
    query: &str,
    prefix: Vec<u8>,
) -> std::io::Result<()> {
    let token = parse_query_param(query, "token").unwrap_or("");
    let mut decoder = ChunkDecoder::new();
    let mut buf = Vec::new();
    decoder.feed(&prefix, &mut buf);
    let mut tmp = [0u8; 4096];

    // Read one frame from the decoded byte stream.
    async fn next_frame(
        buf: &mut Vec<u8>,
        decoder: &mut ChunkDecoder,
        stream: &mut TcpStream,
        tmp: &mut [u8],
    ) -> std::io::Result<Option<(u32, Vec<u8>)>> {
        loop {
            if buf.len() >= 8 {
                let seq = u32::from_le_bytes([buf[0], buf[1], buf[2], buf[3]]);
                let len = u32::from_le_bytes([buf[4], buf[5], buf[6], buf[7]]) as usize;
                if len == 0 || len > 65536 {
                    return Ok(None);
                }
                if buf.len() >= 8 + len {
                    let cipher = buf[8..8 + len].to_vec();
                    buf.drain(..8 + len);
                    return Ok(Some((seq, cipher)));
                }
            }
            let n = stream.read(tmp).await?;
            if n == 0 {
                return Ok(None);
            }
            decoder.feed(&tmp[..n], buf);
        }
    }

    // Wait for the first valid frame to authorize the session.
    let stream_key = loop {
        let Some((seq, cipher)) = next_frame(&mut buf, &mut decoder, &mut stream, &mut tmp).await?
        else {
            return Ok(());
        };
        match authorize_input(token, seq) {
            InputAuth::Ok(k) => {
                process_input_frame(&k, seq, &cipher);
                break k;
            }
            InputAuth::Replay => continue,
            InputAuth::Unauthorized => {
                return send_http_response(
                    &mut stream,
                    "401 Unauthorized",
                    "text/plain",
                    b"Unauthorized",
                )
                .await;
            }
        }
    };

    // Send the HTTP response once; the connection stays open for streaming.
    let resp = b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: keep-alive\r\n\r\n";
    stream.write_all(resp).await?;
    stream.flush().await?;

    while let Some((seq, cipher)) = next_frame(&mut buf, &mut decoder, &mut stream, &mut tmp).await? {
        if seq == 0 {
            // Heartbeat keeps the session active without dispatching input.
            if let Ok(mut sessions) = WEB_SESSIONS.lock() {
                if let Some(s) = sessions.get_mut(token) {
                    s.last_active = Instant::now();
                }
            }
            continue;
        }
        match authorize_input(token, seq) {
            InputAuth::Ok(_) => {
                process_input_frame(&stream_key, seq, &cipher);
            }
            _ => {}
        }
    }
    Ok(())
}

fn web_input_point(
    val: &serde_json::Value,
    dw: i32,
    dh: i32,
    ox: i32,
    oy: i32,
    crop_l: i32,
    crop_t: i32,
) -> Option<(i32, i32)> {
    if dw <= 0 || dh <= 0 {
        return None;
    }
    let nx = val.get("x")?.as_f64()?;
    let ny = val.get("y")?.as_f64()?;
    if !nx.is_finite() || !ny.is_finite() {
        return None;
    }
    let left = ox as i64 + crop_l as i64;
    let top = oy as i64 + crop_t as i64;
    let right = left + dw as i64 - 1;
    let bottom = top + dh as i64 - 1;
    let px = left + (nx.clamp(0.0, 1.0) * dw as f64).round() as i64;
    let py = top + (ny.clamp(0.0, 1.0) * dh as f64).round() as i64;
    Some((
        px.clamp(left, right) as i32,
        py.clamp(top, bottom) as i32,
    ))
}

fn web_click_allowed() -> bool {
    let spec = Config::get_option("web-avi-target");
    let spec = spec.trim();
    if !spec.starts_with("window:") {
        return true;
    }
    let rest = spec.strip_prefix("window:").unwrap_or("").trim();
    let mut hwnd = rest
        .split('|')
        .next()
        .unwrap_or("")
        .trim()
        .parse::<usize>()
        .unwrap_or(0);
    if hwnd == 0 {
        let mut cached_hwnd = 0;
        hwnd = resolve_avi_window_hwnd(spec, &mut cached_hwnd);
    }
    if hwnd == 0 {
        return false;
    }
    crate::platform::is_app_window_foreground(hwnd)
}

fn dispatch_web_input(val: &serde_json::Value) {
    let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    let (dw, dh) = *DISPLAY_SIZE.lock().unwrap();
    let (ox, oy, crop_l, crop_t) = *CROP_ORIGIN.lock().unwrap();
    let point = web_input_point(val, dw, dh, ox, oy, crop_l, crop_t);

    match typ {
        "move_rel" => {
            let dx = val.get("dx").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
            let dy = val.get("dy").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
            if dx != 0 || dy != 0 {
                let mut evt = MouseEvent::new();
                evt.mask = MOUSE_TYPE_MOVE_RELATIVE;
                evt.x = dx.clamp(-2000, 2000);
                evt.y = dy.clamp(-2000, 2000);
                handle_mouse(&evt, 0, "web".to_owned(), 0, true, false);
            }
        }
        "move" | "down" | "up" => {
            if let Some((px, py)) = point {
                if typ == "down" && !web_click_allowed() {
                    return;
                }
                if typ == "move" || typ == "down" {
                    let mut move_evt = MouseEvent::new();
                    move_evt.mask = MOUSE_TYPE_MOVE;
                    move_evt.x = px;
                    move_evt.y = py;
                    handle_mouse(&move_evt, 0, "web".to_owned(), 0, true, false);
                }
                if typ == "down" || typ == "up" {
                    let btn = match val.get("button").and_then(|v| v.as_str()).unwrap_or("left") {
                        "right" => MOUSE_BUTTON_RIGHT,
                        "middle" => MOUSE_BUTTON_WHEEL,
                        _ => MOUSE_BUTTON_LEFT,
                    };
                    let mask = if typ == "down" {
                        (btn << 3) | MOUSE_TYPE_DOWN
                    } else {
                        (btn << 3) | MOUSE_TYPE_UP
                    };
                    let mut evt = MouseEvent::new();
                    evt.mask = mask;
                    handle_mouse(&evt, 0, "web".to_owned(), 0, true, false);
                }
            }
        }
        "click" => {
            // Local-cursor mode: move to the clicked position, then click once.
            if let Some((px, py)) = point {
                if !web_click_allowed() {
                    return;
                }
                let btn = match val.get("button").and_then(|v| v.as_str()).unwrap_or("left") {
                    "right" => MOUSE_BUTTON_RIGHT,
                    "middle" => MOUSE_BUTTON_WHEEL,
                    _ => MOUSE_BUTTON_LEFT,
                };
                // Run on a dedicated thread so we can insert real delays between
                // move/down/up. A zero-gap down+up is misread by some UI (e.g. the
                // Start menu) as a double toggle -> opens then instantly closes.
                std::thread::spawn(move || {
                    let mut move_evt = MouseEvent::new();
                    move_evt.mask = MOUSE_TYPE_MOVE;
                    move_evt.x = px;
                    move_evt.y = py;
                    handle_mouse(&move_evt, 0, "web".to_owned(), 0, true, false);
                    std::thread::sleep(std::time::Duration::from_millis(20));
                    let mut down_evt = MouseEvent::new();
                    down_evt.mask = (btn << 3) | MOUSE_TYPE_DOWN;
                    handle_mouse(&down_evt, 0, "web".to_owned(), 0, true, false);
                    std::thread::sleep(std::time::Duration::from_millis(30));
                    let mut up_evt = MouseEvent::new();
                    up_evt.mask = (btn << 3) | MOUSE_TYPE_UP;
                    handle_mouse(&up_evt, 0, "web".to_owned(), 0, true, false);
                });
            }
        }
        "wheel" => {
            let dx = val.get("dx").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
            let dy = val.get("dy").and_then(|v| v.as_i64()).unwrap_or(0) as i32;
            let mut evt = MouseEvent::new();
            evt.mask = MOUSE_TYPE_WHEEL;
            evt.x = dx.clamp(-120, 120);
            evt.y = dy.clamp(-120, 120);
            handle_mouse(&evt, 0, "web".to_owned(), 0, true, false);
        }
        "text" => {
            if let Some(txt) = val.get("text").and_then(|v| v.as_str()) {
                for ch in txt.chars() {
                    let mut evt = KeyEvent::new();
                    evt.press = true;
                    evt.set_unicode(ch as u32);
                    handle_key(&evt);
                }
            }
        }
        "key" => {
            let code = val.get("code").and_then(|v| v.as_str()).unwrap_or("");
            let key = val.get("key").and_then(|v| v.as_str()).unwrap_or("");
            let down = val.get("down").and_then(|v| v.as_bool()).unwrap_or(false);
            let mut evt = KeyEvent::new();
            evt.down = down;
            if let Some(ck) = map_dom_control_key(code) {
                evt.set_control_key(ck);
                handle_key(&evt);
            } else if key.chars().count() == 1 {
                if let Some(ch) = key.chars().next() {
                    evt.set_chr(ch as u32);
                    handle_key(&evt);
                }
            }
        }
        _ => {}
    }
}

fn map_dom_control_key(code: &str) -> Option<ControlKey> {
    Some(match code {
        "Escape" => ControlKey::Escape,
        "Enter" | "NumpadEnter" => ControlKey::Return,
        "Backspace" => ControlKey::Backspace,
        "Tab" => ControlKey::Tab,
        "Space" => ControlKey::Space,
        "Delete" => ControlKey::Delete,
        "Insert" => ControlKey::Insert,
        "Home" => ControlKey::Home,
        "End" => ControlKey::End,
        "PageUp" => ControlKey::PageUp,
        "PageDown" => ControlKey::PageDown,
        "ArrowUp" => ControlKey::UpArrow,
        "ArrowDown" => ControlKey::DownArrow,
        "ArrowLeft" => ControlKey::LeftArrow,
        "ArrowRight" => ControlKey::RightArrow,
        "ShiftLeft" => ControlKey::Shift,
        "ShiftRight" => ControlKey::RShift,
        "ControlLeft" => ControlKey::Control,
        "ControlRight" => ControlKey::RControl,
        "AltLeft" => ControlKey::Alt,
        "AltRight" => ControlKey::RAlt,
        "MetaLeft" => ControlKey::Meta,
        "MetaRight" => ControlKey::RWin,
        "CapsLock" => ControlKey::CapsLock,
        "F1" => ControlKey::F1,
        "F2" => ControlKey::F2,
        "F3" => ControlKey::F3,
        "F4" => ControlKey::F4,
        "F5" => ControlKey::F5,
        "F6" => ControlKey::F6,
        "F7" => ControlKey::F7,
        "F8" => ControlKey::F8,
        "F9" => ControlKey::F9,
        "F10" => ControlKey::F10,
        "F11" => ControlKey::F11,
        "F12" => ControlKey::F12,
        _ => return None,
    })
}
