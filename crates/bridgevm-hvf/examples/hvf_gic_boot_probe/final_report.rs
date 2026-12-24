/// Prints the end-of-run 3D presentation churn health summary.
pub(crate) fn print_present_health(platform: &bridgevm_hvf::platform_virt::VirtPlatform) {
    let Some(stats) = platform.virtio_gpu_stats() else {
        return;
    };
    // Whether the guest drove a hardware cursor (viogpudo HWCursor=1) this boot.
    if stats.cursor_updates + stats.cursor_moves > 0 {
        println!(
            "virtio-gpu cursor updates={} moves={} hides={}",
            stats.cursor_updates, stats.cursor_moves, stats.cursor_hides
        );
    }
    // Counts only legacy 3D resources. Guests using blob scanouts can show every frame and still
    // report zero here; whether frames were published is in the display file's sequence.
    let create3d = stats.resource_create_3d_count;
    let flush = stats.scanout_3d_flushes;
    if flush == 0 {
        println!(
            "present health create3d={create3d} flush={flush} ratio=n/a healthy=false threshold=0.10 (blob scanouts not counted)"
        );
        return;
    }
    let ratio = create3d as f64 / flush as f64;
    println!(
        "present health create3d={create3d} flush={flush} ratio={ratio:.4} healthy={} threshold=0.10 (blob scanouts not counted)",
        ratio <= 0.10
    );
}
macro_rules! persist_and_report_stop {
    ($platform:ident, ($media:ident, $media_lease:ident), $vcpu:ident, $guest_ram:ident, $last_pc:ident, $stop_reason:ident, $exits:ident, $vtimer_exits:ident, $psci_calls:ident, $surplus_canceled_exits:ident, $wake_coordinator:ident, $wake_cancel_claims:ident, $boot_timer:ident, $boot_timer_elapsed:ident, $secondary_stop:ident, $drain_stats:ident, $unimpl:ident, $uart_triggers:ident, $xhci_hid_boot_key_triggers:ident, $xhci_setup_input_triggers:ident, $xhci_pointer_input_triggers:ident, $smp_trace:ident $(,)?) => {{
        let mut platform_guard = $platform.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let $platform = &mut *platform_guard;
        let serial = $platform.uart_output().to_vec();
        let host_media = persist_stop_media($platform, &$media, &mut $media_lease);
        storage_effect_receipt::maybe_write_probe_storage_effect_receipt(
            $media.nvme_disk.as_ref(),
            $platform,
        );
        maybe_write_file("BRIDGEVM_BOOT_PROBE_SERIAL_OUT", &serial, "serial log");
        let symbols = symbol_lines(&serial);
        if !symbols.is_empty() {
            let text = symbols.join("\n") + "\n";
            maybe_write_file(
                "BRIDGEVM_BOOT_PROBE_SYMBOLS_OUT",
                text.as_bytes(),
                "symbol log",
            );
        }

        print_vcpu_registers(0, $vcpu, $exits);
        report_wake_attribution(&$wake_coordinator, &$wake_cancel_claims);
        if let Some(trace) = &$smp_trace {
            println!("SMP trace: overflow={}", trace.trace_overflow());
            trace.dump();
        }
        println!("=== EDK2 boot probe (with Apple hv_gic) ===");
        println!("stop: {}", $stop_reason);
        for record in &host_media { println!("{record}"); }
        println!(
            "exits: {} (vtimer {}, psci {}, surplus-canceled {}), last PC: {:#x}", $exits, $vtimer_exits, $psci_calls, $surplus_canceled_exits, $last_pc
        );
        $boot_timer.print_summary($boot_timer_elapsed, $exits, &$secondary_stop.exit_counts);
        $drain_stats.print_summary();
        println!("unmodelled MMIO touched: {:?}", $unimpl);
        print_hid_semantic_summary($platform);
        if let Some(stats) = $platform.tpm_tis_stats() {
            println!(
                "TPM2 TIS command summary: commands={} success={} errors={} backend_failures={} malformed_commands={} malformed_responses={} last_command={:#010x} clear={} startup={} self_test={} get_capability={} pcr_read={} pcr_extend={} start_auth_session={} create_primary={} read_public={} nv_read_public={} get_random={} other={}",
                stats.commands,
                stats.successful_responses,
                stats.error_responses,
                stats.backend_failures,
                stats.malformed_commands,
                stats.malformed_responses,
                stats.last_command_code.unwrap_or_default(),
                stats.clear_commands,
                stats.startup_commands,
                stats.self_test_commands,
                stats.get_capability_commands,
                stats.pcr_read_commands,
                stats.pcr_extend_commands,
                stats.start_auth_session_commands,
                stats.create_primary_commands,
                stats.read_public_commands,
                stats.nv_read_public_commands,
                stats.get_random_commands,
                stats.other_commands,
            );
        }
        if let Some(stats) = $platform.tpm_ppi_stats() {
            println!(
                "TPM PPI shared-memory summary: reads={} writes={} rejected_accesses={} memory_overwrite_requested={}",
                stats.reads,
                stats.writes,
                stats.rejected_accesses,
                $platform.tpm_memory_overwrite_requested(),
            );
        }
        print_nvme_command_trace($platform);
        println!("UART RX remaining bytes: {}", $platform.uart_input_len());
        final_report::print_present_health($platform);
        for trigger in &$uart_triggers {
            println!(
                "UART RX injection {}: fired={} bytes={}",
                trigger.name(),
                trigger.fired(),
                trigger.bytes_len()
            );
        }
        for trigger in &$xhci_hid_boot_key_triggers {
            trigger.print_summary($platform);
        }
        for trigger in &$xhci_setup_input_triggers {
            trigger.print_summary($platform);
        }
        for trigger in &$xhci_pointer_input_triggers {
            trigger.print_summary($platform);
        }
        if let Some(stats) = $platform.pci_boot_media_stats() {
            print_block_media_stats("PCI boot-media stats", stats);
        }
        if let Some(trace) = $platform.pci_boot_media_request_trace() {
            print_block_request_trace("recent PCI boot-media requests", &trace);
        }
        if let Some(stats) = $platform.virtio_iso_stats() {
            print_block_media_stats("legacy virtio-mmio ISO stats", stats);
        }
        if let Some(stats) = $platform.virtio_net_run_stats() {
            println!(
                "virtio-net stats: notify={} tx={} rx={} tx_bytes={} rx_bytes={} status={:#x} driver_features={:#x} interrupt_status={:#x} pending_rx={}",
                stats.notify_count,
                stats.tx_count,
                stats.rx_count,
                stats.tx_bytes,
                stats.rx_bytes,
                stats.status,
                stats.driver_features,
                stats.interrupt_status,
                stats.pending_rx_frame,
            );
            for (i, q) in stats.queues.iter().enumerate() {
                println!(
                    "virtio-net queue[{i}]: ready={} size={} desc={:#x} last_avail_idx={} msix_vector={}",
                    q.ready, q.size, q.desc, q.last_avail_idx, q.msix_vector,
                );
            }
        }
        if let Some(stats) = $platform.virtio_net_nat_stats() {
            print_net_nat_stats(stats);
        }
        if let Some(stats) = $platform.virtio_console_stats() {
            const QNAME: [&str; 6] = [
                "port0-rx", "port0-tx", "ctrl-rx", "ctrl-tx", "port1-rx", "port1-tx",
            ];
            println!(
                "virtio-console stats: status={:#x} driver_features={:#x} interrupt_status={:#x} \
                 port1(ready={} guest_open={} host_open={}) agent_confirmed={} \
                 pending_control={} host_to_guest_len={} host_inbound_len={}",
                stats.status,
                stats.driver_features,
                stats.interrupt_status,
                stats.port1_ready,
                stats.port1_guest_open,
                stats.port1_host_open,
                stats.agent_connected_confirmed,
                stats.pending_control,
                stats.host_to_guest_len,
                stats.host_inbound_len,
            );
            for (i, q) in stats.queues.iter().enumerate() {
                // RX progress requires notify/avail/used counters to climb together.
                println!(
                    "virtio-console queue[{i}] {name}: ready={ready} size={size} \
                     notify={notify} avail_seen={seen} last_consumed={consumed} \
                     used_produced={used} rx_no_buffers={nobuf} msix_vector={vec}",
                    name = QNAME[i],
                    ready = q.ready,
                    size = q.size,
                    notify = q.notify_count,
                    seen = q.last_avail_seen,
                    consumed = q.last_avail_idx,
                    used = q.used_produced,
                    nobuf = q.rx_no_buffers,
                    vec = q.msix_vector,
                );
            }
        }
        if let Some(trace) = $platform.virtio_iso_request_trace() {
            print_block_request_trace("recent legacy virtio-mmio ISO requests", &trace);
        }
        let ramfb_config = $platform.ramfb_config();
        let virtio_gpu_scanout = $platform.virtio_gpu_scanout();
        match ramfb_config {
            Some(config) => println!(
                "ramfb config: addr={:#x} fourcc={:#010x} xrgb8888={} {}x{} stride={}",
                config.addr,
                config.fourcc,
                config.is_xrgb8888(),
                config.width,
                config.height,
                config.stride
            ),
            None => println!("ramfb config: inactive"),
        }
        ramfb_dump::print_and_dump_with_virtio_gpu(
            virtio_gpu_scanout,
            ramfb_config,
            &$guest_ram,
        );
        println!("symbol lines: {}", symbols.len());
        for line in crate::guest_text::symbol_report_lines(&symbols, 8) {
            println!("{line}");
        }
        // Each serial line after `| `: the guest cannot print a host record here.
        let rendered = crate::guest_text::guest_lines(&String::from_utf8_lossy(&serial));
        println!("serial raw bytes: {} output bytes: {}", serial.len(), rendered.len());
        println!("--- serial (tail) ---\n{rendered}\n--- end ---");
    }};
}

pub(crate) use persist_and_report_stop;
