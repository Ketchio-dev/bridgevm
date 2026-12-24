//! Hands `bridgevm app` commands to the installed app's own CLI, without a shell.
//! The app checks the arguments and prints the help (NativeCLI in the macOS app).

use crate::*;
use std::ffi::OsString;
use std::os::unix::process::CommandExt;

mod resolver;

pub(crate) fn run(arguments: Vec<OsString>) -> Result<()> {
    let executable = resolver::resolve()?;
    let error = ProcessCommand::new(&executable)
        .arg("--cli")
        .args(arguments)
        .exec();
    Err(error)
        .with_context(|| format!("could not execute native app CLI: {}", executable.display()))
}
