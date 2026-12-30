extension NativeCLI {
    static let help = """
    BridgeVM native app CLI

    Usage: bridgevm app COMMAND [--json] [--library ABSOLUTE_PATH]

    Look. Works with BridgeVM closed.
      list                 The VMs in your library and their IDs.
      inspect ID           Where the VM is saved, and its CPUs and memory.
      settings ID          Saved settings, not what a running VM uses.
      readiness ID         What would stop the VM from starting.
      backup-verify ABSOLUTE_FOLDER
                           Check an exported disk and boot settings against their manifest.
                           Does not require a VM or import any files.
      data-disk-list ID    Configured data disk IDs and capacities, not live attachments.
      snapshot-list ID     Saved snapshots, newest first.
      snapshot-verify ID --snapshot SNAPSHOT_ID
                           Check the system disk and boot settings against the manifest
                           without restoring. Also check saved memory and devices when
                           checksums are available. Excludes TPM state and data disks.

    Run. BridgeVM must be open; no window opens.
      status ID            VM state and guest service startup, not a live guest check.
      start ID             Start the VM, or continue a suspended one. The guest OS may
                           still be starting up when this returns.
      restart ID           Ask a running VM to restart without a reset. Save work first.
                           Check the VM window for prompts. This does not wait for reboot.
      pause ID             Keep the VM in memory.
      resume ID
      suspend ID           Save the VM to disk. start continues it.
      snapshot-live ID [--name TITLE]
                           Save a running VM with memory, then keep running.
                           If interrupted, check snapshot-list before trying again.
      stop ID              Resume if paused, then ask the VM to shut down. After up to 3 minutes,
                           exit code 3 means it still runs. Another stop can ask again.
                           With Discard changes at shutdown on, copy files outside the VM first.
          --force          Force shutdown. The command waits up to a minute for confirmation.
                           Unsaved work and updates can be lost.

    Label a saved snapshot. The VM may be running.
      snapshot-rename ID --snapshot SNAPSHOT_ID --name TITLE
                           Use the exact ID from snapshot-list. An empty title clears the name.

    Change a VM that is shut down.
      set ID NAME=VALUE    Save one setting for the next start. BridgeVM must be open.
    \(NativeRuntimeSetting.usage)
      snapshot-create ID [--name TITLE]
                           Save the disk and boot settings. The name is for display only.
      snapshot-restore ID [--snapshot SNAPSHOT_ID]
                           Replace the disk and boot settings. Default: newest snapshot.
                           Use an ID from snapshot-list, not the snapshot name.
      data-disk-export ID DISK_ID FOLDER
                           Copy a listed data disk to a new RAW file in an existing folder.
                           Use an exact ID from data-disk-list, for example data-2.raw.

    Export a disk and boot settings. No saved memory, TPM state or data disks.
      snapshot-export ID FOLDER [--snapshot SNAPSHOT_ID]
                           Default: current disk, VM shut down. With an exact snapshot-list ID,
                           copy that saved pair instead, even while the VM runs.
                           Reusing a folder replaces a backup with the same VM ID.

    Storage for create-windows, create-linux, import-windows and import-linux.
      --location FOLDER    Keep the new VM’s files in this existing folder (absolute path).
                           Registration stays in the library. Default: store both in the library.

    Create or import Linux (experimental).
      create-linux NAME --iso ABSOLUTE_PATH [--disk-gib N]
                           Create an empty disk (default 64 GiB). Keep the ARM64 ISO in place.
                           Start the VM and finish installing Linux in its window.
      import-linux NAME --disk ABSOLUTE_PATH [--vars ABSOLUTE_PATH]
                           Copy an installed ARM64 UEFI disk. Shut down the source VM first.
                           For a BridgeVM export, pass the folder as --disk and omit --vars.
      Both commands accept --cpus, --memory-mib, --no-network and --no-clipboard.
      Neither starts the VM or sets up a shared folder.

    Create and install Windows.
      windows-editions ABSOLUTE_ISO_PATH
                           List image numbers and names without creating a VM or downloading drivers.
      create-windows NAME --iso ABSOLUTE_PATH
                           Create a VM and print its ID. The ISO is copied into it, and the
                           Microsoft-signed Windows drivers are downloaded (about 95 MB, once).
          --edition NAME       As the ISO names it, such as "Windows 11 Pro". Default: its first one.
          --edition-index N    Instead of --edition, use an image number from windows-editions.
          --disk-gib 64|96|128|256|512              Default 64.
          --memory-mib 2048|4096|6144|8192|12288|16384|24576|32768
                               Default 6144, or 4096 on an 8 GiB Mac.
          --cpus N             Default 4, or fewer to leave a CPU for macOS.
          --resolution 1280x800|1440x900|1920x1080|2560x1440     Default 1440x900.
          --no-network         Turn off the VM’s network. The Mac still downloads drivers.
          --no-clipboard       Turn off clipboard sharing with the Mac.
          --no-shared-folder   Turn off folder sharing.
          --share-to-windows   Copy Mac files into Windows without syncing Windows changes back.
      import-windows NAME --disk ABSOLUTE_PATH [--vars ABSOLUTE_PATH]
                           Copy an installed Windows disk and optional matching UEFI variables.
                           For a BridgeVM export, pass the folder as --disk and omit --vars.
                           Does not start the VM or transfer TPM state. Have your BitLocker key ready.
                           Accepts --cpus, --memory-mib, --no-network, --no-clipboard and
                           --no-shared-folder or --share-to-windows. Use memory sizes offered by New VM on this Mac.
                           Shut down the source VM before importing.
      install ID           Start installing, in BridgeVM, which must be open.
      install-status ID    Follow the installation.
      install-cancel ID

    Exit codes: 0 done, 1 refused, failed or not confirmed, 2 wrong arguments,
    3 still shutting down, 130 or 143 snapshot canceled. restart, pause, resume, suspend and install return when BridgeVM
    accepts them. If a result is unclear, check status or settings; don't repeat it blindly.
    Passwords and recovery keys are never accepted.
    """
}
