//! The app is our own binary: unknown fields, key order and spacing are not errors. The
//! manifest digest and the vTPM key are still checked.
use super::dto::Hello;
use serde::{de::DeserializeOwned, Serialize};
use std::io;
pub(super) const MAX_FRAME: usize = 8192;
pub(super) fn invalid() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "invalid owned protocol frame")
}
pub(super) fn encode<T: Serialize>(value: &T) -> io::Result<Vec<u8>> {
    // Through a Value, whose keys are sorted as in the shared golden frames.
    let value = serde_json::to_value(value).map_err(|_| invalid())?;
    serde_json::to_vec(&value).map_err(|_| invalid())
}
pub(super) fn decode<T: DeserializeOwned>(bytes: &[u8]) -> io::Result<T> {
    serde_json::from_slice(bytes).map_err(|_| invalid())
}
pub(super) fn hex(value: &str, length: usize) -> bool {
    value.len() == length
        && value
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
/// The digest binds this run to the manifest the app wrote.
pub(super) fn hello(bytes: &[u8], digest: &str, needs_key: bool) -> io::Result<Hello> {
    let value: Hello = decode(bytes)?;
    if value.manifest_sha256 != digest
        || value.key_hex.is_some() != needs_key
        || value.key_hex.as_ref().is_some_and(|key| !hex(key, 64))
    {
        return Err(invalid());
    }
    Ok(value)
}
pub(super) fn take_key(hello: &mut Hello) -> Option<Vec<u8>> {
    hello.key_hex.take().map(|text| {
        let mut text = text.into_bytes();
        let result = text
            .chunks_exact(2)
            .map(|pair| {
                fn digit(b: u8) -> u8 {
                    if b.is_ascii_digit() {
                        b - b'0'
                    } else {
                        b - b'a' + 10
                    }
                }
                digit(pair[0]) * 16 + digit(pair[1])
            })
            .collect();
        text.fill(0);
        result
    })
}
#[cfg(test)]
#[path = "owned_protocol_codec_tests.rs"]
mod tests;
