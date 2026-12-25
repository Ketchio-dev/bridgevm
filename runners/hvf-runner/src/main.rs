mod args;
mod launch_spec;
pub(crate) use args::*;

fn main() -> anyhow::Result<()> {
    run()
}
