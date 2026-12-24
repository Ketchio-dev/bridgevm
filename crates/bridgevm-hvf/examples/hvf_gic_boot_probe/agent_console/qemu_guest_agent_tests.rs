//! The host side of qemu-guest-agent against a scripted agent.

use super::*;

struct Rig {
    agent: QemuGuestAgent,
    ctl: PathBuf,
    now: Instant,
    sent: Vec<Value>,
}

impl Rig {
    fn new(name: &str, resumed: bool) -> Self {
        let ctl = std::env::temp_dir().join(format!("bridgevm-qga-{name}-{}", std::process::id()));
        std::fs::write(&ctl, "BVQGA shutdown\n").unwrap();
        let agent = QemuGuestAgent::new(ctl.display().to_string(), resumed);
        Self { agent, ctl, now: Instant::now(), sent: Vec::new() }
    }

    /// Bytes from the guest, then one service step `later`; the request it sent.
    fn step(&mut self, later: Duration, reply: &[u8]) -> Option<Value> {
        self.now += later;
        self.agent.take_inbound(&mut reply.to_vec());
        let mut sent = Vec::new();
        self.agent.advance(self.now, &mut |bytes| sent.extend_from_slice(bytes));
        let text = sent.strip_prefix(b"\xff").unwrap_or(&sent);
        let request = serde_json::from_slice::<Value>(text).ok();
        self.sent.extend(request.clone());
        request
    }

    fn sync_reply(&self) -> Vec<u8> {
        let id = &self.sent.last().unwrap()["arguments"]["id"];
        format!("{{\"return\": {id}}}\n").into_bytes()
    }

    fn connect(&mut self) -> Option<Value> {
        let sync = self.step(Duration::ZERO, b"").unwrap();
        assert_eq!(sync["execute"], "guest-sync-delimited");
        let reply = [b"\xff".to_vec(), self.sync_reply()].concat();
        self.step(Duration::ZERO, &reply)
    }

    fn exec(&self, id: &str, script: &str) {
        let line = format!("BVQGA exec {id} 60 {}\n", base64_encode(script.as_bytes()));
        let old = std::fs::read(&self.ctl).unwrap();
        std::fs::write(&self.ctl, [old, line.into_bytes()].concat()).unwrap();
    }

    fn count(&self, call: &str) -> usize {
        self.sent.iter().filter(|request| request["execute"] == call).count()
    }
}

impl Drop for Rig {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.ctl);
    }
}

const TICK: Duration = Duration::from_millis(250);

#[test]
fn a_script_runs_once_and_ends_with_its_status() {
    let mut rig = Rig::new("exec", false);
    assert_eq!(rig.connect(), None, "a line from an earlier boot is not run");
    rig.exec("a", "echo 'x'");
    rig.exec("b", "true");
    let start = rig.step(TICK, b"").unwrap();
    assert_eq!(start["arguments"]["arg"], json!(["-c", "echo 'x'"]));
    assert_eq!(rig.step(TICK, b""), None, "one request at a time");
    let status = rig.step(TICK, b"{\"return\": {\"pid\": 7}}\n").unwrap();
    assert_eq!(status["arguments"]["pid"], 7);
    let again = rig.step(TICK, b"{\"return\": {\"exited\": false}}\n").unwrap();
    assert_eq!(again["execute"], "guest-exec-status");
    let next = rig.step(TICK, b"{\"return\": {\"exited\": true, \"exitcode\": 3, \"out-data\": \"eAo=\"}}\n");
    assert_eq!(next.unwrap()["arguments"]["arg"][1], "true");
}

/// The agent answers in order: a sync answered after the request says that the
/// request's own reply is lost, and the command may have run.
#[test]
fn a_lost_reply_never_runs_a_script_twice() {
    let mut rig = Rig::new("lost", false);
    rig.connect();
    rig.exec("a", "touch /x");
    assert_eq!(rig.step(TICK, b"").unwrap()["execute"], "guest-exec");
    let sync = rig.step(REPLY_WAIT, b"").unwrap();
    assert_eq!(sync["execute"], "guest-sync-delimited");
    let reply = [b"\xff".to_vec(), rig.sync_reply()].concat();
    assert_eq!(rig.step(TICK, &reply), None);
    assert!(rig.agent.exec.is_none() && rig.agent.in_flight.is_none());
    for _ in 0..50 {
        assert_eq!(rig.step(TICK, b""), None);
    }
    assert_eq!(rig.count("guest-exec"), 1);
}

#[test]
fn a_closed_port_drops_half_a_reply_and_a_stale_sync_is_not_an_answer() {
    let mut rig = Rig::new("closed", false);
    rig.connect();
    let stale = rig.sync_reply();
    let sync = rig.step(TICK, b"{\"return\": {\"pi\xff").unwrap();
    assert_eq!(sync["execute"], "guest-sync-delimited");
    rig.step(TICK, &stale);
    assert!(rig.agent.syncing.is_some());
    let reply = rig.sync_reply();
    rig.step(TICK, &reply);
    assert!(rig.agent.syncing.is_none() && rig.agent.ready);
    // Bytes that are no reply at all change nothing.
    rig.step(TICK, b"\x00{]\n[1,2]\n{\"return\": 5}\n{\"error\": 3}\n");
    assert!(rig.agent.syncing.is_none());
}

#[test]
fn the_clock_is_set_after_a_resume_or_a_pause_only() {
    let mut rig = Rig::new("clock", true);
    let set = rig.connect().unwrap();
    assert_eq!(set["execute"], "guest-set-time");
    let guest = Duration::from_nanos(set["arguments"]["time"].as_u64().unwrap());
    let host = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    assert!(host.abs_diff(guest) < Duration::from_secs(30));
    assert_eq!(rig.step(TICK, b"{\"return\": {}}\n"), None);
    rig.agent.note_vm_pause(Duration::from_secs(9));
    assert_eq!(rig.step(TICK, b"").unwrap()["execute"], "guest-set-time");
}
