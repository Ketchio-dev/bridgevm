//! Agent console environment and command parsing.

use super::*;

pub(super) fn agent_commands_from_env() -> Vec<String> {
    let value = std::env::var(CMDS_ENV).unwrap_or_else(|_| DEFAULT_CMDS.to_string());
    value
        .split('|')
        .map(str::trim)
        .filter(|cmd| !cmd.is_empty())
        .map(str::to_string)
        .collect()
}
