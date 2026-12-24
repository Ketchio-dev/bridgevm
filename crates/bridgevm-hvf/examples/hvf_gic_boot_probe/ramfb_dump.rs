//! Frames captured for diagnosis: scheduled samples, scripted-input and
//! input.ctl captures, and the stop report's last frame. Each prints one line
//! and, with `BRIDGEVM_RAMFB_DUMP_DIR`, writes the raw pixels and a PPM.

use std::io::{self, Write};
use std::path::{Path, PathBuf};

use bridgevm_hvf::{
    fwcfg::GuestMemoryMut,
    platform_virt::VirtPlatform,
    ramfb::{RamfbConfig, RamfbSnapshot},
    virtio_gpu::VirtioGpuScanout,
};

/// The guest picks the frame size; a 4096x4096 frame still fits.
const MAX_FRAME_BYTES: usize = 64 << 20;

pub(crate) struct Frame {
    pub(crate) source: &'static str,
    pub(crate) snapshot: Result<RamfbSnapshot, String>,
}

/// What the guest shows: its virtio-gpu scanout, else its ramfb, else nothing.
pub(crate) fn capture(
    gpu: Option<VirtioGpuScanout<'_>>,
    ramfb: Option<RamfbConfig>,
    mem: &dyn GuestMemoryMut,
) -> Option<Frame> {
    let (source, config) = match &gpu {
        Some(gpu) => {
            let config = RamfbConfig {
                addr: 1,
                fourcc: gpu.fourcc,
                flags: 0,
                width: gpu.width,
                height: gpu.height,
                stride: gpu.stride,
            };
            ("virtio-gpu", config)
        }
        None => ("ramfb", ramfb?),
    };
    let snapshot = match config.framebuffer_len() {
        Ok(len) if len > MAX_FRAME_BYTES => Err(format!("too-large-{len}-bytes")),
        Ok(_) => match gpu {
            Some(gpu) => RamfbSnapshot::from_xrgb8888_bytes(config, gpu.bytes.to_vec()),
            None => RamfbSnapshot::read_from(mem, config),
        }
        .map_err(|error| format!("{error:?}")),
        Err(error) => Err(format!("{error:?}")),
    };
    Some(Frame { source, snapshot })
}

/// The stop report's last frame.
pub(crate) fn print_and_dump(frame: Option<Frame>) {
    let Some(Frame { source, snapshot }) = frame else {
        println!("ramfb framebuffer: inactive");
        return;
    };
    let snapshot = match snapshot {
        Ok(snapshot) => snapshot,
        Err(error) => {
            println!("ramfb framebuffer unavailable: error={error}");
            return;
        }
    };
    let (config, summary) = (snapshot.config, snapshot.summary);
    println!(
        "ramfb framebuffer summary: {}x{} stride={} nonzero_pixels={} unique_colors={} checksum64={:#018x}",
        config.width,
        config.height,
        config.stride,
        summary.nonzero_pixels,
        summary.unique_colors,
        summary.checksum64
    );
    let Some(dir) = dump_dir() else { return };
    let stem = format!(
        "{source}-{}x{}-{:x}-{:016x}",
        config.width, config.height, config.addr, summary.checksum64
    );
    // scripts/live-gates/t17_private_diagnostic_packet.py reads these two lines.
    match write_frame(&dir, &stem, &snapshot) {
        Ok([raw, ppm]) => {
            println!("ramfb framebuffer artifact: raw={}", raw.display());
            println!("ramfb framebuffer artifact: ppm={}", ppm.display());
        }
        Err(error) => println!("ramfb framebuffer dump error: {error}"),
    }
}

pub(crate) fn print_checkpoint_for_platform(
    label: &str,
    platform: &mut VirtPlatform,
    mem: &dyn GuestMemoryMut,
) {
    let ramfb = platform.ramfb_config();
    print_checkpoint(label, platform.virtio_gpu_scanout(), ramfb, mem);
}

pub(crate) fn print_checkpoint(
    label: &str,
    gpu: Option<VirtioGpuScanout<'_>>,
    ramfb: Option<RamfbConfig>,
    mem: &dyn GuestMemoryMut,
) {
    let frame = capture(gpu, ramfb, mem);
    println!("{}", checkpoint_line(label, frame, dump_dir().as_deref()));
}

fn checkpoint_line(label: &str, frame: Option<Frame>, dir: Option<&Path>) -> String {
    let token = |text: &str| {
        text.replace(|c: char| !c.is_ascii_alphanumeric() && !"-_".contains(c), "-")
    };
    let label = token(label);
    let state = match frame {
        None => "state=inactive checksum64=none".into(),
        Some(Frame { source, snapshot }) => match snapshot {
            Err(error) => format!("state=unavailable checksum64=none error={}", token(&error)),
            Ok(snapshot) => {
                let checksum = snapshot.summary.checksum64;
                match dir.map(|dir| write_checkpoint(dir, source, &label, &snapshot)) {
                    None => format!("state=captured-dump-disabled checksum64={checksum:#018x}"),
                    Some(Ok([raw, ppm])) => format!(
                        "state=captured checksum64={checksum:#018x} raw={} ppm={}",
                        raw.display(),
                        ppm.display()
                    ),
                    Some(Err(error)) => return format!(
                        "ramfb checkpoint dump error: label={label} error={error}"
                    ),
                }
            }
        },
    };
    format!("ramfb checkpoint: label={label} {state}")
}

fn dump_dir() -> Option<PathBuf> {
    std::env::var_os("BRIDGEVM_RAMFB_DUMP_DIR").map(PathBuf::from)
}

/// A label captured again keeps its earlier files.
fn write_checkpoint(
    dir: &Path,
    source: &str,
    label: &str,
    snapshot: &RamfbSnapshot,
) -> io::Result<[PathBuf; 2]> {
    let mut index = 0;
    loop {
        let stem = format!("{source}-checkpoint-{label}-{index:04}");
        if !dir.join(format!("{stem}.xrgb8888")).exists() {
            return write_frame(dir, &stem, snapshot);
        }
        index += 1;
    }
}

fn write_frame(dir: &Path, stem: &str, snapshot: &RamfbSnapshot) -> io::Result<[PathBuf; 2]> {
    let ppm_bytes = snapshot
        .ppm_bytes()
        .map_err(|error| io::Error::other(format!("{error:?}")))?;
    std::fs::create_dir_all(dir)?;
    let paths = ["xrgb8888", "ppm"].map(|kind| dir.join(format!("{stem}.{kind}")));
    for (path, bytes) in paths.iter().zip([&snapshot.bytes, &ppm_bytes]) {
        std::fs::File::create(path)?.write_all(bytes)?;
    }
    Ok(paths)
}

#[cfg(test)]
mod tests {
    use super::*;
    use bridgevm_hvf::{platform_virt::FlatGuestRam, ramfb::DRM_FORMAT_XRGB8888};

    const PIXEL: [u8; 4] = [0x03, 0x02, 0x01, 0x00];
    const BASE: u64 = 0x4008_0000;

    fn ramfb(width: u32, height: u32) -> Option<RamfbConfig> {
        Some(RamfbConfig {
            addr: BASE,
            fourcc: DRM_FORMAT_XRGB8888,
            flags: 0,
            width,
            height,
            stride: width * 4,
        })
    }

    #[test]
    fn a_checkpoint_line_says_what_was_captured() {
        let mut ram = FlatGuestRam::new(BASE, 4);
        assert!(ram.write_bytes(BASE, &PIXEL));
        let gpu = VirtioGpuScanout {
            bytes: &PIXEL,
            width: 1,
            height: 1,
            stride: 4,
            fourcc: DRM_FORMAT_XRGB8888,
        };
        let line = |gpu, ramfb| checkpoint_line("a b", capture(gpu, ramfb, &ram), None);
        let sum = "state=captured-dump-disabled checksum64=0x";
        assert_eq!(
            line(None, None),
            "ramfb checkpoint: label=a-b state=inactive checksum64=none"
        );
        assert!(line(None, ramfb(1, 1)).contains(sum));
        assert!(line(Some(gpu), None).contains(sum));
        // Outside guest RAM, and larger than any real frame.
        for (width, height) in [(2, 1), (8192, 8192)] {
            let line = line(None, ramfb(width, height));
            assert!(line.contains("state=unavailable checksum64=none error="), "{line}");
        }
    }

    #[test]
    fn a_repeated_label_keeps_both_captures() {
        let dir = std::env::temp_dir().join(format!("bridgevm-capture-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let mut ram = FlatGuestRam::new(BASE, 4);
        assert!(ram.write_bytes(BASE, &PIXEL));
        for index in ["0000", "0001"] {
            let line = checkpoint_line("x", capture(None, ramfb(1, 1), &ram), Some(&dir));
            let raw = dir.join(format!("ramfb-checkpoint-x-{index}.xrgb8888"));
            assert!(line.contains(&format!("state=captured checksum64=0x")));
            assert!(line.contains(&format!("raw={}", raw.display())), "{line}");
            assert_eq!(std::fs::read(&raw).unwrap(), PIXEL);
            let ppm = std::fs::read(raw.with_extension("ppm")).unwrap();
            assert_eq!(ppm, b"P6\n1 1\n255\n\x01\x02\x03");
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
