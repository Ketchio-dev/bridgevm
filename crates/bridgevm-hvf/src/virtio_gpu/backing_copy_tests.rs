use super::*;
use std::cell::Cell;
use std::collections::BTreeMap;

fn read(mem: &FragmentedMem, backing: &[BackingEntry], offset: u64, dst: &mut [u8]) -> bool {
    read_from_backing_into_from(mem, backing, offset, dst, &mut BackingReadCursor::default())
}

struct FragmentedMem {
    regions: BTreeMap<u64, Vec<u8>>,
    reads: Cell<usize>,
}

impl FragmentedMem {
    fn new(regions: impl IntoIterator<Item = (u64, &'static [u8])>) -> Self {
        Self {
            regions: regions
                .into_iter()
                .map(|(gpa, bytes)| (gpa, bytes.to_vec()))
                .collect(),
            reads: Cell::new(0),
        }
    }
}

impl GuestMemoryMut for FragmentedMem {
    fn write_bytes(&mut self, _gpa: u64, _data: &[u8]) -> bool {
        panic!("backing reads must not write guest memory")
    }

    fn read_bytes(&self, _gpa: u64, _len: usize) -> Option<Vec<u8>> {
        panic!("backing reads must use the allocation-free read_into path")
    }

    fn read_into(&self, gpa: u64, dst: &mut [u8]) -> bool {
        self.reads.set(self.reads.get() + 1);
        self.regions
            .range(..=gpa)
            .next_back()
            .is_some_and(|(base, bytes)| {
                let Some(offset) = gpa.checked_sub(*base).and_then(|v| usize::try_from(v).ok())
                else {
                    return false;
                };
                bytes.get(offset..offset + dst.len()).is_some_and(|src| {
                    dst.copy_from_slice(src);
                    true
                })
            })
    }
}

#[test]
fn reads_one_logical_range_across_fragmented_entries() {
    let mem = FragmentedMem::new([
        (0x100, b"abcd".as_slice()),
        (0x300, b"ef".as_slice()),
        (0x500, b"ghijk".as_slice()),
    ]);
    let backing = [
        BackingEntry {
            addr: 0x100,
            len: 4,
        },
        BackingEntry {
            addr: 0x300,
            len: 2,
        },
        BackingEntry {
            addr: 0x500,
            len: 5,
        },
    ];
    let mut dst = [0; 7];

    assert!(read(&mem, &backing, 2, &mut dst));
    assert_eq!(&dst, b"cdefghi");
    assert_eq!(mem.reads.get(), 3);
}

#[test]
fn rejects_out_of_range_before_touching_guest_memory() {
    let mem = FragmentedMem::new([(0x100, b"abcd".as_slice())]);
    let backing = [BackingEntry {
        addr: 0x100,
        len: 4,
    }];
    let mut dst = [0xaa; 3];

    assert!(!read(&mem, &backing, 2, &mut dst));
    assert_eq!(dst, [0xaa; 3]);
    assert_eq!(mem.reads.get(), 0);
}

#[test]
fn fails_closed_when_a_fragment_is_unreadable() {
    let mem = FragmentedMem::new([(0x100, b"head".as_slice())]);
    let backing = [
        BackingEntry {
            addr: 0x100,
            len: 4,
        },
        BackingEntry {
            addr: 0x300,
            len: 4,
        },
    ];
    let mut dst = [0; 8];

    assert!(!read(&mem, &backing, 0, &mut dst));
    assert_eq!(mem.reads.get(), 2);
}

#[test]
fn rejects_overflowing_guest_address() {
    let mem = FragmentedMem::new([]);
    let backing = [BackingEntry {
        addr: u64::MAX,
        len: 2,
    }];
    let mut dst = [0; 1];

    assert!(!read(&mem, &backing, 1, &mut dst));
    assert_eq!(mem.reads.get(), 0);
}

#[test]
fn a_full_width_transfer_reads_each_fragment_once_across_rows() {
    use super::super::{
        resource::copy_backing_to_resource, GpuResource, Rect, FORMAT_B8G8R8X8_UNORM,
    };

    let mem = FragmentedMem::new([
        (0x100, b"abcdefghij".as_slice()),
        (0x300, b"klmnopqrstuvwx".as_slice()),
    ]);
    let mut resource = GpuResource {
        format: FORMAT_B8G8R8X8_UNORM,
        width: 2,
        height: 4,
        host_pixels: vec![b'.'; 32],
        backing: vec![
            BackingEntry {
                addr: 0x100,
                len: 10,
            },
            BackingEntry {
                addr: 0x300,
                len: 14,
            },
        ],
        backing_len: 24,
    };
    let rect = Rect {
        x: 0,
        y: 1,
        width: 2,
        height: 3,
    };
    copy_backing_to_resource(&mem, &mut resource, rect, 0);
    assert_eq!(&resource.host_pixels, b"........abcdefghijklmnopqrstuvwx");
    assert_eq!(mem.reads.get(), 2);

    // A range that fails part way through must still copy later readable rows.
    resource.host_pixels.fill(b'.');
    resource.backing = vec![
        BackingEntry {
            addr: 0x100,
            len: 8,
        },
        BackingEntry {
            addr: 0x200,
            len: 8,
        },
        BackingEntry {
            addr: 0x300,
            len: 8,
        },
    ];
    copy_backing_to_resource(&mem, &mut resource, rect, 0);
    assert_eq!(&resource.host_pixels, b"........abcdefgh........klmnopqr");
}
