/// `BRIDGEVM_TRACE_XHCI_BRINGUP=1` prints each transfer, event and refused drain.
pub(super) fn enabled() -> bool {
    static ENABLED: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ENABLED.get_or_init(|| {
        std::env::var("BRIDGEVM_TRACE_XHCI_BRINGUP")
            .is_ok_and(|value| matches!(value.to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
    })
}

macro_rules! xhci_trace {
    ($($arg:tt)*) => {
        if $crate::xhci::trace::enabled() {
            println!("XHCI {}", format_args!($($arg)*));
        }
    };
}
pub(super) use xhci_trace;
