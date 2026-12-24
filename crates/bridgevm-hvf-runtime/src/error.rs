use std::fmt;

/// Why a launch or a run failed.
#[derive(Debug)]
pub enum RuntimeError {
    Manifest(String),
    /// Another process holds the writer lease for an image; `holder` is what
    /// it recorded about itself.
    MediaHeld {
        path: String,
        holder: String,
    },
    Io {
        context: &'static str,
        source: std::io::Error,
    },
}

impl fmt::Display for RuntimeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Manifest(problem) => write!(f, "launch manifest: {problem}"),
            Self::MediaHeld { path, holder } => {
                write!(f, "{path} is already open for writing by {holder}")
            }
            Self::Io { context, source } => write!(f, "{context}: {source}"),
        }
    }
}

impl std::error::Error for RuntimeError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Io { source, .. } => Some(source),
            _ => None,
        }
    }
}
