//! The launch manifest: the VM's disk, UEFI variables and sizing, as JSON.
use crate::RuntimeError;

#[derive(Debug, Clone, PartialEq, Eq, serde::Deserialize)]
pub struct LaunchManifest {
    disk: String,
    uefi_vars: String,
    ram_mib: u64,
    vcpus: u32,
}

impl LaunchManifest {
    pub fn disk(&self) -> &str {
        &self.disk
    }
    pub fn uefi_vars(&self) -> &str {
        &self.uefi_vars
    }
    pub fn ram_mib(&self) -> u64 {
        self.ram_mib
    }
    pub fn vcpus(&self) -> u32 {
        self.vcpus
    }

    pub fn parse(text: &str) -> Result<Self, RuntimeError> {
        let refuse = |problem: &str| Err(RuntimeError::Manifest(problem.into()));
        let value: Self = serde_json::from_str(text)
            .map_err(|error| RuntimeError::Manifest(error.to_string()))?;
        if !(1024..=65_536).contains(&value.ram_mib) {
            return refuse("ram_mib must be between 1024 and 65536");
        }
        if !(1..=64).contains(&value.vcpus) {
            return refuse("vcpus must be between 1 and 64");
        }
        if value.disk == value.uefi_vars {
            return refuse("the disk and the UEFI variables are the same file");
        }
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizing_and_file_mistakes_are_refused() {
        let valid = r#"{"version": 1, "disk": "/tmp/My \"VM\", x\u000ay/w.raw", "uefi_vars": "/tmp/v.fd",
            "ram_mib": 8192, "vcpus": 4}"#;
        let manifest = LaunchManifest::parse(valid).unwrap();
        assert_eq!(manifest.disk(), "/tmp/My \"VM\", x\ny/w.raw");
        for (from, to) in [
            ("8192", "512"),
            ("\"vcpus\": 4", "\"vcpus\": 65"),
            ("\"uefi_vars\"", "\"gone\""),
        ] {
            assert!(
                LaunchManifest::parse(&valid.replace(from, to)).is_err(),
                "{to}"
            );
        }
        let same = r#"{"disk": "/a", "uefi_vars": "/a", "ram_mib": 8192, "vcpus": 4}"#;
        assert!(LaunchManifest::parse(same).is_err());
    }
}
