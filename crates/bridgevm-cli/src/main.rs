//! The `bridgevm` command-line front-end: hands `bridgevm app` commands to the
//! installed app's own CLI, which checks the arguments and prints the help.

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use std::ffi::OsString;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};

const EXECUTABLE: &str = "Contents/MacOS/BridgeVMControl";
const APP_HELP: &str = "For VM commands, run `bridgevm app --help`. If you used a path to bridgevm, use that same path followed by `app --help`.";

#[derive(Debug, Parser)]
#[command(
    name = "bridgevm",
    about = "BridgeVM CLI for the native app library",
    after_help = APP_HELP
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Create and manage the VMs in your BridgeVM library, through the installed app.
    #[command(disable_help_flag = true, after_help = APP_HELP)]
    App {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        arguments: Vec<OsString>,
    },
}

fn main() -> Result<()> {
    let Command::App { arguments } = Cli::parse().command;
    let executable = std::env::current_exe().and_then(|path| path.canonicalize())?;
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let app = candidates(&executable, home.as_deref())
        .into_iter()
        .find(|path| path.is_file())
        .context("BridgeVM.app or BridgeVMControl.app was not found; install it in /Applications or ~/Applications, or use the CLI in its Contents/Resources/target/release directory")?;
    let error = std::process::Command::new(&app)
        .arg("--cli")
        .args(arguments)
        .exec();
    Err(error).with_context(|| format!("could not run {}", app.display()))
}

/// The app this CLI is bundled in, then the installed ones.
fn candidates(executable: &Path, home: Option<&Path>) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    if let Some(app) = executable.ancestors().nth(5) {
        if executable == app.join("Contents/Resources/target/release/bridgevm") {
            paths.push(app.join(EXECUTABLE));
        }
    }
    for root in [Path::new("/")].into_iter().chain(home) {
        for name in ["BridgeVM.app", "BridgeVMControl.app"] {
            paths.push(root.join("Applications").join(name).join(EXECUTABLE));
        }
    }
    paths
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_bundled_app_comes_before_the_installed_ones() {
        let installed = [
            "/Applications/BridgeVM.app/Contents/MacOS/BridgeVMControl",
            "/Applications/BridgeVMControl.app/Contents/MacOS/BridgeVMControl",
            "/Users/me/Applications/BridgeVM.app/Contents/MacOS/BridgeVMControl",
            "/Users/me/Applications/BridgeVMControl.app/Contents/MacOS/BridgeVMControl",
        ]
        .map(PathBuf::from);
        let home = Some(Path::new("/Users/me"));
        let bundled = Path::new("/x/Own.app/Contents/Resources/target/release/bridgevm");
        let paths = candidates(bundled, home);
        assert_eq!(paths[0], Path::new("/x/Own.app").join(EXECUTABLE));
        assert_eq!(paths[1..], installed);
        assert_eq!(
            candidates(Path::new("/src/target/release/bridgevm"), home),
            installed
        );
    }
}
