//! The host side of qemu-guest-agent against a scripted agent.

use super::*;
use std::cell::RefCell;

thread_local! {
    /// What the agent handed to the NAT. The real slot is shared by all tests of this process.
    static FORWARDED: RefCell<Vec<Vec<PortForward>>> = const { RefCell::new(Vec::new()) };
}

fn forward(forwards: Vec<PortForward>) {
    FORWARDED.with_borrow_mut(|sent| sent.push(forwards));
}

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
        let agent = QemuGuestAgent::new(ctl.display().to_string(), resumed, forward);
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
        self.ask("exec", id, &[script]);
    }

    fn ask(&self, verb: &str, id: &str, fields: &[&str]) {
        let fields: Vec<_> = fields.iter().map(|field| base64_encode(field.as_bytes())).collect();
        let line = format!("BVQGA {verb} {id} 60 {}\n", fields.join(" "));
        let old = std::fs::read(&self.ctl).unwrap();
        std::fs::write(&self.ctl, [old, line.into_bytes()].concat()).unwrap();
    }

    fn append(&self, line: &str) {
        let old = std::fs::read_to_string(&self.ctl).unwrap();
        std::fs::write(&self.ctl, old + line).unwrap();
    }

    fn shut_down(&self) {
        self.append("BVQGA shutdown\n");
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

/// Settings changes port forwards while Linux runs, with or without its agent. A restart of Linux makes a
/// new helper with the launch's forwards, so it takes the newest ones from the file.
#[test]
fn port_forwards_go_to_the_nat_without_the_agent_and_again_after_a_restart() {
    let mut rig = Rig::new("netforward", false);
    let ports = |pairs: &[(u16, u16)]| -> Vec<PortForward> {
        pairs.iter().map(|&(host, guest)| PortForward { host, guest }).collect()
    };
    rig.append("BVNETFORWARD 2222:22, 8080:80\n");
    rig.step(TICK, b"");
    assert_eq!(FORWARDED.take(), [ports(&[(2222, 22), (8080, 80)])]);

    let restart = || QemuGuestAgent::new(rig.ctl.display().to_string(), false, forward);
    rig.append("BVNETFORWARD 3000:3000\nBVQGA shutdown\n");
    restart();
    assert_eq!(FORWARDED.take(), [ports(&[(3000, 3000)])], "only the newest");
    rig.append("BVNETFORWARD \n");
    restart();
    assert_eq!(FORWARDED.take(), [ports(&[])], "all removed");
}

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
    assert!(rig.agent.job.is_none() && rig.agent.in_flight.is_none());
    for _ in 0..50 {
        assert_eq!(rig.step(TICK, b""), None);
    }
    assert_eq!(rig.count("guest-exec"), 1);
}

#[test]
fn a_shutdown_the_agent_could_not_take_in_time_is_dropped() {
    for (late, sent) in [(false, 1), (true, 0)] {
        let mut rig = Rig::new("shutdown", false);
        rig.connect();
        rig.shut_down();
        rig.step(TICK, &[AGENT_PORT_CLOSED]);
        if late {
            rig.step(SHUTDOWN_WAIT, b"");
        }
        let reply = rig.sync_reply();
        rig.step(TICK, &reply);
        rig.step(TICK, b"");
        assert_eq!(rig.count("guest-shutdown"), sent, "late: {late}");
    }
}

#[test]
fn a_clock_the_agent_lost_is_set_again() {
    let mut rig = Rig::new("lost-clock", true);
    assert_eq!(rig.connect().unwrap()["execute"], "guest-set-time");
    rig.step(TICK, &[AGENT_PORT_CLOSED]);
    let reply = rig.sync_reply();
    assert_eq!(rig.step(TICK, &reply).unwrap()["execute"], "guest-set-time");
    rig.step(TICK, b"{\"return\": {}}\n");
    assert_eq!(rig.step(TICK, b""), None);
}

/// qemu-ga answers the 0xff before a sync with an error of its own. After it
/// restarted under a script, that error is not the script's: it may have run.
#[test]
fn the_error_for_the_sync_byte_does_not_answer_a_lost_script() {
    let mut rig = Rig::new("stray", false);
    rig.connect();
    rig.exec("a", "touch /x");
    assert_eq!(rig.step(TICK, b"").unwrap()["execute"], "guest-exec");
    let sync = rig.step(TICK, &[AGENT_PORT_CLOSED]).unwrap();
    assert_eq!(sync["execute"], "guest-sync-delimited");
    let error = b"{\"error\": {\"class\": \"GenericError\", \"desc\": \"JSON parse error, stray '\xc3\xbf'\"}}\n";
    assert_eq!(rig.step(TICK, error), None);
    assert!(rig.agent.in_flight.is_some(), "only the sync's answer says that the reply is lost");
    let reply = rig.sync_reply();
    rig.step(TICK, &reply);
    assert!(rig.agent.job.is_none());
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

/// A Linux with one file system: what the guest-file-* calls do to it.
#[derive(Default)]
struct Files {
    files: std::collections::BTreeMap<String, Vec<u8>>,
    open: std::collections::BTreeMap<i64, (String, usize)>,
    next: i64,
}

impl Files {
    fn answer(&mut self, request: &Value) -> Vec<u8> {
        let arguments = &request["arguments"];
        let handle = arguments["handle"].as_i64().unwrap_or(-1);
        let value = match request["execute"].as_str().unwrap() {
            "guest-exec" => {
                assert_eq!((&arguments["path"], &arguments["arg"][0]), (&json!("/usr/bin/test"), &json!("-f")));
                let regular = self.files.contains_key(arguments["arg"][1].as_str().unwrap());
                json!({"pid": i64::from(!regular)})
            }
            "guest-exec-status" => json!({"exited": true, "exitcode": arguments["pid"]}),
            "guest-file-open" => {
                let path = arguments["path"].as_str().unwrap().to_string();
                match arguments["mode"].as_str().unwrap() {
                    "r" | "rb" if !self.files.contains_key(&path) => {
                        return b"{\"error\": {\"class\": \"GenericError\", \"desc\": \"No such file\"}}\n".to_vec();
                    }
                    "ab" => drop(self.files.entry(path.clone()).or_default()),
                    "r" | "rb" => {}
                    mode => panic!("{mode} can lose what is there"),
                }
                self.next += 1;
                self.open.insert(self.next, (path, 0));
                json!(self.next)
            }
            "guest-file-close" => {
                self.open.remove(&handle).unwrap();
                json!({})
            }
            call => {
                let (path, at) = self.open.get_mut(&handle).unwrap();
                let file = self.files.get_mut(path).unwrap();
                match call {
                    "guest-file-seek" => json!({"position": file.len(), "eof": false}),
                    "guest-file-write" => {
                        let data = base64_decode(arguments["buf-b64"].as_str().unwrap()).unwrap();
                        file.extend(&data);
                        json!({"count": data.len(), "eof": false})
                    }
                    "guest-file-read" => {
                        let end = file.len().min(*at + arguments["count"].as_u64().unwrap() as usize);
                        let data = &file[std::mem::replace(at, end)..end];
                        // A full read need not discover EOF until the next call. GuestFileRead
                        // can omit the optional buf-b64 when no bytes were read.
                        if data.is_empty() {
                            json!({"count": 0, "eof": true})
                        } else {
                            json!({"count": data.len(), "buf-b64": base64_encode(data),
                                "eof": data.len() < arguments["count"].as_u64().unwrap() as usize})
                        }
                    }
                    call => panic!("{call}"),
                }
            }
        };
        format!("{}\n", json!({"return": value})).into_bytes()
    }

    /// Answer until the agent has nothing more to ask.
    fn serve(&mut self, rig: &mut Rig) {
        let mut request = rig.step(TICK, b"");
        while let Some(call) = request {
            let answer = self.answer(&call);
            request = rig.step(TICK, &answer);
        }
        assert!(rig.agent.job.is_none() && self.open.is_empty(), "every file is closed");
    }
}

#[test]
fn a_file_goes_to_linux_and_back_and_replaces_nothing() {
    let mut rig = Rig::new("copy", false);
    rig.connect();
    let folder = std::env::temp_dir().join(format!("bridgevm-qga-files-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&folder);
    std::fs::create_dir_all(&folder).unwrap();
    let path = |name: &str| folder.join(name).display().to_string();
    let mut linux = Files::default();
    // Whole chunks, a part of one, and nothing.
    for (name, len) in [("two", 512 << 10), ("part", 300_001), ("empty", 0)] {
        let data: Vec<u8> = (0..len).map(|at| (at * 7 % 251) as u8).collect();
        std::fs::write(path(name), &data).unwrap();
        let (there, back) = (format!("/x/{name}"), path(&format!("{name}.back")));
        rig.ask("put", name, &[&path(name), &there]);
        linux.serve(&mut rig);
        assert!(linux.files[&there] == data, "{name}");
        rig.ask("get", name, &[&there, &back]);
        linux.serve(&mut rig);
        assert!(std::fs::read(&back).unwrap() == data, "{name}");
    }

    let kept = linux.files.clone();
    rig.ask("put", "again", &[&path("part"), "/x/two"]);
    linux.serve(&mut rig);
    assert!(linux.files == kept);
    let writes = rig.count("guest-file-write");
    rig.ask("get", "again", &["/x/two", &path("part")]);
    linux.serve(&mut rig);
    assert_eq!(std::fs::metadata(path("part")).unwrap().len(), 300_001);
    // A folder or a device: it is never opened.
    let opens = rig.count("guest-file-open");
    rig.ask("get", "device", &["/dev/zero", &path("device")]);
    linux.serve(&mut rig);
    assert!(rig.count("guest-file-open") == opens && !folder.join("device").exists());
    // Not absolute, a folder, a symbolic link: Linux is not asked.
    std::os::unix::fs::symlink(path("part"), path("link")).unwrap();
    let asked = rig.sent.len();
    for (mac, there) in [(path("part"), "x"), (path("."), "/x/new"), (path("link"), "/x/new")] {
        rig.ask("put", "bad", &[&mac, there]);
        assert_eq!(rig.step(TICK, b""), None);
    }
    assert_eq!((rig.sent.len(), rig.count("guest-file-write")), (asked, writes));

    // Reject a sparse oversized file before Linux creates a partial upload.
    let huge = std::fs::File::create(path("huge")).unwrap();
    huge.set_len((4 << 30) + 1).unwrap();
    rig.ask("put", "huge", &[&path("huge"), "/x/huge"]);
    assert!(rig.step(TICK, b"").is_none());

    // The time limit ends a get halfway: no part stays, and Linux's file is closed.
    rig.ask("get", "late", &["/x/two", &path("late")]);
    let mut open = rig.step(TICK, b"").unwrap();
    while open["execute"] != "guest-file-open" {
        let answer = linux.answer(&open);
        open = rig.step(TICK, &answer).unwrap();
    }
    let answer = linux.answer(&open);
    let read = rig.step(TICK, &answer).unwrap();
    assert!(folder.join("late").exists());
    let answer = linux.answer(&read);
    let close = rig.step(Duration::from_secs(60), &answer).unwrap();
    linux.answer(&close);
    assert!(linux.open.is_empty() && !folder.join("late").exists());
    std::fs::remove_dir_all(&folder).unwrap();
}

#[test]
fn editing_a_mac_file_during_a_linux_upload_does_not_send_a_mixed_copy() {
    let mut rig = Rig::new("put-edited", false);
    rig.connect();
    let mut linux = Files::default();
    let path = rig.ctl.with_extension("source");
    let len = 300_000;
    std::fs::write(&path, vec![b'a'; len]).unwrap();
    rig.ask("put", "edited", &[path.to_str().unwrap(), "/doc"]);
    let mut request = rig.step(TICK, b"");
    while let Some(call) = request {
        let reply = linux.answer(&call);
        if call["execute"] == "guest-file-write" && rig.count("guest-file-write") == 1 {
            assert!(!linux.files["/doc"].is_empty() && linux.files["/doc"].len() < len);
            let mut file = std::fs::File::create(&path).unwrap();
            std::io::Write::write_all(&mut file, &vec![b'b'; len]).unwrap();
            file.set_modified(UNIX_EPOCH + Duration::from_secs(1_000_000)).unwrap();
        }
        request = rig.step(TICK, &reply);
    }
    std::fs::remove_file(path).unwrap();
    assert_eq!(rig.count("guest-file-write"), 1, "the second chunk was from a different save");
    // A local failure queues a close for the next service tick.
    let close = rig.step(TICK, b"").unwrap();
    assert_eq!(close["execute"], "guest-file-close");
    assert!(rig.step(TICK, &linux.answer(&close)).is_none());
    assert!(linux.open.is_empty());
}

#[test]
fn a_linux_download_interrupted_by_stop_or_timeout_removes_only_its_own_partial_file() {
    for replaced in [true, false] {
        let mut rig = Rig::new("interrupted-get", false);
        rig.connect();
        let mut linux = Files::default();
        linux.files.insert("/doc".into(), vec![b'd'; 300_000]);
        let destination = rig.ctl.with_extension("partial");
        let _ = std::fs::remove_file(&destination);
        rig.ask("get", "partial", &["/doc", destination.to_str().unwrap()]);
        let mut call = rig.step(TICK, b"").unwrap();
        while rig.count("guest-file-read") < 2 {
            call = rig.step(TICK, &linux.answer(&call)).unwrap();
        }
        assert_eq!(std::fs::metadata(&destination).unwrap().len(), 256 << 10);
        if replaced {
            std::fs::remove_file(&destination).unwrap();
            std::fs::write(&destination, b"different file").unwrap();
            rig.step(Duration::from_secs(61), b"");
        }
        drop(rig);
        let left = std::fs::read(&destination).ok();
        let _ = std::fs::remove_file(&destination);
        if replaced {
            assert_eq!(left.as_deref(), Some(&b"different file"[..]));
        } else {
            assert!(left.is_none(), "the service stopped but left a partial download behind");
        }
    }
}

#[test]
fn a_short_guest_read_is_not_published_as_a_complete_mac_file() {
    let mut rig = Rig::new("short-read", false);
    rig.connect();
    let mut linux = Files::default();
    linux.files.insert("/doc".into(), b"saved".to_vec());
    let destination = rig.ctl.with_extension("result");
    let _ = std::fs::remove_file(&destination);
    rig.ask("get", "short", &["/doc", destination.to_str().unwrap()]);
    let mut call = rig.step(TICK, b"").unwrap();
    while call["execute"] != "guest-file-read" {
        call = rig.step(TICK, &linux.answer(&call)).unwrap();
    }
    let close = rig.step(TICK, b"{\"return\":{\"count\":5,\"buf-b64\":\"cw==\",\"eof\":true}}\n").unwrap();
    assert_eq!(close["execute"], "guest-file-close");
    assert!(rig.step(TICK, &linux.answer(&close)).is_none());
    let published = destination.exists();
    let _ = std::fs::remove_file(destination);
    assert!(!published, "one decoded byte was accepted as five");
}

/// Ubuntu Desktop's answer, as it came. The clock was right after it.
#[test]
fn a_clock_set_without_hwclock_is_set() {
    let ubuntu = "child process has failed to set hardware clock to system time: \
                  failed to exec '/sbin/hwclock': No such file or directory";
    assert_eq!(clock_line(Some(ubuntu.into())), "BVQGA clock set");
    assert_eq!(clock_line(Some("no".into())), "BVQGA clock failed: no");
}
