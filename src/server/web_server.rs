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
    config::{Config, LocalConfig},
    log,
    message_proto::{message, ControlKey, KeyEvent, MouseEvent},
    rand::{self, RngCore},
    sodiumoxide::utils::memcmp,
    tokio::{
        self,
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpStream},
        sync::mpsc,
    },
};
use sha2::{Digest, Sha256};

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
}

struct PendingWebLogin {
    stream_key: [u8; 32],
    cm_id: i32,
    created_at: Instant,
    totp_ok: bool,
    client: String,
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
    static ref DISPLAY_SIZE: Mutex<(i32, i32)> = Mutex::new((1920, 1080));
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
            WEB_SESSIONS.lock().unwrap().insert(
                token.clone(),
                WebSession {
                    stream_key: p.stream_key,
                    last_active: Instant::now(),
                    last_input_seq: 0,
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

/// Starts the built-in HTTP `.avi` Web Remote Desktop & tunnel server once.
pub fn start_web_avi_server(server: crate::server::ServerPtr) {
    STARTED.call_once(|| {
        tokio::spawn(async move {
            loop {
                let port = current_web_avi_port();
                let addr = SocketAddr::from(([0, 0, 0, 0], port));
                let listener = match TcpListener::bind(addr).await {
                    Ok(l) => {
                        log::info!("Web AVI server listening on http://0.0.0.0:{}", port);
                        l
                    }
                    Err(e) => {
                        log::warn!("Failed to bind Web AVI server on {}: {}", addr, e);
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
        let mut content_length: usize = 0;
        for line in lines {
            if let Some((k, v)) = line.split_once(':') {
                if k.trim().eq_ignore_ascii_case("content-length") {
                    content_length = v.trim().parse().unwrap_or(0);
                }
            }
        }
        return handle_tunnel_up_keepalive(
            server,
            stream,
            peer,
            sid,
            first_seq,
            buf[header_end..].to_vec(),
            content_length,
        )
        .await;
    }

    let mut content_length: usize = 0;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                content_length = v.trim().parse().unwrap_or(0);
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
        ("POST", "/api/auth") => handle_auth(&mut stream, &body).await,
        ("POST", "/api/verify_2fa") => handle_verify_2fa(&mut stream, &body).await,
        ("GET", "/api/auth_status") => handle_auth_status(&mut stream, query).await,
        ("GET", "/live.avi") => handle_live_avi(stream, query).await,
        ("GET", p) if p.starts_with("/s/") && p.ends_with("/live.avi") => {
            handle_live_avi_path(stream, p).await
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
    server: crate::server::ServerPtr,
    mut up_stream: TcpStream,
    peer: SocketAddr,
    sid: String,
    first_seq: u64,
    first_buf: Vec<u8>,
    first_content_len: usize,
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

async fn handle_auth(stream: &mut TcpStream, body: &[u8]) -> std::io::Result<()> {
    #[derive(serde::Deserialize)]
    struct AuthReq {
        nonce: String,
        proof: String,
        #[serde(default)]
        totp: String,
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
        return send_http_response(
            stream,
            "401 Unauthorized",
            "application/json",
            br#"{"ok":false,"error":"wrong password"}"#,
        )
        .await;
    }

    let peer = stream
        .peer_addr()
        .map(|a| a.to_string())
        .unwrap_or_default();
    let client = web_client_key(&peer);

    // Password + 2FA entered together. If both match, open directly (no CM
    // approval). Otherwise (password only, or correct password with wrong
    // 2FA) fall back to requiring approval on the controlled side.
    let has_2fa = crate::auth_2fa::get_2fa(None).is_some();
    let mut fully_authed = false;
    if has_2fa && !req.totp.trim().is_empty() {
        if let Some(totp) = crate::auth_2fa::get_2fa(None) {
            if totp.check_current(req.totp.trim()).unwrap_or(false) {
                fully_authed = true;
                trust_web_2fa(&client);
            }
        }
    }

    let mut sk_hasher = Sha256::new();
    sk_hasher.update(&stored_h1);
    sk_hasher.update(req.nonce.as_bytes());
    let mut stream_key = [0u8; 32];
    stream_key.copy_from_slice(&sk_hasher.finalize());

    let mut tok_raw = [0u8; 16];
    rand::thread_rng().fill_bytes(&mut tok_raw);
    let token = to_hex(&tok_raw);

    if fully_authed {
        // Strong credentials verified in one step: establish the session now.
        WEB_SESSIONS.lock().unwrap().insert(
            token.clone(),
            WebSession {
                stream_key,
                last_active: Instant::now(),
                last_input_seq: 0,
            },
        );
    } else {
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
                client: client.clone(),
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
    })
    .to_string();
    send_http_response(stream, "200 OK", "application/json", resp.as_bytes()).await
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
            .filter(|(_, p)| now.duration_since(p.created_at) >= Duration::from_secs(120))
            .filter(|(_, p)| p.cm_id > 0)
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
        pending.retain(|_, p| now.duration_since(p.created_at) < Duration::from_secs(120));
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
    let resp = serde_json::json!({ "status": status }).to_string();
    send_http_response(stream, "200 OK", "application/json", resp.as_bytes()).await
}

fn get_session_key(token: &str) -> Option<[u8; 32]> {
    let mut sessions = WEB_SESSIONS.lock().unwrap();
    if let Some(s) = sessions.get_mut(token) {
        s.last_active = Instant::now();
        return Some(s.stream_key);
    }
    None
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

    loop {
        tokio::select! {
            pkt = rx.recv() => {
                let Some(pkt) = pkt else { break };
                if stream.write_all(&pkt).await.is_err() {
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

    let (tx, mut rx) = mpsc::channel::<Vec<u8>>(16);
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
                    if tx.blocking_send(pkt).is_err() {
                        break;
                    }
                }
                _ => {}
            }
        }
    });

    loop {
        tokio::select! {
            pkt = rx.recv() => {
                let Some(pkt) = pkt else { break };
                if stream.write_all(&pkt).await.is_err() {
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
    let idx = displays.iter().position(|d| d.is_primary()).unwrap_or(0);
    let display = displays.remove(idx);
    let disp_w = display.width() as i32;
    let disp_h = display.height() as i32;
    let (disp_ox, disp_oy) = display.origin();
    *DISPLAY_SIZE.lock().unwrap() = (disp_w, disp_h);

    let mut capturer = match scrap::Capturer::new(display) {
        Ok(c) => c,
        Err(e) => {
            log::warn!("Web AVI Capturer::new failed: {}", e);
            return;
        }
    };

    let interval = Duration::from_millis((1000 / fps).max(10));
    let mut last_hash: u64 = 0;
    let mut last_sent = Instant::now() - Duration::from_secs(10);
    let mut seq: u32 = 1;
    let mut rgb_buf: Vec<u8> = Vec::new();
    let mut jpg_buf: Vec<u8> = Vec::new();

    while !stop.load(Ordering::SeqCst) {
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
                let cursor_pos = if show_cursor { crate::get_cursor_pos() } else { None };
                let mut cur_hash = fast_sample_hash(bgra);
                if let Some((cx, cy)) = cursor_pos {
                    cur_hash ^= ((cx as u64) << 32) ^ (cy as u64 & 0xffff_ffff);
                }
                let unchanged = cur_hash == last_hash && last_sent.elapsed() < Duration::from_secs(2);
                if unchanged {
                    std::thread::sleep(Duration::from_millis(10));
                    continue;
                }
                if cur_hash == last_hash {
                    // Send keepalive packet
                    let mut ka = Vec::with_capacity(12);
                    ka.extend_from_slice(&0u16.to_le_bytes());
                    ka.extend_from_slice(&0u16.to_le_bytes());
                    ka.extend_from_slice(&0u32.to_le_bytes());
                    ka.extend_from_slice(&seq.to_le_bytes());
                    seq = seq.wrapping_add(1);
                    last_sent = Instant::now();
                    if tx.blocking_send(ka).is_err() {
                        break;
                    }
                    continue;
                }

                last_hash = cur_hash;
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
                    draw_cursor_on_rgb(&mut rgb_buf, out_w, out_h, rx, ry);
                }

                jpg_buf.clear();
                let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut jpg_buf, quality);
                if enc
                    .encode(&rgb_buf, out_w as u32, out_h as u32, image::ColorType::Rgb8)
                    .is_err()
                {
                    continue;
                }

                let mut nonce = [0u8; 12];
                nonce[0..4].copy_from_slice(&seq.to_le_bytes());
                chacha20_xor_in_place(&stream_key, &nonce, &mut jpg_buf);

                let mut pkt = Vec::with_capacity(12 + jpg_buf.len());
                pkt.extend_from_slice(&(out_w as u16).to_le_bytes());
                pkt.extend_from_slice(&(out_h as u16).to_le_bytes());
                pkt.extend_from_slice(&(jpg_buf.len() as u32).to_le_bytes());
                pkt.extend_from_slice(&seq.to_le_bytes());
                pkt.extend_from_slice(&jpg_buf);
                seq = seq.wrapping_add(1);
                last_sent = Instant::now();

                if tx.blocking_send(pkt).is_err() {
                    break;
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

fn dispatch_web_input(val: &serde_json::Value) {
    let typ = val.get("type").and_then(|v| v.as_str()).unwrap_or("");
    let (dw, dh) = *DISPLAY_SIZE.lock().unwrap();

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
            if let (Some(nx), Some(ny)) = (
                val.get("x").and_then(|v| v.as_f64()),
                val.get("y").and_then(|v| v.as_f64()),
            ) {
                let px = (nx.clamp(0.0, 1.0) * dw as f64).round() as i32;
                let py = (ny.clamp(0.0, 1.0) * dh as f64).round() as i32;
                if typ == "move" || typ == "down" {
                    let mut move_evt = MouseEvent::new();
                    move_evt.mask = MOUSE_TYPE_MOVE;
                    move_evt.x = px;
                    move_evt.y = py;
                    handle_mouse(&move_evt, 0, "web".to_owned(), 0, true, false);
                }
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
        "click" => {
            // Local-cursor mode: move to the clicked position, then click once.
            if let (Some(nx), Some(ny)) = (
                val.get("x").and_then(|v| v.as_f64()),
                val.get("y").and_then(|v| v.as_f64()),
            ) {
                let px = (nx.clamp(0.0, 1.0) * dw as f64).round() as i32;
                let py = (ny.clamp(0.0, 1.0) * dh as f64).round() as i32;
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
