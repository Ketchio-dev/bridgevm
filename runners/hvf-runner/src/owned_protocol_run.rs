//! Product stdin/stdout ownership boundary over the shared typed execution core.
use super::{execution, signals};
use anyhow::{bail, Context, Result};
use bridgevm_hvf_runtime::{prepare, LaunchManifest, RuntimeControl, RuntimeError};
use sha2::{Digest, Sha256};
use std::cell::RefCell;
use std::path::Path;
#[path = "owned_protocol_channel.rs"]
mod channel;
#[path = "owned_protocol_codec.rs"]
mod codec;
#[path = "owned_protocol.rs"]
mod dto;
#[path = "owned_protocol_ledger.rs"]
mod ledger;
#[path = "owned_protocol_owner_eof.rs"]
mod owner_eof;
#[path = "owned_protocol_io.rs"]
mod pipe_io;
#[path = "owned_protocol_state.rs"]
mod state;
#[path = "owned_protocol_worker.rs"]
mod worker;
pub(super) fn run(
    manifest: LaunchManifest,
    text: &str,
    args: &crate::Args,
    helper: &Path,
) -> Result<()> {
    let evidence = args.typed.helper_evidence_dir.as_deref();
    // The helper's live input file, which the app creates.
    let input_control = evidence.context("--helper-evidence-dir")?.join("input.ctl");
    signals::install().context("install runtime cancellation")?;
    let digest = Sha256::digest(text.as_bytes())
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<String>();
    let (mut channel, mut hello) =
        channel::Channel::open(&digest, args.typed.helper_vtpm_state.is_some())
            .context("owned runtime handshake failed")?;
    let mut state_key = codec::take_key(&mut hello);
    let ledger = RefCell::new(ledger::Ledger::default());
    let owner_eof = owner_eof::OwnerEof::new(
        || owner_eof::press_power_button(&input_control),
        owner_eof::BUDGET,
    );
    let requested = || {
        owner_eof.cancel(
            channel.requested(),
            signals::requested(),
            ledger.borrow().helper_running(),
            std::time::Instant::now(),
        )
    };
    let unconfirmed = |value: bridgevm_hvf_runtime::CleanupUnconfirmed| {
        eprintln!(
            "owned cleanup unconfirmed: {:?} pid={}; retaining ownership",
            value.role, value.pid
        );
    };
    let observe = |fact| {
        if let Some(event) = ledger.borrow_mut().observe(fact) {
            channel.emit(event);
        }
    };
    let control = RuntimeControl::with_observer(&requested, &unconfirmed, &observe);
    let mut cause = "startupFailed";
    let mut failure = None;
    let mut admitted = false;
    if !control.is_cancelled() {
        match prepare(manifest, "hvf-runner --owned-runtime-stdio") {
            Err(error) => {
                eprintln!("launch refused: {error}");
                failure = Some("mediaAdmissionFailed");
            }
            Ok(prepared) => {
                admitted = true;
                let mut ready = dto::Event::new("ready");
                ready.ready = Some(dto::Ready {
                    manifest_sha256: digest,
                    generation: 0,
                    term_millis: 2000,
                    kill_reap_millis: 2000,
                });
                channel.emit(ready);
                let (result, cleanup) =
                    execution::execute(&prepared, args, helper, state_key.take(), &control);
                // execute cannot return with an unreaped child. Both leases remain through it.
                drop(prepared);
                match result {
                    Ok(run) => {
                        let budget = run.cycles.len() == args.supervise_max_cycles as usize;
                        let facts = ledger.borrow();
                        let last = facts.helper.last.as_ref().and_then(|child| child.status);
                        // 42: the helper's exit code for a Windows restart.
                        cause = if budget && matches!(last, None | Some(42)) {
                            "cycleBudget"
                        } else {
                            "normalExit"
                        };
                    }
                    Err(error) => {
                        eprintln!("runtime failed: {error}");
                        cause = "runtimeFailed";
                        let interrupted = matches!(
                            error.downcast_ref::<RuntimeError>(),
                            Some(RuntimeError::Io { source, .. })
                                if source.kind() == std::io::ErrorKind::Interrupted
                        );
                        if !(interrupted && control.is_cancelled()) {
                            failure = Some(if ledger.borrow().helper.spawned_count > 0 {
                                "helperFailed"
                            } else {
                                "startupFailed"
                            });
                        }
                    }
                }
                if let Err(error) = cleanup {
                    eprintln!("swtpm cleanup failed: {error}");
                    failure = Some("runtimeDirectoryCleanupFailed");
                }
            }
        }
    }
    if let Some(key) = state_key.as_mut() {
        key.fill(0);
    }
    // Observe final signals before closing stop admission. No control callback is needed after this scope.
    let cancelled = control.is_cancelled();
    let facts = ledger.into_inner();
    debug_assert!(!facts.helper_running());
    if facts.directory_name() == "removeFailed" {
        failure = Some("runtimeDirectoryCleanupFailed");
    }
    let complete = dto::Complete {
        operation_id: None,
        cause: cause.into(),
        outcome: if failure.is_some() {
            "failed"
        } else if cancelled {
            "cancelled"
        } else {
            "finished"
        }
        .into(),
        failure_code: failure.map(str::to_owned),
        helper: facts.helper.clone(),
        swtpm: facts.swtpm.clone(),
        media_lease_disposition: if admitted {
            "releasedAfterReap"
        } else {
            "notAdmitted"
        }
        .into(),
        runtime_directory_disposition: facts.directory_name().into(),
    };
    if !channel.finish(complete) {
        bail!("owned runtime channel failed; completion delivery unproven");
    }
    if cancelled || failure.is_some() {
        bail!("owned runtime ended; cleanup observed; guest shutdown unproven");
    }
    Ok(())
}
