use super::*;

type SetIpaGranule = unsafe extern "C" fn(*mut c_void, u32) -> HvReturn;

// hv_ipa_granule_t from Hypervisor.framework (macOS 26+).
const HV_IPA_GRANULE_4KB: u32 = 0;

extern "C" {
    fn os_release(object: *mut c_void);
}

pub(crate) unsafe fn create_vm(use_4k_ipa: bool, nested: &mut bool) -> GpuShmPageSize {
    // The PCIe ECAM sits at 256 GiB, beyond the 36-bit default IPA window.
    let mut max_ipa = 0;
    hv_vm_config_get_max_ipa_size(&mut max_ipa);
    if *nested {
        let mut supported = false;
        if hv_vm_config_get_el2_supported(&mut supported) == 0 && supported {
            if let Some(page) = try_create_vm(max_ipa, use_4k_ipa, true) {
                println!("BVNESTED enabled");
                return page;
            }
        }
        // Keep the reset vector and firmware in sync with the VM we created.
        *nested = false;
        println!("BVNESTED unavailable");
    }
    try_create_vm(max_ipa, use_4k_ipa, false).expect("hv_vm_create")
}

unsafe fn try_create_vm(max_ipa: u32, use_4k_ipa: bool, nested: bool) -> Option<GpuShmPageSize> {
    if use_4k_ipa {
        // Resolve the optional symbol at runtime so the same probe still
        // loads on macOS 15. Only the standard-PCI-ID Venus Lab uses it.
        let symbol = libc::dlsym(libc::RTLD_DEFAULT, c"hv_vm_config_set_ipa_granule".as_ptr());
        if symbol.is_null() {
            eprintln!("4 KiB IPA granules are unavailable. Using 16 KiB for Venus.");
        } else {
            let set_granule = std::mem::transmute::<*mut c_void, SetIpaGranule>(symbol);
            let status = create_vm_with_ipa(max_ipa, Some(set_granule), nested);
            println!("hv_vm_create(ipa={max_ipa}, granule=4 KiB) = {status:#x}");
            if status == 0 {
                return Some(GpuShmPageSize::KiB4);
            }
            eprintln!("4 KiB IPA setup failed. Using 16 KiB for Venus.");
        }
    }
    let status = create_vm_with_ipa(max_ipa, None, nested);
    println!("hv_vm_create(ipa={max_ipa}) = {status:#x}");
    (status == 0).then_some(GpuShmPageSize::KiB16)
}

unsafe fn create_vm_with_ipa(
    max_ipa: u32,
    set_granule: Option<SetIpaGranule>,
    nested: bool,
) -> HvReturn {
    let config = hv_vm_config_create();
    let mut status = set_granule.map_or(0, |set| set(config, HV_IPA_GRANULE_4KB));
    if status == 0 && nested {
        status = hv_vm_config_set_el2_enabled(config, true);
    }
    if status == 0 {
        let size_status = hv_vm_config_set_ipa_size(config, max_ipa);
        status = if (nested || set_granule.is_some()) && size_status != 0 {
            size_status
        } else {
            hv_vm_create(config)
        };
    }
    os_release(config);
    status
}

pub(crate) unsafe fn create_gic() {
    // In-kernel GICv3 must be created after the VM and before any vCPU.
    let gic = hv_gic_config_create();
    assert_eq!(
        hv_gic_config_set_distributor_base(gic, machine::GIC_DIST.base),
        0,
        "set dist base"
    );
    assert_eq!(
        hv_gic_config_set_redistributor_base(gic, machine::GIC_REDIST.base),
        0,
        "set redist base"
    );
    let mut spi_intid_base = 0u32;
    let mut spi_intid_count = 0u32;
    assert_eq!(
        hv_gic_get_spi_interrupt_range(&mut spi_intid_base, &mut spi_intid_count),
        0,
        "get SPI INTID range"
    );
    let msi_intid_base = machine::GIC_MSI_INTID_BASE;
    let msi_intid_count = machine::GIC_MSI_INTID_COUNT;
    assert!(
        msi_intid_base >= spi_intid_base
            && msi_intid_base + msi_intid_count <= spi_intid_base + spi_intid_count,
        "MSI INTID range {msi_intid_base}..{} outside supported SPI INTID range {spi_intid_base}..{}",
        msi_intid_base + msi_intid_count,
        spi_intid_base + spi_intid_count
    );
    assert_eq!(
        hv_gic_config_set_msi_region_base(gic, machine::GIC_ITS.base),
        0,
        "set MSI region base"
    );
    assert_eq!(
        hv_gic_config_set_msi_interrupt_range(gic, msi_intid_base, msi_intid_count),
        0,
        "set MSI INTID range"
    );
    let gic_r = hv_gic_create(gic);
    println!(
        "hv_gic_create = {gic_r:#x} (dist {:#x}, redist {:#x}, msi {:#x}+{:#x}, intids {}..{})",
        machine::GIC_DIST.base,
        machine::GIC_REDIST.base,
        machine::GIC_ITS.base,
        HV_GIC_REG_GICM_SET_SPI_NSR,
        msi_intid_base,
        msi_intid_base + msi_intid_count
    );
    assert_eq!(gic_r, 0, "hv_gic_create");
}
