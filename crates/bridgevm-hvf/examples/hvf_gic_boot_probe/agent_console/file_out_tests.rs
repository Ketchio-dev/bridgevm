use super::*;
use crate::agent_console::agent_console_tests::tests::harness;

fn base64_encode(bytes: &[u8]) -> String {
    let mut out = String::new();
    base64_encode_into(bytes, &mut out);
    out
}

fn list(entries: &[(u8, u8, u64, &str)]) -> String {
    let lines: String = entries.iter().map(|(dir, top, bytes, path)| format!("{dir}|{top}|{bytes}|7|{path}\n")).collect();
    format!("{} {}", entries.len(), base64_encode(lines.as_bytes()))
}

/// Drives one request: what went out, then `replies` come back.
fn step(h: &mut AgentConsoleHarness, replies: &[String]) -> String {
    let mut sent = String::new();
    let now = Instant::now();
    h.service_enqueue(now);
    h.service_pump_with_sender(now, &mut |bytes| sent.push_str(std::str::from_utf8(bytes).unwrap()));
    for reply in replies {
        h.handle_service_reply_with_sender(reply, now, &mut |_| {});
    }
    sent
}

fn range(path: &str, offset: u64, size: u64, bytes: &[u8]) -> Vec<String> {
    let path = base64_encode(path.as_bytes());
    vec![
        format!("GETBEG {path} {} 1 {offset} {size} 7", bytes.len()),
        format!("GETCHUNK 0 {}", base64_encode(bytes)),
        "GETEND 1".into(),
    ]
}

fn service() -> (AgentConsoleHarness, PathBuf, String) {
    let mut h = harness();
    h.state = AgentConsoleState::Service;
    h.service = true;
    // No heartbeat between the steps.
    h.last_send = Some(Instant::now());
    static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let id = NEXT.fetch_add(1, Ordering::Relaxed);
    let folder = std::env::temp_dir().join(format!("bridgevm-drag-out-{}-{id}/one", std::process::id()));
    let request = format!("one {}", base64_encode(folder.to_str().unwrap().as_bytes()));
    (h, folder, request)
}

#[test]
fn a_dragged_folder_and_file_come_over_and_a_cancel_removes_them() {
    let (mut h, folder, request) = service();
    h.submit_file_out(&request);
    let offered = list(&[(1, 1, 0, r"C:\d"), (0, 0, 3, r"C:\d\in.txt"), (0, 1, 5, r"C:\é.txt")]);
    assert_eq!(step(&mut h, &[format!("OK DRAGOUT {offered}")]), "DRAGOUT\n");
    assert_eq!(std::fs::read_to_string(folder.join("items")).unwrap(), "d 0/d\nf 1/é.txt\n");
    assert!(h.file_out_running());
    assert!(step(&mut h, &range(r"C:\d\in.txt", 0, 3, b"abc")).starts_with("GETRANGE "));
    step(&mut h, &range(r"C:\é.txt", 0, 5, b"hello"));
    assert!(!h.file_out_running());
    assert_eq!(std::fs::read(folder.join("0/d/in.txt")).unwrap(), b"abc");
    assert_eq!(std::fs::read(folder.join("1/é.txt")).unwrap(), b"hello");

    // One named file ("Open on Mac") comes the same way.
    let path = base64_encode(r"C:\é.txt".as_bytes());
    h.submit_file_out(&format!("{request} {path}"));
    assert_eq!(step(&mut h, &["OK DRAGOUT 0 -".into()]), format!("DRAGOUT {path}\n"));

    // The next drag into the same folder, cancelled with a range on the wire: its replies change nothing.
    h.submit_file_out(&request);
    step(&mut h, &[format!("OK DRAGOUT {offered}")]);
    step(&mut h, &[]);
    h.submit_file_out("cancel one");
    assert!(!folder.exists());
    for reply in range(r"C:\d\in.txt", 0, 3, b"abc") {
        h.handle_service_reply_with_sender(&reply, Instant::now(), &mut |_| {});
    }
    assert!(h.in_flight.is_none() && !h.file_out_running() && !folder.exists());
    let _ = std::fs::remove_dir_all(folder.parent().unwrap());
}

#[test]
fn restart_answers_a_file_request_waiting_behind_another_command() {
    // The app waits for this exact id in run.log before allowing another copy.
    const CHILD: &str = "BRIDGEVM_TEST_QUEUED_FILE_OUT";
    if std::env::var_os(CHILD).is_some() {
        let (mut h, _, request) = service();
        h.queue.push_back(ServiceReq::Ctl("whoami".into()));
        assert!(step(&mut h, &[]).starts_with("RUN "));
        h.submit_file_out(&format!("{request} {}", base64_encode(br"C:\report.txt")));
        assert!(h.file_out_running());
        step(&mut h, &["READY WIN v3-share2 dragout".into()]);
        assert!(!h.file_out_running());
        return;
    }
    let test = std::thread::current().name().unwrap().to_owned();
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", &test, "--nocapture"])
        .env(CHILD, "1")
        .output()
        .unwrap();
    assert!(child.status.success());
    let output = String::from_utf8(child.stdout).unwrap();
    assert!(output.contains("BVAGENT re-READY"), "{output}");
    assert_eq!(output.matches("BVAGENT DRAGOUT failed one agent-restarted").count(), 1, "{output}");
}

#[test]
fn a_path_out_of_the_folder_and_no_files_leave_nothing() {
    for reply in [
        format!("OK DRAGOUT {}", list(&[(0, 1, 1, r"C:\..")])),
        "OK DRAGOUT 0 -".into(),
        "ERR DRAGOUT failed".into(),
    ] {
        let (mut h, folder, request) = service();
        h.submit_file_out(&request);
        assert_eq!(step(&mut h, &[reply]), "DRAGOUT\n");
        assert!(!h.file_out_running() && !folder.exists());
        let _ = std::fs::remove_dir_all(folder.parent().unwrap());
    }
}
