use crate::{owned_control::test_support::Fixture, *};
use std::cell::RefCell;
#[test]
fn failed_helper_still_produces_matching_actual_reap_fact() {
    let fixture = Fixture::new();
    let prepared = prepare(fixture.manifest(), "observer test").unwrap();
    let launch = fixture.launch(fixture.script("fail.sh", "exit 17"));
    let facts = RefCell::new(Vec::new());
    let observe = |event| facts.borrow_mut().push(event);
    let control = RuntimeControl::with_observer(&|| false, &|_| panic!("uncertain"), &observe);
    assert!(run_prepared_vm(&prepared, &launch, &control).is_err());
    let facts = facts.borrow();
    assert_eq!(facts.len(), 2);
    let RuntimeLifecycleEvent::ChildStarted {
        pid,
        generation: Some(0),
    } = facts[0]
    else {
        panic!("start")
    };
    let RuntimeLifecycleEvent::ChildReaped {
        pid: reaped,
        generation: Some(0),
        status,
    } = facts[1]
    else {
        panic!("reap")
    };
    assert_eq!(pid, reaped);
    assert_eq!(status.code(), Some(17));
    assert!(prepare(fixture.manifest(), "still owned").is_err());
}
