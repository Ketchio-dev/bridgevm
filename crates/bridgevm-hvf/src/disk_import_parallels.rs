//! Parallels Desktop disks. A `.hdd` is a folder: `DiskDescriptor.xml` names
//! the `.hds` files that hold each part of the disk (one, or 2 GB pieces) and,
//! for a VM with snapshots, one more set per snapshot. A cluster an overlay
//! does not hold comes from its parent. An `.hds` is a plain raw file or an
//! expanding image: a header, a table of 32-bit cluster offsets, the clusters.
//! QEMU's docs/interop/parallels.rst and prl-xml.rst describe both.

use super::{le32, le64, within, Refusal, Result, Run, RunSource, MAX_VIRTUAL_BYTES};
use crate::snapshot_pair::files::SourceState;
use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::fs::{FileExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

pub(super) const DESCRIPTOR: &str = "DiskDescriptor.xml";
pub(super) const MAGIC: &[u8; 16] = b"WithoutFreeSpace";
pub(super) const MAGIC_EXT: &[u8; 16] = b"WithouFreSpacExt";
pub(super) const HEADER_BYTES: u64 = 64;
/// The header's in_use field while a VM has the disk open for writing.
pub(super) const IN_USE: u32 = 0x746F_6E59;
/// The image the VM writes to, unless the descriptor names another one.
pub(super) const TOP_GUID: &str = "{5fbaabe3-6958-40ff-92a7-860e329aab41}";
const NO_GUID: &str = "{00000000-0000-0000-0000-000000000000}";
const DESCRIPTOR_LIMIT: u64 = 4 << 20;
const SECTOR: u64 = 512;
/// Table entries read at a time while walking.
const TABLE_BATCH: u64 = 64 * 1024;

pub(super) struct Parallels {
    pub(super) size: u64,
    pub(super) files: Vec<File>,
    /// Each file as it was before any of it was read.
    pub(super) opened: Vec<SourceState>,
    parts: Vec<Part>,
}

/// One range of the disk and the files that hold it, the newest first.
struct Part {
    start: u64,
    len: u64,
    layers: Vec<Layer>,
}

struct Layer {
    file: usize,
    /// `None`: a plain file, which holds every byte of its part.
    table: Option<Table>,
}

struct Table {
    cluster: u64,
    entries: u64,
    /// What one unit of a table entry stands for: sectors or clusters.
    unit: u64,
    file_len: u64,
}

/// The `.hdd` folder `path` names: the folder, or a file inside it.
pub(super) fn bundle(path: &Path) -> Option<PathBuf> {
    let folder = if path.is_dir() {
        path
    } else {
        let extension = path.extension()?.to_str()?.to_ascii_lowercase();
        if !["hds", "hdd", "xml"].contains(&extension.as_str()) {
            return None;
        }
        path.parent()?
    };
    folder
        .join(DESCRIPTOR)
        .is_file()
        .then(|| folder.to_path_buf())
}

impl Parallels {
    /// An expanding image on its own, without a descriptor.
    pub(super) fn open_file(file: &File) -> Result<Self> {
        let (table, size) = Table::open(file)?;
        if size == 0 || table.entries * table.cluster < size {
            return Err(Refusal::Damaged("Parallels disk size").into());
        }
        check_size(size)?;
        Ok(Parallels {
            size,
            files: vec![file.try_clone()?],
            opened: vec![SourceState::of(file)?],
            parts: vec![Part {
                start: 0,
                len: size,
                layers: vec![Layer {
                    file: 0,
                    table: Some(table),
                }],
            }],
        })
    }

    pub(super) fn open_bundle(folder: &Path, descriptor: &File) -> Result<Self> {
        let mut xml = String::new();
        descriptor
            .take(DESCRIPTOR_LIMIT)
            .read_to_string(&mut xml)
            .map_err(|error| match error.kind() {
                io::ErrorKind::InvalidData => Refusal::Damaged("Parallels disk descriptor").into(),
                _ => super::ConvertError::from(error),
            })?;
        let parameters = required(&xml, "Disk_Parameters")?;
        let engine = element(parameters, "Encryption").and_then(|e| element(e, "Engine"));
        if engine.is_some_and(|guid| guid.contains(|c: char| c.is_ascii_hexdigit() && c != '0')) {
            return Err(Refusal::ParallelsEncrypted.into());
        }
        if element(parameters, "LogicSectorSize").is_some_and(|size| size.trim() != "512") {
            return Err(Refusal::Sector4K.into());
        }
        if element(parameters, "Padding").is_some_and(|padding| padding.trim() != "0") {
            return Err(Refusal::Unsupported("Parallels disk padding".into()).into());
        }
        let size = bytes(parameters, "Disk_size")?;
        if size == 0 {
            return Err(Refusal::Damaged("Parallels disk size").into());
        }
        check_size(size)?;

        let chain = snapshot_chain(&xml)?;
        let mut files = Vec::new();
        let mut opened = Vec::new();
        let mut parts = Vec::new();
        for storage in elements(required(&xml, "StorageData")?, "Storage") {
            let (start, end) = (bytes(storage, "Start")?, bytes(storage, "End")?);
            let len = end
                .checked_sub(start)
                .filter(|&len| len > 0)
                .ok_or(Refusal::Damaged("a part of the Parallels disk"))?;
            let mut images = HashMap::new();
            for image in elements(storage, "Image") {
                images.insert(guid(image, "GUID")?, image);
            }
            let mut layers: Vec<Layer> = Vec::new();
            for id in &chain {
                let image = images
                    .get(id)
                    .ok_or(Refusal::Damaged("a Parallels snapshot is missing"))?;
                let file = open_member(folder, required(image, "File")?)?;
                opened.push(SourceState::of(&file)?);
                let table = match required(image, "Type")?.trim() {
                    "Compressed" => Some(Table::open(&file)?.0),
                    "Plain" => None,
                    _ => return Err(Refusal::Unsupported("Parallels image type".into()).into()),
                };
                let holds = match &table {
                    Some(table) => table.entries * table.cluster,
                    None => file.metadata()?.len(),
                };
                if holds < len {
                    return Err(
                        Refusal::Damaged("a Parallels disk file is shorter than its part").into(),
                    );
                }
                let plain = table.is_none();
                let cluster = table.as_ref().map(|table| table.cluster);
                let first = layers.first().and_then(|layer| layer.table.as_ref());
                if first.is_some_and(|first| cluster.is_some_and(|c| c != first.cluster)) {
                    return Err(Refusal::Damaged("Parallels cluster sizes differ").into());
                }
                layers.push(Layer {
                    file: files.len(),
                    table,
                });
                files.push(file);
                if plain {
                    break; // it holds every cluster: nothing below shows through
                }
            }
            parts.push(Part { start, len, layers });
        }
        parts.sort_by_key(|part| part.start);
        let end = parts.iter().try_fold(0, |at, part| {
            (part.start == at).then_some(part.start + part.len)
        });
        if end != Some(size) {
            return Err(Refusal::Damaged("the parts do not cover the Parallels disk").into());
        }
        Ok(Parallels {
            size,
            files,
            opened,
            parts,
        })
    }

    pub(super) fn walk(&self, sink: &mut dyn FnMut(Run) -> Result<()>) -> Result<()> {
        self.parts
            .iter()
            .try_for_each(|part| part.walk(&self.files, sink))
    }
}

impl Part {
    fn walk(&self, files: &[File], sink: &mut dyn FnMut(Run) -> Result<()>) -> Result<()> {
        let Some(cluster) = self.layers[0].table.as_ref().map(|table| table.cluster) else {
            return sink(Run {
                virt: self.start,
                len: self.len,
                source: RunSource::Part(self.layers[0].file, 0),
            });
        };
        let clusters = self.len.div_ceil(cluster);
        let mut tables = vec![Vec::new(); self.layers.len()];
        for first in (0..clusters).step_by(TABLE_BATCH as usize) {
            let count = TABLE_BATCH.min(clusters - first);
            for (layer, entries) in self.layers.iter().zip(&mut tables) {
                if layer.table.is_some() {
                    entries.resize(count as usize * 4, 0);
                    files[layer.file].read_exact_at(entries, HEADER_BYTES + first * 4)?;
                }
            }
            for i in 0..count {
                let at = (first + i) * cluster;
                let mut source = RunSource::Hole;
                for (layer, entries) in self.layers.iter().zip(&tables) {
                    let offset = match &layer.table {
                        None => at,
                        Some(table) => match le32(entries, i as usize * 4) {
                            0 => continue,
                            entry => table.offset(entry)?,
                        },
                    };
                    source = RunSource::Part(layer.file, offset);
                    break;
                }
                sink(Run {
                    virt: self.start + at,
                    len: cluster.min(self.len - at),
                    source,
                })?;
            }
        }
        Ok(())
    }
}

impl Table {
    /// The header of an expanding image, and its disk size in bytes.
    fn open(file: &File) -> Result<(Self, u64)> {
        let file_len = file.metadata()?.len();
        let mut header = [0u8; HEADER_BYTES as usize];
        if file_len < HEADER_BYTES {
            return Err(Refusal::Damaged("Parallels header is cut short").into());
        }
        file.read_exact_at(&mut header, 0)?;
        let extended = match &header[..16] {
            magic if magic == MAGIC => false,
            magic if magic == MAGIC_EXT => true,
            _ => return Err(Refusal::Damaged("Parallels header signature").into()),
        };
        if le32(&header, 16) != 2 {
            return Err(
                Refusal::Unsupported(format!("Parallels version {}", le32(&header, 16))).into(),
            );
        }
        // Closed images hold other values here than the specification lists ("pd17").
        if le32(&header, 44) == IN_USE {
            return Err(Refusal::ParallelsInUse.into());
        }
        let cluster = u64::from(le32(&header, 28)) * SECTOR;
        let entries = u64::from(le32(&header, 32));
        if cluster == 0 || cluster > 1 << 30 {
            return Err(Refusal::Damaged("Parallels cluster size").into());
        }
        if !within(HEADER_BYTES, entries * 4, file_len) {
            return Err(Refusal::Damaged("Parallels cluster table is cut short").into());
        }
        let (sectors, unit) = if extended {
            (le64(&header, 36), cluster)
        } else {
            (u64::from(le32(&header, 36)), SECTOR)
        };
        let table = Table {
            cluster,
            entries,
            unit,
            file_len,
        };
        Ok((table, sectors.saturating_mul(SECTOR)))
    }

    fn offset(&self, entry: u32) -> Result<u64> {
        let offset = u64::from(entry) * self.unit;
        if offset < HEADER_BYTES + self.entries * 4 || offset >= self.file_len {
            return Err(Refusal::Damaged("a Parallels cluster is outside the file").into());
        }
        Ok(offset)
    }
}

/// The images that make up the current disk, from the one the VM writes to
/// down to the one without a parent.
fn snapshot_chain(xml: &str) -> Result<Vec<String>> {
    let snapshots = required(xml, "Snapshots")?;
    let mut parents = HashMap::new();
    for shot in elements(snapshots, "Shot") {
        parents.insert(guid(shot, "GUID")?, guid(shot, "ParentGUID")?);
    }
    let mut id = match element(snapshots, "TopGUID") {
        Some(_) => guid(snapshots, "TopGUID")?,
        None => TOP_GUID.to_string(),
    };
    let mut chain = Vec::new();
    while id != NO_GUID {
        let parent = parents
            .get(&id)
            .filter(|_| chain.len() < parents.len())
            .ok_or(Refusal::Damaged("a Parallels snapshot is missing"))?;
        chain.push(std::mem::replace(&mut id, parent.clone()));
    }
    if chain.is_empty() {
        return Err(Refusal::Damaged("a Parallels snapshot is missing").into());
    }
    Ok(chain)
}

/// Open a file the descriptor names. The descriptor comes with the disk, so
/// it may only name files in its own folder, never another file of the user.
fn open_member(folder: &Path, name: &str) -> Result<File> {
    let name = unescape(name.trim());
    if name.contains('/') || name == ".." {
        return Err(Refusal::ParallelsOutside.into());
    }
    let opened = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(folder.join(name));
    match opened {
        Ok(file) if file.metadata()?.is_file() => Ok(file),
        Ok(_) => Err(Refusal::Damaged("a Parallels disk file is missing").into()),
        Err(error) if error.raw_os_error() == Some(libc::ELOOP) => {
            Err(Refusal::ParallelsOutside.into())
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            Err(Refusal::Damaged("a Parallels disk file is missing").into())
        }
        Err(error) => Err(error.into()),
    }
}

fn check_size(size: u64) -> Result<()> {
    if size > MAX_VIRTUAL_BYTES {
        return Err(Refusal::TooLarge.into());
    }
    Ok(())
}

/// The text inside each `<name>…</name>` of `xml`. The descriptor nests no
/// element in one of the same name and keeps its data in elements, not attributes.
fn elements<'a>(xml: &'a str, name: &str) -> impl Iterator<Item = &'a str> {
    let (open, close) = (format!("<{name}>"), format!("</{name}>"));
    let mut rest = xml;
    std::iter::from_fn(move || {
        let body = &rest[rest.find(&open)? + open.len()..];
        let end = body.find(&close)?;
        rest = &body[end + close.len()..];
        Some(&body[..end])
    })
}

fn element<'a>(xml: &'a str, name: &str) -> Option<&'a str> {
    elements(xml, name).next()
}

fn required<'a>(xml: &'a str, name: &str) -> Result<&'a str> {
    Ok(element(xml, name).ok_or(Refusal::Damaged("Parallels disk descriptor"))?)
}

fn guid(xml: &str, name: &str) -> Result<String> {
    Ok(required(xml, name)?.trim().to_ascii_lowercase())
}

/// A count of sectors, in bytes.
fn bytes(xml: &str, name: &str) -> Result<u64> {
    let sectors: Option<u64> = required(xml, name)?.trim().parse().ok();
    Ok(sectors
        .and_then(|sectors| sectors.checked_mul(SECTOR))
        .ok_or(Refusal::Damaged("Parallels disk descriptor"))?)
}

fn unescape(text: &str) -> String {
    text.replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&amp;", "&")
}
