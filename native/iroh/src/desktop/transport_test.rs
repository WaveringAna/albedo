use super::*;
use albedo_iroh::verify_proof;
use iroh::SecretKey;
use serde_json::{Value, json};

struct Renderer {
    commands: mpsc::Sender<Command>,
    events: mpsc::Receiver<Event>,
}

impl Renderer {
    async fn send(&self, command: Value) {
        self.commands
            .send(serde_json::from_value(command).unwrap())
            .await
            .unwrap();
    }

    async fn next(&mut self) -> Value {
        serde_json::to_value(self.events.recv().await.unwrap()).unwrap()
    }
}

async fn accept(server: &Endpoint, grant: Grant) -> Connection {
    let peer = server.accept().await.unwrap().await.unwrap();
    let (mut send, mut recv) = peer.accept_bi().await.unwrap();
    let sign_in: SignIn = read_json(&mut recv).await.unwrap();
    assert_eq!(sign_in.hello.purpose, Purpose::Connect);
    verify_proof(&peer, server.id(), &sign_in).unwrap();
    write_json(&mut send, &grant).await.unwrap();
    send.finish().unwrap();
    peer
}

async fn exercise(mut renderer: Renderer, peer: Connection) {
    assert_eq!(renderer.next().await, json!({"type":"connected"}));
    renderer
        .send(json!({"type":"socket", "id":1, "path":"/events"}))
        .await;
    let (mut socket, mut incoming) = peer.accept_bi().await.unwrap();
    let request: Request = read_json(&mut incoming).await.unwrap();
    assert!(matches!(request, Request::Socket { .. }));
    write_json(
        &mut socket,
        &Response {
            status: 101,
            headers: vec![],
        },
    )
    .await
    .unwrap();
    assert_eq!(renderer.next().await["status"], 101);

    // A pending read must block neither writes nor other streams.
    renderer.send(json!({"type":"read", "id":1})).await;
    renderer
        .send(json!({"type":"send", "id":1, "data":"YWJj", "text":true}))
        .await;
    assert_eq!(
        read_socket_message(&mut incoming).await.unwrap(),
        Some(SocketMessage::Text("abc".into()))
    );
    assert_eq!(renderer.next().await, json!({"type":"sent", "id":1}));
    renderer
        .send(json!({
            "type": "request", "id": 2, "method": "POST", "path": "/sample",
            "body_bytes": 3, "headers": []
        }))
        .await;
    let (mut send, mut recv) = peer.accept_bi().await.unwrap();
    let Request::Http(request) = read_json(&mut recv).await.unwrap() else {
        panic!("expected HTTP on the second stream")
    };
    assert!(
        request
            .headers
            .contains(&("accept-encoding".into(), "zstd".into()))
    );
    for data in ["YQ==", "YmM="] {
        assert_eq!(renderer.next().await, json!({"type":"upload", "id":2}));
        renderer
            .send(json!({"type":"body", "id":2, "data":data}))
            .await;
    }
    assert_eq!(recv.read_to_end(3).await.unwrap(), b"abc");
    let headers = vec![("content-encoding".into(), "zstd".into())];
    write_json(
        &mut send,
        &Response {
            status: 200,
            headers,
        },
    )
    .await
    .unwrap();
    let coded =
        ruzstd::encoding::compress_to_vec(&b"xyz"[..], ruzstd::encoding::CompressionLevel::Fastest);
    send.write_all(&coded).await.unwrap();
    send.finish().unwrap();
    assert_eq!(
        renderer.next().await,
        json!({"type":"response", "id":2, "status":200, "headers":[]})
    );

    // The queued HTTP body needs its own credit. Socket reads do not grant it.
    write_socket_message(&mut socket, SocketKind::Binary, b"cd")
        .await
        .unwrap();
    assert_eq!(
        renderer.next().await,
        json!({"type":"chunk", "id":1, "text":false, "data":"Y2Q="})
    );
    renderer.send(json!({"type":"read", "id":1})).await;
    renderer.send(json!({"type":"cancel", "id":1})).await;
    assert!(socket.stopped().await.unwrap().is_some());
    renderer.send(json!({"type":"read", "id":2})).await;
    assert_eq!(
        renderer.next().await,
        json!({"type":"chunk", "id":2, "data":"eHl6"})
    );
    renderer.send(json!({"type":"read", "id":2})).await;
    assert_eq!(renderer.next().await, json!({"type":"end", "id":2}));

    // The peer can reject an upload before the renderer answers the first pull.
    renderer
        .send(json!({
            "type": "request", "id": 3, "method": "POST", "path": "/sample",
            "body_bytes": 1, "headers": []
        }))
        .await;
    assert_eq!(renderer.next().await, json!({"type":"upload", "id":3}));
    let (mut send, mut recv) = peer.accept_bi().await.unwrap();
    let _: Request = read_json(&mut recv).await.unwrap();
    let refusal = Response {
        status: 413,
        headers: vec![],
    };
    write_json(&mut send, &refusal).await.unwrap();
    send.finish().unwrap();
    assert_eq!(renderer.next().await["status"], 413);
    renderer
        .send(json!({"type":"body", "id":3, "data":"YQ=="}))
        .await;
    renderer.send(json!({"type":"read", "id":3})).await;
    assert_eq!(renderer.next().await, json!({"type":"end", "id":3}));
}

#[tokio::test]
async fn signed_direct_connection_multiplexes_only_after_admission() {
    let server = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Disabled)
        .alpns(vec![ALPN.to_vec()])
        .bind()
        .await
        .unwrap();
    let client = Endpoint::builder(presets::Minimal)
        .relay_mode(RelayMode::Disabled)
        .bind()
        .await
        .unwrap();
    let signer = SecretKey::generate();
    for grant in [Grant::Denied, Grant::Unavailable, Grant::Accepted] {
        timeout(Duration::from_secs(5), async {
            let (commands, mut input) = mpsc::channel(4);
            let (output, events) = mpsc::channel(4);
            let mut renderer = Renderer { commands, events };
            let hello = Hello {
                signer: signer.public(),
                purpose: Purpose::Connect,
            };
            let sign = async {
                let event = renderer.next().await;
                assert_eq!(event["type"], "sign");
                let proof = signer.sign(&STANDARD.decode(event["data"].as_str().unwrap()).unwrap());
                renderer
                    .send(json!({"type":"proof", "data":STANDARD.encode(proof.to_bytes())}))
                    .await;
            };
            let (result, peer, ()) = tokio::join!(
                connect(&client, server.addr(), hello, &mut input, &output),
                accept(&server, grant),
                sign,
            );
            if grant != Grant::Accepted {
                let error = result.unwrap_err();
                assert_eq!(
                    error.name,
                    if grant == Grant::Denied {
                        "IrohGrantDenied"
                    } else {
                        "IrohTransportError"
                    }
                );
                return;
            }
            let connection = result.unwrap();
            assert!(
                connection
                    .paths()
                    .iter()
                    .any(|path| path.is_ip() && path.is_selected())
            );
            let (result, ()) = tokio::join!(
                ipc::multiplex(&connection, &mut input, &output),
                exercise(renderer, peer)
            );
            result.unwrap();
        })
        .await
        .unwrap();
    }
    tokio::join!(client.close(), server.close());
}
