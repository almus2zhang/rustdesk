use std::{
    net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, ToSocketAddrs},
    time::Duration,
};

use hbb_common::{
    config::{option2bool, Config, RENDEZVOUS_PORT},
    log,
    tokio::{
        self,
        io::{AsyncReadExt, AsyncWriteExt},
        net::{TcpListener, TcpSocket, TcpStream, UdpSocket},
    },
};
use serde::{Deserialize, Serialize};

pub const OPTION_STUN_ENABLED: &str = "stun-enabled";
pub const OPTION_STUN_SERVERS: &str = "stun-servers";
pub const OPTION_STUN_WEBHOOK_ENABLED: &str = "stun-webhook-enabled";
pub const OPTION_STUN_WEBHOOK_METHOD: &str = "stun-webhook-method";
pub const OPTION_STUN_WEBHOOK_URL: &str = "stun-webhook-url";
pub const OPTION_STUN_WEBHOOK_BODY: &str = "stun-webhook-body";
pub const OPTION_STUN_RUNTIME_STATUS: &str = "stun-runtime-status";
pub const OPTION_STUN_REFRESH_NONCE: &str = "stun-refresh-nonce";
const OPTION_DIRECT_ACCESS_PORT: &str = "direct-access-port";

pub async fn listen_any_reusable(port: u16) -> hbb_common::ResultType<TcpListener> {
    let sock = TcpSocket::new_v4()?;
    sock.set_reuseaddr(true)?;
    #[cfg(unix)]
    sock.set_reuseport(true)?;
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), port);
    sock.bind(addr)?;
    Ok(sock.listen(128)?)
}

pub const DEFAULT_STUN_SERVERS: &str = "\
stun.hitv.com:3478\n\
stun.miwifi.com:3479\n\
stun.douyucdn.cn:18000\n\
stun.nextcloud.com:3478\n\
fwa.lifesizecloud.com:3478\n\
stun.isp.net.au:3478\n\
stun.freeswitch.org:3478\n\
stun.voip.blackberry.com:3478\n\
stun.stunprotocol.org:3478\n\
stun.sipnet.com:3478\n\
stun.radiojar.com:3478\n\
stun.sonetel.com:3478\n\
stun.voipgate.com:3478";

const STUN_MAGIC_COOKIE: u32 = 0x2112_A442;
const STUN_BINDING_REQUEST: u16 = 0x0001;
const STUN_BINDING_RESPONSE: u16 = 0x0101;
const STUN_ATTR_MAPPED_ADDRESS: u16 = 0x0001;
const STUN_ATTR_XOR_MAPPED_ADDRESS: u16 = 0x0020;

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct StunRuntimeStatus {
    pub enabled: bool,
    pub state: String,
    pub public_ip: String,
    pub public_port: u16,
    pub local_port: u16,
    pub stun_server: String,
    pub protocol: String,
    #[serde(default)]
    pub nat_type: String,
    pub webhook_status: String,
    pub webhook_time: String,
    pub error: String,
}

fn get_local_direct_port() -> u16 {
    let p = Config::get_option(OPTION_DIRECT_ACCESS_PORT)
        .trim()
        .parse::<i32>()
        .unwrap_or(0);
    if p > 0 && p <= 65535 {
        p as u16
    } else {
        (RENDEZVOUS_PORT + 2) as u16
    }
}

fn parse_stun_servers() -> Vec<String> {
    let raw = Config::get_option(OPTION_STUN_SERVERS);
    let src = if raw.trim().is_empty() {
        DEFAULT_STUN_SERVERS
    } else {
        raw.as_str()
    };
    let mut seen = std::collections::HashSet::new();
    let mut out = Vec::new();
    for line in src.split(|c| c == '\n' || c == '\r' || c == ',' || c == ';') {
        let s = line.trim();
        if s.is_empty() {
            continue;
        }
        let normalized = if s.contains(':') {
            s.to_string()
        } else {
            format!("{}:3478", s)
        };
        if seen.insert(normalized.to_lowercase()) {
            out.push(normalized);
        }
    }
    if out.is_empty() {
        DEFAULT_STUN_SERVERS
            .lines()
            .map(|s| s.trim().to_string())
            .collect()
    } else {
        out
    }
}

fn save_status(status: &StunRuntimeStatus) {
    if let Ok(json) = serde_json::to_string(status) {
        Config::set_option(OPTION_STUN_RUNTIME_STATUS.to_string(), json);
    }
}

pub fn load_status_json() -> String {
    let raw = Config::get_option(OPTION_STUN_RUNTIME_STATUS);
    if raw.trim().is_empty() {
        let enabled = option2bool(OPTION_STUN_ENABLED, &Config::get_option(OPTION_STUN_ENABLED));
        let st = StunRuntimeStatus {
            enabled,
            state: if enabled {
                "probing".to_string()
            } else {
                "disabled".to_string()
            },
            local_port: get_local_direct_port(),
            ..Default::default()
        };
        serde_json::to_string(&st).unwrap_or_else(|_| "{}".to_string())
    } else {
        raw
    }
}

fn build_stun_binding_request() -> ([u8; 20], [u8; 12]) {
    let mut buf = [0u8; 20];
    buf[0..2].copy_from_slice(&STUN_BINDING_REQUEST.to_be_bytes());
    buf[2..4].copy_from_slice(&0u16.to_be_bytes());
    buf[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    let mut tx_id = [0u8; 12];
    let now_nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let r1 = hbb_common::rand::random::<u64>() ^ (now_nanos as u64);
    let r2 = hbb_common::rand::random::<u32>();
    tx_id[0..8].copy_from_slice(&r1.to_be_bytes());
    tx_id[8..12].copy_from_slice(&r2.to_be_bytes());
    buf[8..20].copy_from_slice(&tx_id);
    (buf, tx_id)
}

fn parse_stun_binding_response(data: &[u8], expected_tx: &[u8; 12]) -> Option<SocketAddr> {
    if data.len() < 20 {
        return None;
    }
    let msg_type = u16::from_be_bytes([data[0], data[1]]);
    let msg_len = u16::from_be_bytes([data[2], data[3]]) as usize;
    let cookie = u32::from_be_bytes([data[4], data[5], data[6], data[7]]);
    if msg_type != STUN_BINDING_RESPONSE || cookie != STUN_MAGIC_COOKIE {
        return None;
    }
    if &data[8..20] != expected_tx {
        return None;
    }
    let end = (20 + msg_len).min(data.len());
    let mut pos = 20;
    let mut fallback_mapped = None;
    while pos + 4 <= end {
        let attr_type = u16::from_be_bytes([data[pos], data[pos + 1]]);
        let attr_len = u16::from_be_bytes([data[pos + 2], data[pos + 3]]) as usize;
        pos += 4;
        if pos + attr_len > end {
            break;
        }
        let val = &data[pos..pos + attr_len];
        if attr_type == STUN_ATTR_XOR_MAPPED_ADDRESS && val.len() >= 8 {
            let family = val[1];
            let xport = u16::from_be_bytes([val[2], val[3]]) ^ ((STUN_MAGIC_COOKIE >> 16) as u16);
            if family == 0x01 && val.len() >= 8 {
                let raw_ip = u32::from_be_bytes([val[4], val[5], val[6], val[7]]) ^ STUN_MAGIC_COOKIE;
                return Some(SocketAddr::new(IpAddr::V4(Ipv4Addr::from(raw_ip)), xport));
            } else if family == 0x02 && val.len() >= 20 {
                let mut xor_key = [0u8; 16];
                xor_key[0..4].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
                xor_key[4..16].copy_from_slice(expected_tx);
                let mut ip_bytes = [0u8; 16];
                for i in 0..16 {
                    ip_bytes[i] = val[4 + i] ^ xor_key[i];
                }
                return Some(SocketAddr::new(
                    IpAddr::V6(Ipv6Addr::from(ip_bytes)),
                    xport,
                ));
            }
        } else if attr_type == STUN_ATTR_MAPPED_ADDRESS && val.len() >= 8 {
            let family = val[1];
            let port = u16::from_be_bytes([val[2], val[3]]);
            if family == 0x01 && val.len() >= 8 {
                let ip = Ipv4Addr::new(val[4], val[5], val[6], val[7]);
                fallback_mapped = Some(SocketAddr::new(IpAddr::V4(ip), port));
            } else if family == 0x02 && val.len() >= 20 {
                let mut ip_bytes = [0u8; 16];
                ip_bytes.copy_from_slice(&val[4..20]);
                fallback_mapped = Some(SocketAddr::new(IpAddr::V6(Ipv6Addr::from(ip_bytes)), port));
            }
        }
        let padded = (attr_len + 3) & !3;
        pos += padded;
    }
    fallback_mapped
}

async fn resolve_v4_addrs(server: &str) -> Vec<SocketAddr> {
    let s = server.to_string();
    tokio::task::spawn_blocking(move || {
        let mut addrs = Vec::new();
        if let Ok(iter) = s.to_socket_addrs() {
            for a in iter {
                if a.is_ipv4() {
                    addrs.push(a);
                }
            }
        }
        addrs
    })
    .await
    .unwrap_or_default()
}

fn create_reusable_tcp_socket(local_port: u16) -> std::io::Result<TcpSocket> {
    let sock = TcpSocket::new_v4()?;
    sock.set_reuseaddr(true)?;
    #[cfg(unix)]
    sock.set_reuseport(true)?;
    let bind_addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), local_port);
    sock.bind(bind_addr)?;
    Ok(sock)
}

async fn create_reusable_udp_socket(local_port: u16) -> std::io::Result<UdpSocket> {
    let bind_addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), local_port);
    UdpSocket::bind(bind_addr).await
}

async fn stun_tcp_exchange(stream: &mut TcpStream) -> Result<SocketAddr, String> {
    let (req, tx_id) = build_stun_binding_request();
    tokio::time::timeout(Duration::from_secs(3), stream.write_all(&req))
        .await
        .map_err(|_| "STUN TCP write timeout".to_string())?
        .map_err(|e| format!("STUN TCP write error: {}", e))?;

    let mut hdr = [0u8; 20];
    tokio::time::timeout(Duration::from_secs(3), stream.read_exact(&mut hdr))
        .await
        .map_err(|_| "STUN TCP read timeout".to_string())?
        .map_err(|e| format!("STUN TCP read error: {}", e))?;

    let msg_len = u16::from_be_bytes([hdr[2], hdr[3]]) as usize;
    if msg_len > 1024 {
        return Err("STUN TCP response too large".to_string());
    }
    let mut full = Vec::with_capacity(20 + msg_len);
    full.extend_from_slice(&hdr);
    if msg_len > 0 {
        let mut rest = vec![0u8; msg_len];
        tokio::time::timeout(Duration::from_secs(3), stream.read_exact(&mut rest))
            .await
            .map_err(|_| "STUN TCP body timeout".to_string())?
            .map_err(|e| format!("STUN TCP body error: {}", e))?;
        full.extend_from_slice(&rest);
    }
    parse_stun_binding_response(&full, &tx_id)
        .ok_or_else(|| "Invalid STUN TCP binding response".to_string())
}

async fn try_one_tcp_stun(
    server: String,
    local_port: u16,
) -> Result<(String, SocketAddr, TcpStream), String> {
    let addrs = resolve_v4_addrs(&server).await;
    let target = addrs
        .into_iter()
        .next()
        .ok_or_else(|| format!("DNS resolve failed: {}", server))?;
    let sock = create_reusable_tcp_socket(local_port)
        .map_err(|e| format!("Bind local port {} failed: {}", local_port, e))?;
    let mut stream = tokio::time::timeout(Duration::from_millis(3500), sock.connect(target))
        .await
        .map_err(|_| format!("TCP connect timeout: {}", server))?
        .map_err(|e| format!("TCP connect failed ({}): {}", server, e))?;
    let mapped = stun_tcp_exchange(&mut stream).await?;
    Ok((server, mapped, stream))
}

async fn probe_tcp_stun(
    servers: &[String],
    local_port: u16,
) -> Result<(String, SocketAddr, TcpStream), String> {
    let mut last_err = "No STUN servers configured".to_string();
    for chunk in servers.chunks(4) {
        let mut set = tokio::task::JoinSet::new();
        for srv in chunk {
            let s = srv.clone();
            set.spawn(async move { try_one_tcp_stun(s, local_port).await });
        }
        while let Some(res) = set.join_next().await {
            match res {
                Ok(Ok(ok_val)) => {
                    set.abort_all();
                    return Ok(ok_val);
                }
                Ok(Err(e)) => {
                    last_err = e;
                }
                Err(e) => {
                    last_err = e.to_string();
                }
            }
        }
    }
    Err(last_err)
}

async fn probe_udp_stun(
    servers: &[String],
    local_port: u16,
) -> Result<(String, SocketAddr, UdpSocket), String> {
    let sock = create_reusable_udp_socket(local_port)
        .await
        .map_err(|e| format!("UDP bind local port {} failed: {}", local_port, e))?;
    let mut last_err = "UDP STUN failed".to_string();
    for srv in servers {
        let addrs = resolve_v4_addrs(srv).await;
        let Some(target) = addrs.into_iter().next() else {
            continue;
        };
        let (req, tx_id) = build_stun_binding_request();
        if let Err(e) = sock.send_to(&req, target).await {
            last_err = format!("UDP send {} failed: {}", srv, e);
            continue;
        }
        let mut buf = [0u8; 512];
        match tokio::time::timeout(Duration::from_millis(1800), sock.recv_from(&mut buf)).await {
            Ok(Ok((n, _))) => {
                if let Some(mapped) = parse_stun_binding_response(&buf[..n], &tx_id) {
                    return Ok((srv.clone(), mapped, sock));
                }
            }
            Ok(Err(e)) => {
                last_err = format!("UDP recv {} failed: {}", srv, e);
            }
            Err(_) => {
                last_err = format!("UDP STUN timeout: {}", srv);
            }
        }
    }
    Err(last_err)
}

fn current_time_str() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format!("{}", secs)
}

async fn send_webhook_async(ip: &str, port: u16) -> Result<String, String> {
    let url_tpl = Config::get_option(OPTION_STUN_WEBHOOK_URL).trim().to_string();
    if url_tpl.is_empty() {
        return Err("Webhook URL is empty".to_string());
    }
    let method_str = Config::get_option(OPTION_STUN_WEBHOOK_METHOD)
        .trim()
        .to_uppercase();
    let method = match method_str.as_str() {
        "PUT" => reqwest::Method::PUT,
        "GET" => reqwest::Method::GET,
        "PATCH" => reqwest::Method::PATCH,
        _ => reqwest::Method::POST,
    };
    let port_str = port.to_string();
    let url = url_tpl.replace("{ip}", ip).replace("{port}", &port_str);
    let body_tpl = Config::get_option(OPTION_STUN_WEBHOOK_BODY);
    let body = body_tpl.replace("{ip}", ip).replace("{port}", &port_str);

    let client = reqwest::Client::builder()
        .timeout(Duration::from_secs(10))
        .build()
        .map_err(|e| format!("HTTP client error: {}", e))?;

    let mut req = client.request(method.clone(), &url);
    if method != reqwest::Method::GET && !body.trim().is_empty() {
        let trimmed = body.trim_start();
        let ct = if trimmed.starts_with('{') || trimmed.starts_with('[') {
            "application/json; charset=utf-8"
        } else {
            "text/plain; charset=utf-8"
        };
        req = req.header("Content-Type", ct).body(body);
    }

    let resp = req
        .send()
        .await
        .map_err(|e| format!("Webhook request error: {}", e))?;
    let code = resp.status();
    let text = resp.text().await.unwrap_or_default();
    let preview: String = text.chars().take(120).collect();
    if code.is_success() {
        Ok(format!("HTTP {} {}", code.as_u16(), preview.trim()))
    } else {
        Err(format!("HTTP {} {}", code.as_u16(), preview.trim()))
    }
}

pub fn test_webhook_now() -> String {
    let status: StunRuntimeStatus = serde_json::from_str(&load_status_json()).unwrap_or_default();
    let (ip, port) = if !status.public_ip.is_empty() && status.public_port > 0 {
        (status.public_ip.clone(), status.public_port)
    } else {
        ("127.0.0.1".to_string(), get_local_direct_port())
    };
    let res = std::thread::spawn(move || {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build();
        match rt {
            Ok(rt) => rt.block_on(send_webhook_async(&ip, port)),
            Err(e) => Err(e.to_string()),
        }
    })
    .join()
    .unwrap_or_else(|_| Err("Webhook thread panicked".to_string()));

    match res {
        Ok(msg) => {
            let mut st: StunRuntimeStatus =
                serde_json::from_str(&load_status_json()).unwrap_or_default();
            st.webhook_status = format!("ok: {}", msg);
            st.webhook_time = current_time_str();
            save_status(&st);
            format!("ok:{}", msg)
        }
        Err(err) => {
            let mut st: StunRuntimeStatus =
                serde_json::from_str(&load_status_json()).unwrap_or_default();
            st.webhook_status = format!("error: {}", err);
            st.webhook_time = current_time_str();
            save_status(&st);
            format!("error:{}", err)
        }
    }
}

async fn maybe_publish_webhook(status: &mut StunRuntimeStatus, force: bool) {
    let wh_enabled = option2bool(
        OPTION_STUN_WEBHOOK_ENABLED,
        &Config::get_option(OPTION_STUN_WEBHOOK_ENABLED),
    );
    if !wh_enabled {
        return;
    }
    if !force && status.public_ip.is_empty() {
        return;
    }
    match send_webhook_async(&status.public_ip, status.public_port).await {
        Ok(msg) => {
            log::info!(
                "[STUN] Webhook published ({}:{}): {}",
                status.public_ip,
                status.public_port,
                msg
            );
            status.webhook_status = format!("ok: {}", msg);
            status.webhook_time = current_time_str();
        }
        Err(err) => {
            log::warn!("[STUN] Webhook publish failed: {}", err);
            status.webhook_status = format!("error: {}", err);
            status.webhook_time = current_time_str();
        }
    }
}

pub async fn run_stun_keeper() {
    let mut last_nonce = Config::get_option(OPTION_STUN_REFRESH_NONCE);
    let mut last_published: Option<(String, u16)> = None;

    loop {
        let enabled = option2bool(
            OPTION_STUN_ENABLED,
            &Config::get_option(OPTION_STUN_ENABLED),
        ) && !option2bool("stop-service", &Config::get_option("stop-service"));

        let local_port = get_local_direct_port();
        if !enabled {
            last_published = None;
            save_status(&StunRuntimeStatus {
                enabled: false,
                state: "disabled".to_string(),
                local_port,
                ..Default::default()
            });
            tokio::time::sleep(Duration::from_secs(1)).await;
            continue;
        }

        let cur_nonce = Config::get_option(OPTION_STUN_REFRESH_NONCE);
        let force_webhook = cur_nonce != last_nonce;
        last_nonce = cur_nonce.clone();
        let servers = parse_stun_servers();
        let servers_key = servers.join(",");

        let mut status = StunRuntimeStatus {
            enabled: true,
            state: "probing".to_string(),
            local_port,
            ..Default::default()
        };
        save_status(&status);

        match probe_tcp_stun(&servers, local_port).await {
            Ok((srv, mapped, mut stream)) => {
                let pub_ip = mapped.ip().to_string();
                let pub_port = mapped.port();
                log::info!(
                    "[STUN] TCP NAT traversal succeeded via {} -> {}:{} (local port {})",
                    srv,
                    pub_ip,
                    pub_port,
                    local_port
                );
                status.state = "connected".to_string();
                status.public_ip = pub_ip.clone();
                status.public_port = pub_port;
                status.stun_server = srv.clone();
                status.protocol = "TCP".to_string();
                status.error.clear();

                // Quick second-server probe to verify Endpoint-Independent Mapping (NAT1)
                let other_servers: Vec<String> = servers
                    .iter()
                    .filter(|s| *s != &srv)
                    .take(2)
                    .cloned()
                    .collect();
                if !other_servers.is_empty() {
                    if let Ok((_srv2, mapped2, _s2)) =
                        probe_tcp_stun(&other_servers, local_port).await
                    {
                        if mapped2.port() == pub_port && mapped2.ip().to_string() == pub_ip {
                            status.nat_type = "NAT1".to_string();
                        } else {
                            status.nat_type = format!("非NAT1 ({})", mapped2.port());
                        }
                    }
                }

                let changed = last_published
                    .as_ref()
                    .map(|(ip, p)| ip != &pub_ip || *p != pub_port)
                    .unwrap_or(true);
                if changed || force_webhook {
                    maybe_publish_webhook(&mut status, true).await;
                    last_published = Some((pub_ip.clone(), pub_port));
                }
                save_status(&status);

                // Keep TCP NAT mapping alive with periodic STUN Binding requests
                let mut ticks = 0u32;
                loop {
                    tokio::time::sleep(Duration::from_secs(1)).await;
                    ticks += 1;

                    let still_enabled = option2bool(
                        OPTION_STUN_ENABLED,
                        &Config::get_option(OPTION_STUN_ENABLED),
                    ) && !option2bool("stop-service", &Config::get_option("stop-service"));
                    if !still_enabled || get_local_direct_port() != local_port {
                        break;
                    }
                    if Config::get_option(OPTION_STUN_REFRESH_NONCE) != last_nonce {
                        break;
                    }
                    if parse_stun_servers().join(",") != servers_key {
                        break;
                    }

                    if ticks >= 25 {
                        ticks = 0;
                        match stun_tcp_exchange(&mut stream).await {
                            Ok(new_mapped) => {
                                let nip = new_mapped.ip().to_string();
                                let nport = new_mapped.port();
                                if nip != status.public_ip || nport != status.public_port {
                                    log::info!(
                                        "[STUN] Mapped address changed: {}:{} -> {}:{}",
                                        status.public_ip,
                                        status.public_port,
                                        nip,
                                        nport
                                    );
                                    status.public_ip = nip.clone();
                                    status.public_port = nport;
                                    maybe_publish_webhook(&mut status, true).await;
                                    last_published = Some((nip, nport));
                                    save_status(&status);
                                }
                            }
                            Err(e) => {
                                log::warn!("[STUN] TCP keepalive lost ({}): {}", srv, e);
                                break;
                            }
                        }
                    }
                }
            }
            Err(tcp_err) => {
                log::warn!("[STUN] TCP traversal failed ({}), trying UDP fallback", tcp_err);
                match probe_udp_stun(&servers, local_port).await {
                    Ok((srv, mapped, sock)) => {
                        let pub_ip = mapped.ip().to_string();
                        let pub_port = mapped.port();
                        log::info!(
                            "[STUN] UDP fallback succeeded via {} -> {}:{} (local port {})",
                            srv,
                            pub_ip,
                            pub_port,
                            local_port
                        );
                        status.state = "connected".to_string();
                        status.public_ip = pub_ip.clone();
                        status.public_port = pub_port;
                        status.stun_server = srv.clone();
                        status.protocol = "UDP".to_string();
                        status.error = format!("TCP unavailable ({}); using UDP", tcp_err);

                        let changed = last_published
                            .as_ref()
                            .map(|(ip, p)| ip != &pub_ip || *p != pub_port)
                            .unwrap_or(true);
                        if changed || force_webhook {
                            maybe_publish_webhook(&mut status, true).await;
                            last_published = Some((pub_ip.clone(), pub_port));
                        }
                        save_status(&status);

                        let target = resolve_v4_addrs(&srv).await.into_iter().next();
                        let mut ticks = 0u32;
                        let mut retry_tcp_ticks = 0u32;
                        loop {
                            tokio::time::sleep(Duration::from_secs(1)).await;
                            ticks += 1;
                            retry_tcp_ticks += 1;

                            let still_enabled = option2bool(
                                OPTION_STUN_ENABLED,
                                &Config::get_option(OPTION_STUN_ENABLED),
                            ) && !option2bool("stop-service", &Config::get_option("stop-service"));
                            if !still_enabled
                                || get_local_direct_port() != local_port
                                || Config::get_option(OPTION_STUN_REFRESH_NONCE) != last_nonce
                                || parse_stun_servers().join(",") != servers_key
                                || retry_tcp_ticks >= 300
                            {
                                break;
                            }

                            if ticks >= 25 {
                                ticks = 0;
                                if let Some(t) = target {
                                    let (req, tx_id) = build_stun_binding_request();
                                    if sock.send_to(&req, t).await.is_ok() {
                                        let mut buf = [0u8; 512];
                                        if let Ok(Ok((n, _))) = tokio::time::timeout(
                                            Duration::from_millis(1800),
                                            sock.recv_from(&mut buf),
                                        )
                                        .await
                                        {
                                            if let Some(new_mapped) =
                                                parse_stun_binding_response(&buf[..n], &tx_id)
                                            {
                                                let nip = new_mapped.ip().to_string();
                                                let nport = new_mapped.port();
                                                if nip != status.public_ip
                                                    || nport != status.public_port
                                                {
                                                    status.public_ip = nip.clone();
                                                    status.public_port = nport;
                                                    maybe_publish_webhook(&mut status, true).await;
                                                    last_published = Some((nip, nport));
                                                    save_status(&status);
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    Err(udp_err) => {
                        log::warn!("[STUN] Both TCP and UDP STUN failed: {} / {}", tcp_err, udp_err);
                        status.state = "error".to_string();
                        status.error = format!("TCP: {}; UDP: {}", tcp_err, udp_err);
                        save_status(&status);
                        for _ in 0..10 {
                            tokio::time::sleep(Duration::from_secs(1)).await;
                            if !option2bool(
                                OPTION_STUN_ENABLED,
                                &Config::get_option(OPTION_STUN_ENABLED),
                            ) || Config::get_option(OPTION_STUN_REFRESH_NONCE) != last_nonce
                            {
                                break;
                            }
                        }
                    }
                }
            }
        }
    }
}
