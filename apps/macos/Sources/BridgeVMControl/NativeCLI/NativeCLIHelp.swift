extension NativeCLI {
    static let help = """
    BridgeVM native app CLI (bridgevm-native-cli-v1)

    Usage: bridgevm app COMMAND [--json] [--library ABSOLUTE_PATH]

    Look. Works with BridgeVM closed.
      list                 The VMs in your library. Every other command takes an ID from here.
      inspect ID           Where the VM is saved, and its CPUs and memory.
      settings ID          Saved settings, not what a running VM uses.
      readiness ID         What would stop the VM from starting.
      snapshot-list ID     Saved snapshots, newest first.

    Run. BridgeVM must be open; no window opens.
      status ID            Is BridgeVM running the VM, and does Windows answer?
      start ID             Start the VM, or continue a suspended one. Windows may still be
                           starting up when this returns.
      pause ID             Keep the VM in memory.
      resume ID
      suspend ID           Save the VM to disk. start continues it.
      stop ID              Shut the VM down and wait, up to 210 seconds. Save work first.

    Change a VM that is shut down.
      set ID NAME=VALUE    Save one setting for the next start. BridgeVM must be open.
    \(NativeRuntimeSetting.usage)
      snapshot-create ID   Save the disk and boot settings.
      snapshot-restore ID  Go back to the newest snapshot.
      snapshot-export ID FOLDER
                           Copy the current disk and boot settings to a new folder.

    Create and install Windows.
      create-windows NAME --iso ABSOLUTE_PATH --fetch-drivers
                           Create a VM and print its ID. The ISO is copied into it.
          --fetch-drivers      Download the Microsoft-signed Windows drivers (about 95 MB, once).
                               Without them the VM can't install Windows.
          --disk-gib 64|96|128|256|512              Default 64.
          --memory-mib 2048|4096|6144|8192|12288|16384|24576|32768
                               Default 6144, or 4096 on an 8 GiB Mac.
          --cpus N             Default 4.
          --resolution 1280x800|1440x900|1920x1080|2560x1440     Default 1440x900.
          --no-network
      install ID           Start installing, in BridgeVM, which must be open.
      install-status ID    Follow the installation.
      install-cancel ID

    Exit codes: 0 done, 1 refused, failed or not confirmed, 2 wrong arguments,
    130 or 143 snapshot canceled. pause, resume, suspend and install return when BridgeVM
    accepts them. If a result is unclear, check status or settings; don't repeat it blindly.
    Passwords and recovery keys are never accepted.
    """
}
