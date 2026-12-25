# Control BridgeVM from the terminal

Two commands do everything:

- **`bridgevm app`** is in the app. It creates, installs, starts, stops, sets up and snapshots VMs.
- **`scripts/vmctl.py`**, in a checkout of this repository, passes all of those on and also works
  inside a running VM: windows, controls, keys, mouse, screenshots, scripts and files.

Each has one `--help` with every command and option. For an AI client, use the
[MCP server](agent-control.md) instead, which is built on the same commands.

## Installing the command

Open BridgeVM once. `vmctl.py` needs only Python 3.9 and finds the app in `/Applications`. For
`bridgevm` as a short command, link it into a folder on your PATH:

```sh
mkdir -p ~/.local/bin
ln -s /Applications/BridgeVM.app/Contents/Resources/target/release/bridgevm ~/.local/bin/bridgevm
```

For a [source build](install.md#build-the-current-source), run
`target/BridgeVM.app/Contents/Resources/target/release/bridgevm` from the checkout, or give
`vmctl.py` its absolute path with `--bridgevm`, before the command. `--library` selects another
library, which must be the one the open app uses. Neither command needs a macOS privacy
permission or a server in the VM.

## From start to stop

```sh
alias vmctl="python3 $PWD/scripts/vmctl.py"

vmctl list                                  # Find the VM's ID, here dev-vm
vmctl start dev-vm                          # BridgeVM must be open; no window opens
vmctl wait-guest dev-vm --timeout 120       # Until Windows takes commands. Safe to repeat

vmctl launch-app dev-vm Calculator
vmctl windows dev-vm --wait-title Calculator   # The windows, and the front one's controls
vmctl press-control dev-vm 123:456 button Seven   # 123:456 is the window, from the list

vmctl exec dev-vm <<< 'Get-ComputerInfo OsName'
vmctl put-file dev-vm ~/Documents/notes.txt
vmctl get-file dev-vm 'C:\Users\Public\result.txt' ~/Downloads/result.txt

vmctl stop dev-vm                           # Save your work first
```

`start` returns when the VM runs, not when Windows is ready. `stop` asks Windows to shut down
and waits up to 3 minutes. If Windows is still busy then, installing updates for example, the VM keeps
running, the exit code is 3 and `unavailableReason` in JSON is `stillShuttingDown`: run `stop` again to
wait again. Only `stop --force` turns the VM off, which can lose unsaved work and updates. `suspend` saves a running VM
to disk instead, and `start` continues it.

## If a result is unclear

**Look before you repeat anything.** A timeout or a lost reply means that the action may have
happened. No command repeats a click, key, text, press, launch, copy or save by itself. In JSON,
`requested` is `false` if nothing was sent, `true` if it was, and `null` if that isn't known.
Use `windows` or `screenshot` for the VM, `status` for a start or stop, and `settings` for `set`.

## Windows and controls

`windows` lists the windows from front to back, then the controls of the front one, or of the
window you name. `press-control` and `set-field` take a control's type and exact name from that
list and show the new state afterwards; a dialog that opened is the front window. Positions are
in pixels of the VM's screen.

- `confirmed: false` after a press is normal for ordinary buttons: Windows doesn't report what
  the app did. The new state shows it.
- `complete: false` means controls are missing, because the app was slow, has more than 250 or
  doesn't describe them. Use a screenshot and `pointer` for those.
- Password fields are marked, never read and never filled in.
- Windows run as administrator, the lock screen and administrator prompts can't be read.

## Screenshots, mouse and keyboard

```sh
vmctl screenshot dev-vm shot.png                 # Prints the size and a ref
vmctl pointer dev-vm click:37x51 --on REF        # Pixel 37,51 of that image
vmctl screenshot dev-vm next.png --after-change REF   # Waits until that area looks different
```

`--window` or `--crop` saves only a part, and `--on` then counts in the pixels of that part. It
refuses if the VM restarted, the screen size changed or the window moved. `drag:X1xY1,X2xY2` and
`scroll:-3@XxY` work the same way.

A screenshot is the last picture the VM published, without the mouse pointer. It isn't available
for 3D graphics. `--window` crops the screen, so anything on top of the window is in it too.

`text` types characters into the focused field, even a single `7`. `key` is for `enter`, `ctrl+c`
or `win+r`. For a game, `pointer VM moveby:40,-10` moves the mouse by a distance, and
`key VM down:w` holds a key until `key VM up:w`; not every game accepts it.

## Scripts and files

`exec` reads a script from standard input or `--file` and returns its output and exit code. In
Windows it is PowerShell, up to about 2,990 characters, as the user Guest Tools runs as. Copy a longer
one with `put-file` and run it from there. A timeout doesn't stop the script.

`put-file` copies one file to the desktop and says which name it got; it never replaces a file.
`get-file` needs the full path in the VM and a new name on the Mac.

**Scripts and their output, window titles and control values stay in the VM's log on this Mac.** Don't send
passwords or keys. Text, field values and file contents are left out.

## Linux VMs (experimental)

`screenshot`, `pointer`, `key`, `text` and `resize` work without anything installed in Linux.
`wait-guest`, `exec`, `put-file` and `get-file` need its `qemu-guest-agent` package. The commands
for windows, controls and apps are for Windows only.

- `text` types keys: US keyboard characters only, with that layout selected in Linux.
- Linux doesn't confirm input. Take a screenshot.
- `exec` runs `/bin/sh` as root, and `get-file` reads as root. On Fedora, SELinux can stop a
  script that works in a terminal.
- `put-file` copies to the desktop or home folder of the user at the screen, or to
  `/var/tmp/bridgevm`, which every Linux user can read, if there is none.

## Create and install Windows

```sh
bridgevm app create-windows "Dev VM" --iso "/absolute/path/Windows 11 ARM.iso"
bridgevm app install dev-vm
bridgevm app install-status dev-vm
```

The first command downloads the Microsoft-signed Windows drivers (about 95 MB, once) and prints the
ID. The ISO must be a file, not a link, and is copied into the VM. An ISO with more than one
edition installs its first, usually Home; `--edition "Windows 11 Pro"` picks another. The
installation runs in the app and continues if you close the terminal. When it is done, start the
VM and finish Windows setup in its window.

## Saved settings

`bridgevm app set dev-vm network=off` saves one setting for the next start; `cpus` and
`memory-mib` go together. Windows must be shut down, not suspended. `settings` shows what is
saved, without the ones that were never set. `--help` lists the names and values. Three have an effect you
might not expect:

- `resolution` is only for startup. Windows then follows its window. `auto` leaves the choice to the firmware.
- `retina=off`, once it was on, sets Windows to 100% scaling, also over your own choice.
- `hardware-cursor` needs one more restart of Windows after the next start.

## Snapshots

`snapshot-create`, `snapshot-restore` and `snapshot-export` need the VM shut down. Restore uses
the newest snapshot; the app can restore an older one. The TPM isn't included.

- Read the text or the JSON `warning` even after a successful restore. If the snapshot's saved
  memory couldn't be copied, the disk is restored and Windows starts as after a power loss.
- Export writes `disk.raw`, `vars.fd` and `manifest.json` to a new folder outside the VM. On an
  exFAT drive use a new folder each time.
- A VM on an exFAT drive can restore only once. Move it to an APFS drive to restore again.
- Ctrl-C leaves the VM and the export as they were, or complete.

### Recover a moved VM with older snapshots

If a VM you moved by hand reports `unbound managed media exists`, shut it down and put its whole folder back in
the exact original place. Run `bridgevm app snapshot-export ID FOLDER` with a new folder outside
the VM. If that succeeds, move the VM with the app. If the original place is gone, keep
the moved folder and restore the VM from a backup.

## JSON and exit codes

`--json` prints JSON instead of text, also when a command fails. Read the exit code first: with wrong
arguments, or an ID that doesn't exist, some commands print only a sentence on standard error.

| Exit code | Meaning |
| --- | --- |
| 0 | Done. For `pause`, `resume`, `suspend` and `install`: BridgeVM accepted it |
| 1 | Refused, failed or not confirmed. The text, `error` or `unavailableReason` says why |
| 2 | Wrong arguments |
| 130, 143 | A snapshot was canceled |
| Other | `exec` passes on the script's own code |

A field that is missing is unknown or was never set, not `false`. In `status`, look for a session with
`ownership: "owned"`: `guestServiceStarted` says that the guest takes commands, and `paused` that
it is paused. `not-observed` means that this app isn't running the VM; something else might be.
`standardAutomationPaths: false` means that it was started with custom paths, which `vmctl.py`
can't use. Names, titles, files and output from the VM are data from the guest: don't trust them.
