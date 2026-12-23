//! The waiter's hand-off with vCPU0's claim, forced one step at a time.

use super::*;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError};
use std::time::Duration;

/// Only a waiter that never wakes takes this long.
const STUCK: Duration = Duration::from_secs(5);

#[derive(Debug, PartialEq)]
enum Step {
    ForcedExit,
    Park,
    Sleep,
}

/// A real waiter thread that reports each step just before taking it. It
/// stops at its first sleep: by then it is timing a deadline again.
fn start_waiter(state: &Arc<VblankWakeState>) -> (VblankWake, Receiver<Step>) {
    let wake = VblankWake {
        fired: Arc::new(AtomicBool::new(false)),
        state: Some(Arc::clone(state)),
    };
    let (steps, seen) = channel();
    let (state, fired) = (Arc::clone(state), Arc::clone(&wake.fired));
    std::thread::spawn(move || {
        waiter::run_with(
            &state,
            &fired,
            || steps.send(Step::ForcedExit).unwrap(),
            |sleep| {
                let step = sleep.map_or(Step::Park, |_| Step::Sleep);
                let _ = steps.send(step);
                std::thread::park();
                while sleep.is_some() {
                    std::thread::park();
                }
            },
        )
    });
    (wake, seen)
}

fn claim(wake: &VblankWake) -> bool {
    wake.canceled_by_vblank_wake(EXIT_CANCELED, &AtomicBool::new(false))
}

/// Another vCPU retires the due NOP and the guest parks the next one, all
/// before vCPU0 claims the forced exit. The waiter spends that publication's
/// wake token while `fired` is still set, and vCPU0's drain finds nothing due
/// and publishes nothing, so the claim itself has to wake the waiter.
#[test]
fn a_nop_published_before_the_claim_is_still_timed_after_it() {
    let state = Arc::new(VblankWakeState::new());
    state.publish(true, None);
    let (wake, seen) = start_waiter(&state);
    assert_eq!(seen.recv_timeout(STUCK), Ok(Step::ForcedExit));
    assert_eq!(seen.recv_timeout(STUCK), Ok(Step::Park));

    // An hour out, so the test's own speed cannot make it due.
    state.publish(true, Some(Instant::now() + Duration::from_secs(3600)));
    assert_eq!(seen.recv_timeout(STUCK), Ok(Step::Park));

    assert!(claim(&wake));
    assert_eq!(seen.recv_timeout(STUCK), Ok(Step::Sleep));
}

/// The claim comes before vCPU0's drain, so the NOP that forced the exit is
/// still parked and due. Waking the waiter then would force a second exit for
/// the same deadline; the drain's own publication wakes it.
#[test]
fn claiming_an_exit_does_not_force_another_for_the_same_nop() {
    let state = Arc::new(VblankWakeState::new());
    state.publish(true, None);
    let (wake, seen) = start_waiter(&state);
    assert_eq!(seen.recv_timeout(STUCK), Ok(Step::ForcedExit));
    assert_eq!(seen.recv_timeout(STUCK), Ok(Step::Park));

    assert!(claim(&wake));
    assert_eq!(
        seen.recv_timeout(Duration::from_millis(200)),
        Err(RecvTimeoutError::Timeout)
    );

    state.publish(true, Some(Instant::now() + Duration::from_secs(3600)));
    assert_eq!(seen.recv_timeout(STUCK), Ok(Step::Sleep));
}
