//! `bridgevm app doctor`: which installed app the CLI would use, and why not.

use super::resolver::{inspect, installed_candidates, Candidate};
use crate::*;

pub(super) fn run(json: bool, library: Option<&Path>) -> Result<()> {
    let candidates: Vec<_> = installed_candidates()?.into_iter().map(inspect).collect();
    if json {
        println!("{}", json_report(&candidates, library));
    } else {
        print!("{}", text_report(&candidates, library));
    }
    if selected(&candidates).is_none() {
        bail!("native app discovery is blocked; see the diagnostic report above");
    }
    Ok(())
}

/// As `resolve`: the first app that is there, when it is compatible.
fn selected(candidates: &[Candidate]) -> Option<&Candidate> {
    candidates
        .iter()
        .find(|candidate| candidate.status != "missing")
        .filter(|candidate| candidate.status == "compatible")
}

fn json_report(candidates: &[Candidate], library: Option<&Path>) -> serde_json::Value {
    let selected = selected(candidates);
    let rows: Vec<_> = candidates
        .iter()
        .map(|candidate| {
            serde_json::json!({
                "path": candidate.path,
                "status": candidate.status,
                "selected": Some(candidate) == selected,
                "detail": candidate.detail,
            })
        })
        .collect();
    serde_json::json!({
        "schema": "bridgevm.app-doctor.v1",
        "ready": selected.is_some(),
        "selectedExecutable": selected.map(|candidate| &candidate.path),
        "requestedLibrary": library,
        "libraryChecked": false,
        "signatureVerified": false,
        "guestHealthChecked": false,
        "candidates": rows,
    })
}

fn text_report(candidates: &[Candidate], library: Option<&Path>) -> String {
    let chosen = selected(candidates);
    let mut output = String::new();
    output.push_str(if chosen.is_some() {
        "Native app discovery: READY\n"
    } else {
        "Native app discovery: BLOCKED\n"
    });
    if let Some(chosen) = chosen {
        output.push_str(&format!("Selected executable: {}\n", chosen.path.display()));
    }
    output.push_str("Candidates:\n");
    for candidate in candidates {
        let selected = if Some(candidate) == chosen {
            " (selected)"
        } else {
            ""
        };
        output.push_str(&format!(
            "  [{}] {}{}\n",
            candidate.status,
            candidate.path.display(),
            selected
        ));
        if let Some(detail) = &candidate.detail {
            output.push_str(&format!("      {detail}\n"));
        }
    }
    if let Some(path) = library {
        output.push_str(&format!(
            "Requested library: {} (not inspected)\n",
            path.display()
        ));
    }
    output.push_str(
        "Scope: CLI protocol marker only; code signature, library contents, and guest health were not checked.\n",
    );
    output
}

#[cfg(test)]
mod tests {
    use super::*;

    fn candidate(name: &str, status: &'static str, detail: Option<&str>) -> Candidate {
        Candidate {
            path: Path::new("/Applications").join(name),
            status,
            detail: detail.map(Into::into),
        }
    }

    #[test]
    fn reports_say_what_was_selected_and_what_was_not_checked() {
        let found = [
            candidate("BridgeVM.app", "missing", None),
            candidate("BridgeVMControl.app", "compatible", None),
        ];
        let value = json_report(&found, Some(Path::new("/VM Library")));
        assert_eq!(value["schema"], "bridgevm.app-doctor.v1");
        assert_eq!(value["ready"], true);
        assert_eq!(
            value["selectedExecutable"],
            "/Applications/BridgeVMControl.app"
        );
        for unchecked in ["libraryChecked", "signatureVerified", "guestHealthChecked"] {
            assert_eq!(value[unchecked], false);
        }
        assert_eq!(value["requestedLibrary"], "/VM Library");
        assert_eq!(value["candidates"][1]["selected"], true);

        let blocked = [
            candidate(
                "BridgeVM.app",
                "incompatible",
                Some("protocol marker missing"),
            ),
            candidate("BridgeVMControl.app", "compatible", None),
        ];
        assert_eq!(json_report(&blocked, None)["ready"], false);
        let report = text_report(&blocked, None);
        assert!(report.contains("Native app discovery: BLOCKED"));
        assert!(report.contains("[incompatible]") && report.contains("protocol marker missing"));
        assert!(!report.contains("(selected)") && report.contains("guest health were not checked"));
    }
}
