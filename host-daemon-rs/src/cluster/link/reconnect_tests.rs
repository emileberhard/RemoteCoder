use super::*;
use tokio::net::TcpListener;

pub(in crate::cluster) struct Peer {
    _directory: Option<tempfile::TempDir>,
    link: Arc<Link>,
    pub(in crate::cluster) listener: TcpListener,
    pub(in crate::cluster) identity: crate::http::lan_identity::LanIdentity,
    pub(in crate::cluster) hello: HelloReceipt,
    membership: String,
}

impl Peer {
    async fn new() -> Self {
        let directory = tempfile::tempdir().unwrap();
        let link = Arc::new(Link::new(
            directory.path(),
            HostIdentity {
                host_id: crate::ids::new_session_uuid(),
                incarnation: crate::ids::new_session_uuid(),
            },
        ));
        let peer = Self::joined(link, directory.path()).await;
        Self {
            _directory: Some(directory),
            ..peer
        }
    }

    pub(in crate::cluster) async fn joined(link: Arc<Link>, directory: &Path) -> Self {
        let host = crate::ids::new_session_uuid();
        let membership = crate::ids::new_session_uuid();
        let credential = link
            .store
            .issue(IssueParams {
                protocol: PROTOCOL,
                r#for: host.clone(),
                name: "peer".into(),
                membership: membership.clone(),
            })
            .await
            .unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let identity = crate::http::lan_identity::LanIdentity::load(
            &directory.join("tls.der"),
            "127.0.0.1".into(),
        )
        .unwrap();
        link.store
            .accept(AcceptParams {
                protocol: PROTOCOL,
                host: host.clone(),
                name: "peer".into(),
                membership: membership.clone(),
                pin: identity.spki_sha256.clone(),
                routes: vec![format!("wss://{}/ws", listener.local_addr().unwrap())],
                credential,
            })
            .await
            .unwrap();
        Self {
            _directory: None,
            link,
            listener,
            identity,
            membership,
            hello: HelloReceipt {
                protocol: PROTOCOL,
                version: "test".into(),
                host,
                incarnation: crate::ids::new_session_uuid(),
                capabilities: CAPABILITIES.iter().map(|value| (*value).into()).collect(),
                routes: vec![],
                load: HostLoad {
                    cpu_percent: None,
                    memory_pressure: None,
                    active_agents: 0,
                },
            },
        }
    }
}

pub(in crate::cluster) type PeerSocket =
    WebSocketStream<tokio_rustls::server::TlsStream<tokio::net::TcpStream>>;

pub(in crate::cluster) async fn accept_peer(
    listener: &TcpListener,
    identity: &crate::http::lan_identity::LanIdentity,
    hello: &HelloReceipt,
) -> PeerSocket {
    let (stream, _) = listener.accept().await.unwrap();
    let stream = identity.acceptor.accept(stream).await.unwrap();
    let mut socket = tokio_tungstenite::accept_async(stream).await.unwrap();
    socket
        .send(Message::Text(json!({"method":"daemon/ready"}).to_string()))
        .await
        .unwrap();
    let request = receive(&mut socket).await;
    assert_eq!(request["method"], "cluster/hello");
    reply(&mut socket, &request, serde_json::to_value(hello).unwrap()).await;
    socket
}

pub(in crate::cluster) async fn receive(socket: &mut PeerSocket) -> Value {
    loop {
        match socket.next().await.unwrap().unwrap() {
            Message::Text(text) => return serde_json::from_str(&text).unwrap(),
            Message::Pong(_) => {}
            message => panic!("unexpected peer message: {message:?}"),
        }
    }
}

pub(in crate::cluster) async fn reply(socket: &mut PeerSocket, request: &Value, result: Value) {
    socket
        .send(Message::Text(
            json!({"jsonrpc":"2.0","id":request["id"],"result":result}).to_string(),
        ))
        .await
        .unwrap();
}

#[tokio::test]
async fn cluster_peer_restart_evicts_cached_connection_before_immediate_inventory() {
    let Peer {
        _directory,
        link,
        listener,
        identity,
        hello,
        membership,
    } = Peer::new().await;
    let host = hello.host.clone();
    let (restart, restarting) = tokio::sync::oneshot::channel();
    let (closed, observed_close) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let mut socket = accept_peer(&listener, &identity, &hello).await;
        let request = receive(&mut socket).await;
        assert_eq!(request["method"], "agent/cluster/inventory");
        reply(&mut socket, &request, json!({"agents":[],"generation":1})).await;
        restarting.await.unwrap();
        socket.close(None).await.unwrap();
        drop(socket);
        closed.send(()).unwrap();
        let mut socket = accept_peer(&listener, &identity, &hello).await;
        let request = receive(&mut socket).await;
        assert_eq!(request["method"], "agent/cluster/inventory");
        reply(&mut socket, &request, json!({"agents":[],"generation":2})).await;
    });
    assert_eq!(
        link.call(&host, "agent/cluster/inventory", json!({}))
            .await
            .unwrap()["generation"],
        1
    );
    let slot = link.connections.lock().await[&membership].clone();
    assert!(slot.lock().await.is_some());
    restart.send(()).unwrap();
    observed_close.await.unwrap();
    tokio::time::timeout(Duration::from_secs(2), async {
        while slot.lock().await.is_some() {
            tokio::task::yield_now().await;
        }
    })
    .await
    .expect("idle reader evicts the closed socket without a caller");
    assert_eq!(
        link.call(&host, "agent/cluster/inventory", json!({}))
            .await
            .unwrap()["generation"],
        2
    );
    server.await.unwrap();
}

#[tokio::test]
async fn cluster_transport_reconnect_preserves_mutation_uncertainty() {
    for (method, fail_before_send, attempts) in [
        ("agent/cluster/inventory", false, 2),
        ("agent/jobs/admit", false, 1),
        ("agent/jobs/admit", true, 2),
    ] {
        let Peer {
            _directory,
            link,
            listener,
            identity,
            hello,
            ..
        } = Peer::new().await;
        let host = hello.host.clone();
        let (finished, call_finished) = tokio::sync::oneshot::channel();
        let server = tokio::spawn(async move {
            if fail_before_send {
                let (stream, _) = listener.accept().await.unwrap();
                drop(stream);
            } else {
                let mut socket = accept_peer(&listener, &identity, &hello).await;
                let request = receive(&mut socket).await;
                assert_eq!(request["method"], method);
                drop(socket);
            }
            if attempts == 2 {
                let mut socket = accept_peer(&listener, &identity, &hello).await;
                let request = receive(&mut socket).await;
                assert_eq!(request["method"], method);
                reply(&mut socket, &request, json!({"accepted":true})).await;
            } else {
                tokio::select! {
                    _ = listener.accept() => panic!("a transmitted mutation must not reconnect"),
                    _ = call_finished => {},
                }
            }
        });
        let result = link.call(&host, method, json!({})).await;
        let _ = finished.send(());
        if attempts == 1 {
            let error = result.unwrap_err();
            assert_eq!(error.class, ErrorClass::Uncertain);
            assert!(error.transmitted);
        } else {
            assert_eq!(result.unwrap()["accepted"], true);
        }
        server.await.unwrap();
    }
}

#[tokio::test]
async fn cluster_peer_application_error_keeps_the_connection_and_reachability() {
    let Peer {
        _directory,
        link,
        listener,
        identity,
        hello,
        ..
    } = Peer::new().await;
    let host = hello.host.clone();
    let server = tokio::spawn(async move {
        let mut socket = accept_peer(&listener, &identity, &hello).await;
        let request = receive(&mut socket).await;
        assert_eq!(request["method"], "agent/cluster/inventory");
        socket.send(Message::Text(json!({"id":request["id"],"error":{"code":-32600,"message":"broken historical source","data":{"class":"unavailable"}}}).to_string())).await.unwrap();
        let request = receive(&mut socket).await;
        assert_eq!(request["method"], "agent/cluster/inventory");
        reply(
            &mut socket,
            &request,
            json!({"agents":[],"nextCursor":null}),
        )
        .await;
    });
    assert_eq!(
        link.call(&host, "cluster/hello", json!({})).await.unwrap()["host"],
        host
    );
    let error = link
        .call(&host, "agent/cluster/inventory", json!({}))
        .await
        .unwrap_err();
    assert!(matches!(error.cause, Failure::Peer(_)));
    assert_eq!(error.coverage_state(), "unavailable");
    assert_eq!(
        link.members().await.unwrap()[0].reachability.state,
        ReachabilityState::Reachable
    );
    assert_eq!(
        link.call(&host, "agent/cluster/inventory", json!({}))
            .await
            .unwrap()["agents"],
        json!([])
    );
    server.await.unwrap();
}

#[tokio::test(start_paused = true)]
async fn cluster_busy_slot_uses_the_shared_deadline_without_reachability_failure() {
    let Peer {
        _directory,
        link,
        hello,
        membership,
        ..
    } = Peer::new().await;
    let slot = Arc::new(Mutex::new(None));
    link.connections
        .lock()
        .await
        .insert(membership, slot.clone());
    let _guard = slot.lock().await;
    let started = tokio::time::Instant::now();
    let error = link
        .call(&hello.host, "cluster/hello", json!({}))
        .await
        .unwrap_err();
    assert_eq!(started.elapsed(), Duration::from_secs(8));
    assert!(matches!(error.cause, Failure::Local));
    assert!(!error.transmitted);
    assert_eq!(
        link.members().await.unwrap()[0].reachability.state,
        ReachabilityState::Unknown
    );
}

#[tokio::test]
async fn cluster_configured_route_precedes_retained_join_routes() {
    let Peer {
        _directory,
        link,
        listener: retained,
        identity,
        hello,
        ..
    } = Peer::new().await;
    let configured = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let host = hello.host.clone();
    let route = format!("wss://{}/ws", configured.local_addr().unwrap());
    link.configure_routes(HashMap::from([(host.clone(), route.clone())]))
        .unwrap();
    let routes = link.members().await.unwrap()[0].routes.clone();
    assert_eq!(
        routes,
        vec![
            route.clone(),
            format!("wss://{}/ws", retained.local_addr().unwrap())
        ]
    );
    assert_eq!(
        link.routes_for(&host, std::slice::from_ref(&route)),
        vec![route]
    );
    let server = tokio::spawn(async move { accept_peer(&configured, &identity, &hello).await });
    assert_eq!(
        link.call(&host, "cluster/hello", json!({})).await.unwrap()["host"],
        host
    );
    server.await.unwrap();
}

#[tokio::test]
async fn cluster_fault_old_member_is_unsupported_before_admission_is_sent() {
    let Peer {
        _directory,
        link,
        listener,
        identity,
        mut hello,
        membership,
    } = Peer::new().await;
    hello.capabilities = vec!["cluster.v1".into()];
    let host = hello.host.clone();
    let server = tokio::spawn(async move {
        let mut socket = accept_peer(&listener, &identity, &hello).await;
        assert!(matches!(
            socket.next().await,
            None | Some(Err(_)) | Some(Ok(Message::Close(_)))
        ));
    });
    let error = link
        .call(&host, "agent/jobs/admit", json!({}))
        .await
        .unwrap_err();
    assert_eq!(error.class, ErrorClass::Unsupported);
    assert!(!error.transmitted);
    link.forget(&membership).await;
    server.await.unwrap();
}

#[tokio::test]
async fn cluster_lost_removal_ack_reconciles_only_exact_tombstone_evidence() {
    for exact in [false, true] {
        let Peer {
            _directory,
            link,
            listener,
            identity,
            hello,
            membership,
        } = Peer::new().await;
        let host = hello.host.clone();
        link.store
            .remove(
                RemoveParams {
                    protocol: PROTOCOL,
                    host: host.clone(),
                    membership: membership.clone(),
                },
                true,
            )
            .await
            .unwrap();
        let removed_from = if exact {
            link.identity.read().await.host_id.clone()
        } else {
            crate::ids::new_session_uuid()
        };
        let data = json!({"class":"refused","kind":"membership_removed","host":removed_from,"membership":membership});
        let server = tokio::spawn(async move {
            let mut socket = accept_peer(&listener, &identity, &hello).await;
            let request = receive(&mut socket).await;
            assert_eq!(request["method"], "cluster/removed");
            socket.send(Message::Text(json!({"jsonrpc":"2.0","id":request["id"],"error":{"code":-32000,"message":"membership removed","data":data}}).to_string())).await.unwrap();
        });
        let error = link
            .call(&host, "cluster/removed", json!({}))
            .await
            .unwrap_err();
        assert_eq!(error.class, ErrorClass::Refused);
        assert_eq!(
            link.store.is_removed(&host, &membership).await.unwrap(),
            exact
        );
        server.await.unwrap();
    }
}

#[tokio::test]
async fn discarding_a_dead_connection_while_its_reader_waits_wakes_the_member() {
    let Peer {
        _directory,
        link,
        listener,
        identity,
        hello,
        membership,
    } = Peer::new().await;
    let host = hello.host.clone();
    let (close, closing) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        let mut socket = accept_peer(&listener, &identity, &hello).await;
        closing.await.unwrap();
        socket.close(None).await.unwrap();
    });
    link.call(&host, "cluster/hello", json!({})).await.unwrap();
    let slot = link.connections.lock().await[&membership].clone();
    let mut cached = slot.lock().await;
    let wakes = link.member_wakes(&host).await;
    close.send(()).unwrap();
    let connection = cached.as_ref().unwrap();
    connection
        .request(0, String::new(), Arc::default())
        .await
        .unwrap_err();
    assert!(!connection.is_alive());
    assert!(!wakes.has_changed().unwrap());
    cached.take();
    assert!(wakes.has_changed().unwrap());
    server.await.unwrap();
}
