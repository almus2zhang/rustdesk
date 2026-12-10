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
pub const OPTION_STUN_KEEPALIVE_INTERVAL: &str = "stun-keepalive-interval";
pub const OPTION_STUN_KEEPALIVE_SERVER: &str = "stun-keepalive-server";
pub const OPTION_STUN_PORT_MODE: &str = "stun-port-mode";
const OPTION_DIRECT_ACCESS_PORT: &str = "direct-access-port";
const OPTION_WEB_AVI_PORT: &str = "web-avi-port";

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
    #[serde(default)]
    pub upnp_status: String,
    pub webhook_status: String,
    pub webhook_time: String,
    pub error: String,
}

fn get_local_direct_port() -> u16 {
    let mode = Config::get_option(OPTION_STUN_PORT_MODE);
    if mode.trim().eq_ignore_ascii_case("avi") {
        let p = Config::get_option(OPTION_WEB_AVI_PORT)
            .trim()
            .parse::<i32>()
            .unwrap_or(0);
        if p > 0 && p <= 65535 {
            return p as u16;
        }
        return 21120;
    }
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

fn extract_xml_tag(xml: &str, tag: &str) -> Option<String> {
    let open = format!("<{}", tag);
    let close = format!("</{}>", tag);
    let start = xml.find(&open)?;
    let after_open = xml[start..].find('>')? + start + 1;
    let end = xml[after_open..].find(&close)? + after_open;
    Some(xml[after_open..end].trim().to_string())
}

fn find_upnp_control_url(desc_xml: &str, location_url: &str) -> Option<(String, String)> {
    let service_types = [
        "urn:schemas-upnp-org:service:WANIPConnection:2",
        "urn:schemas-upnp-org:service:WANIPConnection:1",
        "urn:schemas-upnp-org:service:WANPPPConnection:1",
    ];
    for chunk in desc_xml.split("<service>") {
        let end_chunk = chunk.split("</service>").next().unwrap_or(chunk);
        for st in &service_types {
            if end_chunk.contains(st) {
                if let Some(ctrl) = extract_xml_tag(end_chunk, "controlURL") {
                    let full_ctrl = if ctrl.starts_with("http://") || ctrl.starts_with("https://") {
                        ctrl
                    } else if let Ok(base) = reqwest::Url::parse(location_url) {
                        base.join(&ctrl).map(|u| u.to_string()).unwrap_or(ctrl)
                    } else {
                        ctrl
                    };
                    return Some(((*st).to_string(), full_ctrl));
                }
            }
        }
    }
    None
}

async fn send_upnp_add_mapping(
    client: &reqwest::Client,
    control_url: &str,
    service_type: &str,
    lan_ip: &str,
    port: u16,
    lease_secs: u32,
) -> Result<(), String> {
    let body = format!(
        r#"<?xml version="1.0"?>
<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
  <s:Body>
    <u:AddPortMapping xmlns:u="{service_type}">
      <NewRemoteHost></NewRemoteHost>
      <NewExternalPort>{port}</NewExternalPort>
      <NewProtocol>TCP</NewProtocol>
      <NewInternalPort>{port}</NewInternalPort>
      <NewInternalClient>{lan_ip}</NewInternalClient>
      <NewEnabled>1</NewEnabled>
      <NewPortMappingDescription>RustDesk-STUN</NewPortMappingDescription>
      <NewLeaseDuration>{lease_secs}</NewLeaseDuration>
    </u:AddPortMapping>
  </s:Body>
</s:Envelope>"#
    );
    let soap_action = format!("\"{}#AddPortMapping\"", service_type);
    let resp = client
        .post(control_url)
        .header("Content-Type", "text/xml; charset=\"utf-8\"")
        .header("SOAPAction", soap_action)
        .body(body)
        .send()
        .await
        .map_err(|e| format!("SOAP error: {}", e))?;
    let status = resp.status();
    if status.is_success() {
        Ok(())
    } else {
        let txt = resp.text().await.unwrap_or_default();
        Err(format!("HTTP {} {}", status.as_u16(), txt.chars().take(120).collect::<String>()))
    }
}

async fn default_gateway_ipv4s() -> Vec<Ipv4Addr> {
    tokio::task::spawn_blocking(|| {
        let mut gws = Vec::new();
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            const CREATE_NO_WINDOW: u32 = 0x0800_0000;
            if let Ok(out) = std::process::Command::new("route")
                .args(["print", "-4", "0.0.0.0"])
                .creation_flags(CREATE_NO_WINDOW)
                .output()
            {
                let txt = String::from_utf8_lossy(&out.stdout);
                for line in txt.lines() {
                    let cols: Vec<&str> = line.split_whitespace().collect();
                    if cols.len() >= 4 && cols[0] == "0.0.0.0" && cols[1] == "0.0.0.0" {
                        if let Ok(ip) = cols[2].parse::<Ipv4Addr>() {
                            if !ip.is_unspecified() && !ip.is_loopback() && !gws.contains(&ip) {
                                gws.push(ip);
                            }
                        }
                    }
                }
            }
        }
        #[cfg(target_os = "linux")]
        {
            if let Ok(out) = std::process::Command::new("ip")
                .args(["route", "show", "default"])
                .output()
            {
                let txt = String::from_utf8_lossy(&out.stdout);
                for line in txt.lines() {
                    let cols: Vec<&str> = line.split_whitespace().collect();
                    for w in cols.windows(2) {
                        if w[0] == "via" {
                            if let Ok(ip) = w[1].parse::<Ipv4Addr>() {
                                if !ip.is_unspecified() && !ip.is_loopback() && !gws.contains(&ip) {
                                    gws.push(ip);
                                }
                            }
                        }
                    }
                }
            }
        }
        #[cfg(target_os = "macos")]
        {
            if let Ok(out) = std::process::Command::new("route")
                .args(["-n", "get", "default"])
                .output()
            {
                let txt = String::from_utf8_lossy(&out.stdout);
                for line in txt.lines() {
                    let trimmed = line.trim();
                    if let Some(rest) = trimmed.strip_prefix("gateway:") {
                        if let Ok(ip) = rest.trim().parse::<Ipv4Addr>() {
                            if !ip.is_unspecified() && !ip.is_loopback() && !gws.contains(&ip) {
                                gws.push(ip);
                            }
                        }
                    }
                }
            }
        }
        gws
    })
    .await
    .unwrap_or_default()
}

async fn try_upnp_map_port(local_port: u16) -> String {
    let sock = match UdpSocket::bind("0.0.0.0:0").await {
        Ok(s) => s,
        Err(e) => return format!("未开启/不支持 (UDP bind: {})", e),
    };
    let gateways = default_gateway_ipv4s().await;
    let targets = [
        "urn:schemas-upnp-org:device:InternetGatewayDevice:1",
        "urn:schemas-upnp-org:service:WANIPConnection:1",
        "urn:schemas-upnp-org:service:WANPPPConnection:1",
    ];
    let mut locations = Vec::new();
    let mcast: SocketAddr = SocketAddr::new(IpAddr::V4(Ipv4Addr::new(239, 255, 255, 250)), 1900);
    for st in &targets {
        let msg = format!(
            "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: {}\r\n\r\n",
            st
        );
        let _ = sock.send_to(msg.as_bytes(), mcast).await;
    }
    // Also send unicast SSDP M-SEARCH directly to the default gateway(s),
    // because some Windows/OpenWrt/bridge setups drop multicast 239.255.255.250:1900.
    for gw in &gateways {
        let unicast = SocketAddr::new(IpAddr::V4(*gw), 1900);
        for st in &targets {
            let msg = format!(
                "M-SEARCH * HTTP/1.1\r\nHOST: {}:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: {}\r\n\r\n",
                gw, st
            );
            let _ = sock.send_to(msg.as_bytes(), unicast).await;
        }
    }

    let deadline = tokio::time::Instant::now() + Duration::from_millis(1500);
    let mut buf = [0u8; 2048];
    while tokio::time::Instant::now() < deadline {
        let rem = deadline.saturating_duration_since(tokio::time::Instant::now());
        match tokio::time::timeout(rem, sock.recv_from(&mut buf)).await {
            Ok(Ok((n, _src))) => {
                let txt = String::from_utf8_lossy(&buf[..n]);
                for line in txt.lines() {
                    if line.to_ascii_lowercase().starts_with("location:") {
                        let loc = line["location:".len()..].trim().to_string();
                        if !loc.is_empty() && !locations.contains(&loc) {
                            locations.push(loc);
                        }
                    }
                }
            }
            _ => break,
        }
    }

    if locations.is_empty() {
        for gw in &gateways {
            for port in [5000u16, 49152, 1900] {
                locations.push(format!("http://{}:{}/rootDesc.xml", gw, port));
            }
        }
    }

    if locations.is_empty() {
        return "未检测到路由器 UPnP（若无法直连请在路由器手动转发端口）".to_string();
    }

    let client = match reqwest::Client::builder().timeout(Duration::from_secs(3)).build() {
        Ok(c) => c,
        Err(e) => return format!("UPnP HTTP 初始化失败: {}", e),
    };

    for loc in locations {
        let Ok(resp) = client.get(&loc).send().await else {
            continue;
        };
        let Ok(xml) = resp.text().await else {
            continue;
        };
        let Some((svc_type, ctrl_url)) = find_upnp_control_url(&xml, &loc) else {
            continue;
        };
        // Determine exact LAN IP facing the router
        let lan_ip = if let Ok(parsed) = reqwest::Url::parse(&loc) {
            if let Some(host) = parsed.host_str() {
                let port = parsed.port_or_known_default().unwrap_or(80);
                if let Ok(udp_probe) = UdpSocket::bind("0.0.0.0:0").await {
                    if udp_probe.connect((host, port)).await.is_ok() {
                        udp_probe
                            .local_addr()
                            .map(|a| a.ip().to_string())
                            .unwrap_or_default()
                    } else {
                        String::new()
                    }
                } else {
                    String::new()
                }
            } else {
                String::new()
            }
        } else {
            String::new()
        };
        if lan_ip.is_empty() {
            continue;
        }
        match send_upnp_add_mapping(&client, &ctrl_url, &svc_type, &lan_ip, local_port, 3600).await {
            Ok(_) => {
                log::info!("[STUN] UPnP mapped TCP {} -> {}:{}", local_port, lan_ip, local_port);
                return format!("ok: 已自动映射 ({} → {}:{})", local_port, lan_ip, local_port);
            }
            Err(e) => {
                // Some routers only allow permanent lease (0)
                if send_upnp_add_mapping(&client, &ctrl_url, &svc_type, &lan_ip, local_port, 0).await.is_ok() {
                    log::info!("[STUN] UPnP mapped (permanent) TCP {} -> {}:{}", local_port, lan_ip, local_port);
                    return format!("ok: 已自动映射 ({} → {}:{})", local_port, lan_ip, local_port);
                }
                log::warn!("[STUN] UPnP AddPortMapping failed ({}): {}", ctrl_url, e);
                return format!("UPnP 映射失败: {}", e);
            }
        }
    }

    "未找到 UPnP IGD 网关服务（若无法直连请在路由器手动转发端口）".to_string()
}

fn get_keepalive_interval_secs() -> u64 {
    let raw = Config::get_option(OPTION_STUN_KEEPALIVE_INTERVAL);
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return 25;
    }
    match trimmed.parse::<u64>() {
        Ok(0) => 0,
        Ok(v) => v.clamp(5, 86400),
        Err(_) => 25,
    }
}

async fn silent_keepalive_custom_server(
    target_addr: &str,
    local_port: u16,
) -> Result<Option<SocketAddr>, String> {
    let trimmed = target_addr.trim();
    if trimmed.starts_with("http://") || trimmed.starts_with("https://") {
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(3))
            .build()
            .map_err(|e| format!("http client: {}", e))?;
        client
            .get(trimmed)
            .send()
            .await
            .map_err(|e| format!("http probe: {}", e))?;
        return Ok(None);
    }
    let servers = vec![trimmed.to_string()];
    let (_srv, mapped, _stream) = probe_tcp_stun(&servers, local_port).await?;
    Ok(Some(mapped))
}

pub async fn run_stun_keeper() {
    let mut last_nonce = Config::get_option(OPTION_STUN_REFRESH_NONCE);
    let mut last_published: Option<(String, u16)> = None;
    let mut last_connected_status: Option<StunRuntimeStatus> = None;

    loop {
        let enabled = option2bool(
            OPTION_STUN_ENABLED,
            &Config::get_option(OPTION_STUN_ENABLED),
        ) && !option2bool("stop-service", &Config::get_option("stop-service"));

        let local_port = get_local_direct_port();
        if !enabled {
            last_published = None;
            last_connected_status = None;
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

        let silent_reprobe = last_connected_status.is_some() && !force_webhook;
        let mut status = if silent_reprobe {
            last_connected_status.clone().unwrap_or_default()
        } else {
            let s = StunRuntimeStatus {
                enabled: true,
                state: "probing".to_string(),
                local_port,
                upnp_status: "正在探测 UPnP...".to_string(),
                ..Default::default()
            };
            save_status(&s);
            s
        };

        // Best-effort UPnP IGD port mapping so OpenWrt/home routers with UPnP enabled
        // forward WAN:local_port -> LAN:local_port automatically without manual rules.
        let upnp_res = try_upnp_map_port(local_port).await;
        status.upnp_status = upnp_res;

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
                last_connected_status = Some(status.clone());
                save_status(&status);

                // Keep TCP NAT mapping alive with periodic silent STUN Binding requests
                let mut ticks = 0u64;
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

                    let interval_secs = get_keepalive_interval_secs();
                    if interval_secs > 0 && ticks >= interval_secs {
                        ticks = 0;
                        let custom_ka = Config::get_option(OPTION_STUN_KEEPALIVE_SERVER);
                        if !custom_ka.trim().is_empty() {
                            match silent_keepalive_custom_server(&custom_ka, local_port).await {
                                Ok(Some(new_mapped)) => {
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
                                        last_connected_status = Some(status.clone());
                                        save_status(&status);
                                    }
                                }
                                Ok(None) => {
                                    // HTTP silent connectivity check succeeded; also refresh TCP stream quietly
                                    let _ = stun_tcp_exchange(&mut stream).await;
                                }
                                Err(e) => {
                                    log::debug!("[STUN] Silent keepalive check failed ({}): {}", custom_ka.trim(), e);
                                    break;
                                }
                            }
                        } else {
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
                                        last_connected_status = Some(status.clone());
                                        save_status(&status);
                                    }
                                }
                                Err(e) => {
                                    log::debug!("[STUN] TCP keepalive lost ({}): {}", srv, e);
                                    break;
                                }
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
                        last_connected_status = Some(status.clone());
                        save_status(&status);

                        let target = resolve_v4_addrs(&srv).await.into_iter().next();
                        let mut ticks = 0u64;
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

                            let interval_secs = get_keepalive_interval_secs();
                            if interval_secs > 0 && ticks >= interval_secs {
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
                                                    last_connected_status = Some(status.clone());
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
                        last_connected_status = None;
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
