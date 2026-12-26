//! The binary end to end: framed requests in, framed events out. The tests need
//! ONNX Runtime, which `nix develop` names in `ALBEDO_ONNXRUNTIME_LIB`.

use serde_json::{Value, json};
use std::io::{Read, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::time::Duration;

const SECRET: &str = "canary-7f3a";

struct Runner {
    child: Child,
    input: Option<ChildStdin>,
    output: ChildStdout,
}

impl Runner {
    fn spawn(args: &[&str], envs: &[(&str, &str)]) -> Runner {
        let mut child = Command::new(env!("CARGO_BIN_EXE_albedo-model"))
            .args(args)
            .envs(envs.iter().copied())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        Runner {
            input: child.stdin.take(),
            output: child.stdout.take().unwrap(),
            child,
        }
    }

    fn start(args: &[&str]) -> Runner {
        assert!(
            std::env::var_os("ALBEDO_ONNXRUNTIME_LIB").is_some(),
            "set ALBEDO_ONNXRUNTIME_LIB to an ONNX Runtime library, or use `nix develop`"
        );
        let mut runner = Runner::spawn(args, &[]);
        assert_eq!(
            runner.receive(),
            Some(json!({"event": "ready", "protocol": 1}))
        );
        runner
    }

    fn send_bytes(&mut self, body: &[u8]) {
        let input = self.input.as_mut().unwrap();
        input
            .write_all(&(body.len() as u32).to_be_bytes())
            .and_then(|()| input.write_all(body))
            .unwrap();
    }

    fn send(&mut self, message: Value) {
        self.send_bytes(message.to_string().as_bytes());
    }

    fn receive(&mut self) -> Option<Value> {
        let mut header = [0; 4];
        self.output.read_exact(&mut header).ok()?;
        let mut body = vec![0; u32::from_be_bytes(header) as usize];
        self.output.read_exact(&mut body).unwrap();
        Some(serde_json::from_slice(&body).unwrap())
    }

    /// The windows of the only running request, and its last event.
    fn answer(&mut self) -> (Vec<Value>, Value) {
        let mut windows = Vec::new();
        loop {
            let event = self.receive().expect("the runner stopped");
            if event["event"] != "window" {
                return (windows, event);
            }
            windows.push(event);
        }
    }

    /// Ends the input. Returns the exit status and standard error.
    fn finish(mut self) -> (Option<i32>, String) {
        self.input = None;
        let mut rest = Vec::new();
        self.output.read_to_end(&mut rest).unwrap();
        let mut errors = String::new();
        let mut stderr = self.child.stderr.take().unwrap();
        stderr.read_to_string(&mut errors).unwrap();
        (self.child.wait().unwrap().code(), errors)
    }
}

fn fixture(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures")
        .join(name)
}

/// A request for a fixture model. Six tokens a window leaves four for text.
fn run(id: u64, model: &str, text: &str) -> Value {
    json!({
        "op": "run",
        "id": id,
        "model": {
            "onnx": fixture(model),
            "tokenizer": fixture("tokenizer.json"),
            "window": 6,
            "overlap": 1,
        },
        "text": text,
    })
}

fn done(id: u64) -> Value {
    json!({"event": "done", "id": id})
}

fn error(id: u64, code: &str) -> Value {
    json!({"event": "error", "id": id, "code": code})
}

#[test]
fn tokens_are_labelled_at_unicode_scalar_offsets() {
    let mut runner = Runner::start(&[]);
    runner.send(run(1, "tokens.onnx", "😀 José Smith met"));
    let (windows, last) = runner.answer();
    assert_eq!(
        windows,
        [json!({
            "event": "window", "id": 1, "start": 0, "end": 16,
            "tokens": [[1, 2, 6, 1], [2, 7, 12, 2]],
        })]
    );
    assert_eq!(last, done(1));
}

#[test]
fn overlapping_windows_reach_the_end_of_the_text() {
    let mut runner = Runner::start(&[]);
    runner.send(run(1, "tokens.onnx", "a b c d e f alice"));
    let (windows, _) = runner.answer();
    let ranges: Vec<_> = windows
        .iter()
        .map(|window| (window["start"].as_u64(), window["end"].as_u64()))
        .collect();
    assert_eq!(ranges, [(Some(0), Some(7)), (Some(6), Some(17))]);
    assert_eq!(windows[1]["tokens"], json!([[3, 12, 17, 1]]));
}

#[test]
fn a_text_classifier_returns_its_scores() {
    let mut runner = Runner::start(&[]);
    runner.send(run(1, "scores.onnx", "alice smith"));
    let (windows, _) = runner.answer();
    assert_eq!(windows[0]["scores"], json!([2.0, 1.0, 1.0]));
}

#[test]
fn a_short_text_does_not_wait_for_a_long_one() {
    for short_model in ["tokens.onnx", "scores.onnx"] {
        let mut runner = Runner::start(&[]);
        runner.send(run(1, "tokens.onnx", &"word ".repeat(200_000)));
        // The first window shows that the long request is running.
        assert_eq!(runner.receive().unwrap()["id"], 1);
        runner.send(run(2, short_model, "alice"));
        loop {
            let event = runner.receive().unwrap();
            assert_ne!(event, done(1), "the long text finished first");
            if event == done(2) {
                break;
            }
        }
    }
}

#[test]
fn a_cancelled_request_stops_and_frees_its_id() {
    let mut runner = Runner::start(&[]);
    runner.send(run(1, "tokens.onnx", &"word ".repeat(200_000)));
    assert_eq!(runner.receive().unwrap()["event"], "window");
    runner.send(json!({"op": "cancel", "id": 1}));
    assert_eq!(runner.answer().1, json!({"event": "cancelled", "id": 1}));
    runner.send(json!({"op": "cancel", "id": 1}));
    runner.send(run(1, "tokens.onnx", "alice"));
    assert_eq!(runner.answer().1, done(1));
}

#[test]
fn a_running_id_cannot_be_reused() {
    let mut runner = Runner::start(&[]);
    runner.send(run(1, "tokens.onnx", &"word ".repeat(200_000)));
    runner.send(run(1, "tokens.onnx", "alice"));
    assert_eq!(runner.answer().1, error(1, "invalid_request"));
    assert_eq!(runner.answer().1, done(1));
}

#[test]
fn an_idle_model_loads_again_while_another_is_in_use() {
    let mut runner = Runner::start(&["--idle-seconds", "1"]);
    for id in 0..12 {
        let model = if id % 11 == 0 {
            "tokens.onnx"
        } else {
            "scores.onnx"
        };
        runner.send(run(id, model, "alice"));
        assert_eq!(runner.answer().1, done(id));
        std::thread::sleep(Duration::from_millis(200));
    }
}

#[test]
fn the_runner_stops_when_its_last_model_is_idle() {
    let mut runner = Runner::start(&["--idle-seconds", "1"]);
    runner.send(run(1, "tokens.onnx", "alice"));
    assert_eq!(runner.answer().1, done(1));
    assert_eq!(runner.receive(), None);
    assert_eq!(runner.child.wait().unwrap().code(), Some(0));
}

#[test]
fn models_that_cannot_run_are_refused_by_code() {
    let mut runner = Runner::start(&[]);
    runner.send(run(1, "absent.onnx", SECRET));
    assert_eq!(runner.answer().1, error(1, "model_missing"));
    runner.send(run(2, "tokenizer.json", SECRET));
    assert_eq!(runner.answer().1, error(2, "model_invalid"));
    // Two of three tokens are the tokenizer's own, so no window could advance.
    let mut stuck = run(3, "tokens.onnx", SECRET);
    stuck["model"]["window"] = json!(3);
    runner.send(stuck);
    assert_eq!(runner.answer().1, error(3, "model_invalid"));
    runner.send(run(4, "tokens.onnx", "alice"));
    assert_eq!(runner.answer().1, done(4));
    let (status, errors) = runner.finish();
    assert_eq!(status, Some(0));
    assert!(!errors.contains(SECRET), "{errors}");
}

#[test]
fn a_frame_outside_the_protocol_stops_the_runner_without_its_text() {
    let mut runner = Runner::start(&[]);
    runner.send(json!({"op": "run", "text": SECRET}));
    assert_eq!(
        runner.receive(),
        Some(json!({"event": "fatal", "code": "invalid_request"}))
    );
    let (status, errors) = runner.finish();
    assert_eq!(status, Some(1));
    assert!(!errors.contains(SECRET), "{errors}");
}

#[test]
fn an_oversized_frame_is_refused_before_it_is_read() {
    let mut runner = Runner::start(&[]);
    let input = runner.input.as_mut().unwrap();
    input.write_all(&u32::MAX.to_be_bytes()).unwrap();
    assert_eq!(runner.receive().unwrap()["code"], "invalid_request");
}

#[test]
fn the_end_of_input_stops_a_running_request() {
    let mut runner = Runner::start(&[]);
    runner.send(run(1, "tokens.onnx", &"word ".repeat(200_000)));
    assert_eq!(runner.receive().unwrap()["event"], "window");
    let (status, errors) = runner.finish();
    assert_eq!(status, Some(0), "{errors}");
}

#[test]
fn a_closed_output_stops_the_runner() {
    let mut runner = Runner::start(&[]);
    runner.send(run(1, "tokens.onnx", &"word ".repeat(200_000)));
    let Runner {
        mut child, output, ..
    } = runner;
    drop(output);
    assert_eq!(child.wait().unwrap().code(), Some(1));
}

#[test]
fn a_missing_runtime_is_fatal() {
    let mut runner = Runner::spawn(&[], &[("ALBEDO_ONNXRUNTIME_LIB", "/nonexistent")]);
    assert_eq!(
        runner.receive(),
        Some(json!({"event": "fatal", "code": "runtime_missing"}))
    );
    assert_eq!(runner.finish().0, Some(1));
}

#[test]
fn unknown_options_print_the_usage() {
    let (status, errors) = Runner::spawn(&["--model", "x"], &[]).finish();
    assert_eq!(status, Some(2));
    assert!(errors.starts_with("usage: "));
}
