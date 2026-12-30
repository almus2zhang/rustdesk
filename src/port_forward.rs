use std::sync::{Arc, RwLock};

use crate::client::*;
use hbb_common::{
    allow_err, bail,
    config::READ_TIMEOUT,
    futures::{SinkExt, StreamExt},
    log,
    message_proto::*,
    protobuf::Message as _,
    rendezvous_proto::ConnType,
    tcp, timeout,
    tokio::{self, net::TcpStream, sync::mpsc},
    tokio_util::codec::{BytesCodec, Framed},
    ResultType, Stream,
};

fn run_rdp(port: u16) {
    std::process::Command::new("cmdkey")
        .arg("/delete:localhost")
        .output()
        .ok();
    let username = std::env::var("rdp_username").unwrap_or_default();
    let password = std::env::var("rdp_password").unwrap_or_default();
    if !username.is_empty() || !password.is_empty() {
        let mut args = vec!["/generic:localhost".to_owned()];
        if !username.is_empty() {
            args.push(format!("/user:{}", username));
        }
        if !password.is_empty() {
            args.push(format!("/pass:{}", password));
        }
        println!("{:?}", args);
        std::process::Command::new("cmdkey")
            .args(&args)
            .output()
            .ok();
    }
    std::process::Command::new("mstsc")
        .arg(format!("/v:localhost:{}", port))
        .spawn()
        .ok();
}

pub async fn listen(
    id: String,
    password: String,
    port: i32,
    interface: impl Interface,
    ui_receiver: mpsc::UnboundedReceiver<Data>,
    key: &str,
    token: &str,
    lc: Arc<RwLock<LoginConfigHandler>>,
    remote_host: String,
    remote_port: i32,
) -> ResultType<()> {
    let listener = tcp::new_listener(format!("127.0.0.1:{}", port), true).await?;
    let addr = listener.local_addr()?;
    log::info!("listening on port {:?}", addr);
    log::info!("[RDP_PERF] stage=RUST_PF_LISTENING local_addr={:?} remote={}:{}", addr, remote_host, remote_port);
    interface.msgbox("port-forward-ready", "", &addr.port().to_string(), "");
    let is_rdp = port == 0;
    if is_rdp {
        run_rdp(addr.port());
    }
    let mut ui_receiver = ui_receiver;
    let (close_tx, close_rx) = tokio::sync::watch::channel(false);
    loop {
        tokio::select! {
            Ok((forward, addr)) = listener.accept() => {
                log::info!("new connection from {:?}", addr);
                log::info!("[RDP_PERF] stage=RUST_PF_ACCEPT peer={:?}", addr);
                let _ = forward.set_nodelay(true);
                lc.write().unwrap().port_forward = (remote_host.clone(), remote_port);
                let id = id.clone();
                let password = password.clone();
                let mut forward = Framed::new(forward, BytesCodec::new());
                match connect_and_login(&id, &password, &mut ui_receiver, interface.clone(), &mut forward, key, token, is_rdp).await {
                    Ok(Some(stream)) => {
                        let interface = interface.clone();
                        let close_rx = close_rx.clone();
                        tokio::spawn(async move {
                            if let Err(err) = run_forward(forward, stream, close_rx).await {
                                interface.msgbox("error", "Error", &err.to_string(), "");
                            }
                            log::info!("connection from {:?} closed", addr);
                        });
                    }
                    Err(err) => {
                        let err_str = err.to_string();
                        log::warn!("[RDP_PERF] stage=RUST_PF_CONNECT_ERR err={}", err_str);
                        interface.on_establish_connection_error(err_str);
                    }
                    Ok(None) => {
                        log::warn!("[RDP_PERF] stage=RUST_PF_CONNECT_ABORTED");
                    }
                }
            }
            d = ui_receiver.recv() => {
                match d {
                    None | Some(Data::Close) => {
                        let _ = close_tx.send(true);
                        break;
                    }
                    Some(Data::NewRDP) => {
                        println!("receive run_rdp from ui_receiver");
                        run_rdp(addr.port());
                    }
                    _ => {}
                }
            }
        }
    }
    let _ = close_tx.send(true);
    Ok(())
}

async fn connect_and_login(
    id: &str,
    password: &str,
    ui_receiver: &mut mpsc::UnboundedReceiver<Data>,
    interface: impl Interface,
    forward: &mut Framed<TcpStream, BytesCodec>,
    key: &str,
    token: &str,
    is_rdp: bool,
) -> ResultType<Option<Stream>> {
    let conn_type = if is_rdp {
        ConnType::RDP
    } else {
        ConnType::PORT_FORWARD
    };
    let pf_start = std::time::Instant::now();
    log::info!("[RDP_PERF] stage=RUST_PF_CLIENT_START_BEGIN id={} conn_type={:?}", id, conn_type);
    // Bound only the transport establishment (rendezvous/punch/relay) so a dead
    // tunnel fails fast; password / 2FA input afterwards is not time-limited here.
    let ((mut stream, direct, _pk, _kcp, _stream_type), (feedback, rendezvous_server)) =
        match timeout(8000, Client::start(id, key, token, conn_type, interface.clone())).await {
            Ok(res) => res?,
            Err(_) => {
                log::warn!("[RDP_PERF] stage=RUST_PF_CLIENT_START_TIMEOUT dt_ms={}", pf_start.elapsed().as_millis());
                bail!("Rdesk 隧道建立超时 (8s)");
            }
        };
    log::info!("[RDP_PERF] stage=RUST_PF_CLIENT_START_DONE dt_ms={} direct={}", pf_start.elapsed().as_millis(), direct);
    interface.msgbox(
        "connecting-progress",
        "",
        "[55%] Rdesk 隧道已建立，正在鉴权...",
        "",
    );
    interface.update_direct(Some(direct));
    let mut buffer = Vec::new();
    let mut received = false;

    let _keep_it = hc_connection(feedback, rendezvous_server, token).await;
    let mut ui_closed = false;

    loop {
        tokio::select! {
            res = timeout(8000, stream.next()) => match res {
                Err(_) => {
                    bail!("Timeout");
                }
                Ok(Some(Ok(bytes))) => {
                    if !received {
                        received = true;
                        interface.update_received(true);
                    }
                    let msg_in = Message::parse_from_bytes(&bytes)?;
                    match msg_in.union {
                        Some(message::Union::Hash(hash)) => {
                            interface.handle_hash(password, hash, &mut stream).await;
                        }
                        Some(message::Union::LoginResponse(lr)) => match lr.union {
                            Some(login_response::Union::Error(err)) => {
                                if !interface.handle_login_error(&err) {
                                    return Ok(None);
                                }
                            }
                            Some(login_response::Union::PeerInfo(pi)) => {
                                interface.handle_peer_info(pi);
                                break;
                            }
                            _ => {}
                        }
                        Some(message::Union::TestDelay(t)) => {
                            interface.handle_test_delay(t, &mut stream).await;
                        }
                        _ => {}
                    }
                }
                Ok(Some(Err(err))) => {
                    bail!("Connection closed: {}", err);
                }
                _ => {
                    bail!("Reset by the peer");
                }
            },
            d = ui_receiver.recv(), if !ui_closed => {
                match d {
                    None => {
                        ui_closed = true;
                    }
                    Some(Data::Close) => {
                        log::warn!("[RDP_PERF] stage=RUST_PF_AUTH_CLOSE");
                        return Ok(None);
                    }
                    Some(Data::Login((os_username, os_password, password, remember))) => {
                        interface.handle_login_from_ui(os_username, os_password, password, remember, &mut stream).await;
                    }
                    Some(Data::Message(msg)) => {
                        allow_err!(stream.send(&msg).await);
                    }
                    _ => {}
                }
            },
            res = forward.next() => {
                if let Some(Ok(bytes)) = res {
                    buffer.extend(bytes);
                } else {
                    return Ok(None);
                }
            },
        }
    }
    stream.set_raw();
    log::info!("[RDP_PERF] stage=RUST_PF_AUTH_DONE total_ms={} buffered_bytes={}", pf_start.elapsed().as_millis(), buffer.len());
    interface.msgbox(
        "connecting-progress",
        "",
        "[65%] Rdesk 鉴权通过，正在进行 RDP TLS / NLA 握手...",
        "",
    );
    if !buffer.is_empty() {
        allow_err!(stream.send_bytes(buffer.into()).await);
    }
    Ok(Some(stream))
}

async fn run_forward(
    forward: Framed<TcpStream, BytesCodec>,
    stream: Stream,
    mut close_rx: tokio::sync::watch::Receiver<bool>,
) -> ResultType<()> {
    if *close_rx.borrow() {
        return Ok(());
    }
    log::info!("new port forwarding connection started");
    let mut forward = forward;
    let mut stream = stream;
    loop {
        tokio::select! {
            _ = close_rx.changed() => {
                if *close_rx.borrow() {
                    break;
                }
            }
            res = forward.next() => {
                if let Some(Ok(bytes)) = res {
                    allow_err!(stream.send_bytes(bytes.into()).await);
                } else {
                    break;
                }
            },
            res = stream.next() => {
                if let Some(Ok(bytes)) = res {
                    allow_err!(forward.send(bytes).await);
                } else {
                    break;
                }
            },
        }
    }
    Ok(())
}
