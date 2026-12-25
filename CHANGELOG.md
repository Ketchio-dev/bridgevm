# Changelog

All notable changes to BridgeVM are documented in this file.

## Unreleased

### Added

- **Install Guest Tools** also installs the signed VirtIO serial and network drivers, so
  Windows from another VM app gets its network, clipboard sharing and shared folders without
  finding drivers first. BridgeVM downloads them once (about 95 MB). Not yet release-verified.
- `vmctl.py` and the MCP server can copy a file to the desktop in Windows or Linux
  (`put-file`) and copy one back (`get-file`). In MCP each direction is a
  separate `--allow` group, limited to one Mac folder you name with `--files`.
  They can also wait for a window to appear or close. Not yet release-verified.
- `vmctl.py windows` and its MCP tool list all kinds of controls with their values,
  not just buttons, and no longer need a separately built helper in Windows.
  `press-control` presses one of them by name and `set-field` fills one in; both can
  return the resulting windows and controls in the same call. Needs the Guest Tools of this
  version. Not yet release-verified.
- Files and folders dropped on a Linux VM's window are copied into Linux when it runs
  `qemu-guest-agent`. Not yet release-verified.
- The MCP server has 19 tools instead of 44, with shorter descriptions, one usual loop
  and errors that say the next step. Tool names, arguments, results and some `--allow`
  groups changed: see `docs/agent-control.md` and run the setup command again.
- The command line is smaller, with [one guide](docs/cli.md). `bridgevm app set ID NAME=VALUE`
  saves any setting. `vmctl.py windows` always lists the controls too, and a screenshot's
  `ref` replaces five options of `screenshot` and `pointer`. `bridgevm app doctor` and
  `vmctl.py frame-size`, `input-capabilities` and `caret` are gone.
- `vmctl.py` and the MCP server work with Linux VMs in the library: screenshots, keys,
  text, mouse and resize. What needs Guest Tools says so. Not yet release-verified.
- **Second display** (experimental, off by default), in the VM's Settings under
  **Display**, gives Windows
  another monitor in a window of its own, which can go on another Mac screen.
  Each window sets its own display's size, and windows can be dragged from one to
  the other. Needs the VirtIO display driver and the Guest Tools of this version;
  App Windows then uses two Mac displays. 3D graphics aren't available with it. Not yet release-verified.
- **Open Windows files on Mac**, off by default in the VM's settings, adds
  **Open on Mac** to the menu Windows shows for a file (under **Show more
  options** in Windows 11). Documents, pictures, sound and video open in the
  Mac's default app; anything else is shown in Finder. A file outside the shared
  folder opens as a copy in Downloads. Needs the Guest Tools of this version.
  Not yet release-verified.
- Files dragged out of a Windows window go to the Mac: hold them outside the VM
  window until their icons appear, then drop them in Finder. The originals stay
  in Windows. Needs the Guest Tools of this version. Not yet release-verified.
- **Discard changes at shutdown**, in the VM's Settings under **Disk**, runs
  Windows on a copy of its disk and deletes the copy when Windows shuts down.
  Restarting or suspending Windows keeps the changes; data disks, shared folders
  and the TPM aren't rolled back. Needs an APFS drive. Not yet release-verified.
- **Create Snapshot** also works while Windows runs. Windows stops for a few
  seconds, and restoring the snapshot continues it from that moment with its
  apps open. Not available with 3D graphics or data disks, or on a drive that
  isn't APFS; restoring still needs Windows shut down. Not yet release-verified.
- A suspended Windows saved by another BridgeVM version is refused with a
  message instead of a failed start.
- **Insert Disc Image…**, in the VM's menu in the library and the **Virtual
  Machine** menu, puts an ISO in a disc drive while Windows runs, and **Eject
  Disc Image** takes it out. Guest Tools mounts it as a DVD drive; without them,
  open `disc.iso` on the BVDISC drive. Windows can't write to it, and the drive
  is empty again after Windows shuts down. Not yet release-verified.
- **Suspend** saves a running Windows to the Mac's disk and ends the VM
  process; the next start continues Windows where it was, with its apps open.
  It is in the VM's menu, the **Virtual Machine** menu, the question a closing
  VM window asks, and `bridgevm app suspend`. While Windows is suspended its
  disk is left alone: snapshots, duplicating, moving and expanding the disk
  wait, and a start after its settings changed is refused until you change them
  back or choose **Discard Suspended State…**. Not available with 3D graphics
  or while the Guest Tools drive is attached. Not yet release-verified.
- A VM can have up to eight data disks, which Windows shows as extra drives:
  while Windows is shut down, choose a size under **Settings › Hardware** and
  click **Add Disk**. Guest Tools formats the new disk the next time Windows
  starts. Duplicating, moving or deleting the VM takes its data disks along;
  snapshots don't include them. A data disk whose file is missing or in use is
  left out and Windows starts without it. Not yet release-verified.
- Import accepts Parallels disks: drop a `.pvm` or the `.hdd` inside it on the
  disk field, or choose an `.hds` file inside the `.hdd`. Split disks work, and a
  VM with snapshots imports its current state; the original stays unchanged.
  Checked against disks made by Parallels Desktop; no Windows installation from
  Parallels has been started in BridgeVM yet
  ([#1495](https://github.com/Ketchio-dev/bridgevm/issues/1495)).
- Files dropped from Finder on the VM window or on an app window land where
  you drop them, as a drag between Windows windows would: on a File Explorer
  folder window they move into that folder, and on an app such as Notepad it
  opens them. Anywhere else, or when the window takes nothing, they stay on
  the Windows desktop as before. Not yet release-verified.
- **App Windows** (experimental): while Windows runs with Guest Tools
  connected, **Virtual Machine › Enter App Windows** shows each open Windows
  app window as its own Mac window instead of the whole Windows desktop.
  Windows draws each window's title bar and borders, so you move, resize,
  minimize and close windows there; the Mac windows follow, in Windows' order.
  ⌘\` and the **Window** menu switch between them, dialogs and menus open
  above their windows, Start, Search and Quick Settings open above the others,
  and Windows notifications show in the corner. Whatever window Windows has in
  front gets a Mac window too, such as the Windows Update restart prompt or
  Edge's first-run page, and while Windows shows a UAC prompt or the
  Ctrl+Alt+Delete screen, the whole Windows screen shows above the app
  windows; a UAC request waiting in the hidden taskbar opens from the
  **Window** menu. While it is on, the Windows taskbar is hidden and set to
  auto-hide so maximized windows reach the Dock; leaving App Windows, or the
  next start of Guest Tools, sets it back. When Windows restarts, the VM
  window shows it starting and App Windows comes back once Guest Tools runs
  again. Each VM keeps the choice: its next start returns to App Windows the
  same way, until you choose Leave App Windows. While the VM is paused, each
  app window is dimmed with Resume over it, as the VM window is. Files dropped
  on an app window go to Windows as in the VM window, and the copy's notice
  shows in that app window. App Windows follows a change of
  the Mac screen (Dock, resolution, display). Notices the VM window shows,
  such as low disk space or Guest Tools not responding, show in a small panel
  at the bottom of the screen while App Windows is on. The BridgeVM Dock icon
  opens the Windows Start menu, and its menu lists Windows Start Menu, the
  Windows apps and Leave App Windows. Control-Command-C (⌃⌘C) enters and
  leaves App Windows. With no Windows app open, as after Windows restarts, the
  panel at the bottom of the screen says how to open Start or show the Windows
  desktop. An app window moved on the Mac, by Window › Center, Move & Resize
  or a window manager, moves in Windows too. Not yet release-verified.
- A mouse's back and forward buttons now reach Windows: Explorer and other
  apps go back and forward with them, as on a Windows PC. This needs
  Guest Tools from this build; with older Guest Tools the buttons do nothing
  in Windows, as before.
- In App Windows, **Virtual Machine › Show Windows Taskbar**, also in the
  Dock menu, shows the Windows taskbar at the bottom of the Mac screen, with
  its tray icons and their menus, and gives maximized windows the space above
  it; **Hide Windows Taskbar** hides it again. Each VM keeps the choice. Not
  yet release-verified.

### Fixed

- Moving, duplicating or importing a VM to an exFAT drive no longer says the drive lacks free
  space when it has enough. Not yet release-verified.
- If BridgeVM quits or crashes while it copies a VM to another drive, the VM is back in the library
  at the next start, in its original folder, and the unfinished copy is removed. The VM was
  missing from the library before. Not yet release-verified.
- Moving a VM to a FAT32 drive says that its disk is too large for that drive. Not yet release-verified.
- A VM that is being moved stays in the library when an import or duplicate finishes meanwhile.
  It was listed as an unfinished move whose files may be missing. Not yet release-verified.
- Shared folders no longer lose files in these cases:
  - With **Discard changes at shutdown** on, a file that changed several times came back
    on the Mac in its old version at the next start.
  - Renaming the shared folder in Windows and then making a new one with that name, or saving a
    file over 8 MB on the Mac just then, deleted the other files on the Mac. The new
    folder now gets the Mac's files. Needs the Guest Tools of this version.
  - A file changed on both sides while Windows was off kept only the Mac's version. The
    Windows version now stays next to it as "<name> (Windows copy)".
  - A file deleted in Windows now goes to the Mac's Trash instead of being deleted for good.
    Drives without a Trash, such as some network drives, still delete it, and apps' temporary files
    ("~$…" and ".tmp") don't go there either.
- Installing Windows from an ISO works on macOS 27. Every installation stopped at "couldn't
  prepare the setup files from the Windows ISO", because macOS took too long to mount
  the setup disk. v0.1.2 has the same defect.
- Creating a Windows VM needs only the ISO: **Create** downloads the drivers and starts the
  installation. `bridgevm app create-windows` always gets the drivers; `--fetch-drivers`
  is no longer needed.
- A finished Windows installation no longer leaves about 15 GB behind: the copy of the ISO in
  the VM and a hidden setup disk in the library folder. Setup disks of earlier versions are removed.
- Korean text copied on the Mac from a Finder name or a PDF no longer pastes
  in Windows as separate letters (ㅎㅏㄴ).
- One folder that Windows can't open, or that a program deletes while the
  shared folder is being read (an npm install, a build), no longer pauses the
  whole shared folder. The rest keeps syncing, and the Mac's files in that
  folder are left alone. The fix arrives with the Guest Tools update BridgeVM
  installs when Windows starts.
- When the Mac can't read or write the disk image, Windows now gets a disk
  error instead of being told its request was invalid.
- A slow disk write or TRIM no longer holds back later reads from the same
  virtual CPU, and Windows' disk health queries no longer stop the VM until
  running disk work ends.
- UDP packets larger than about 1,470 bytes sent by the VM now leave the Mac.
  They were dropped, which could keep a VPN that signs in with a certificate
  from connecting.
- Linux VMs can use the Mac's microphone: **Use microphone** in the VM's settings, off
  by default, as in Windows VMs. Not yet release-verified.
- A Mac microphone that fails to open, for example while AirPods are still
  connecting, is tried again every two seconds while Windows records. Windows
  recorded silence for the rest of the call before. Not yet release-verified.
- Linux can go to sleep and wake up with its keyboard and mouse working. A key
  press or a click in the VM window wakes it, and the window says so while it
  sleeps. Shut Down and Restart wake it first. Not yet release-verified.
- Linux can use the installer ISO's drive; its driver refused the drive before.
  Not yet release-verified.
- Reading an inserted disc image from a slow drive no longer holds up Windows
  and its sound.
- After a restart, a Windows program that reused a network port the previous
  session had open to the same server could time out. It now connects.
- Saving the UEFI variables writes much less, and removes the 64 MB file an
  interrupted save left in the VM.
- A Windows edit or deletion could overwrite a Mac edit of the same size
  and timestamp in the shared folder. For files up to 8 MiB with a known
  synced hash, BridgeVM now checks the Mac contents first and keeps a
  conflicting Windows edit in a separate copy.
- A partial scroll no longer carries over when the window loses focus or a
  modifier changes. A normal scroll could otherwise trigger Ctrl+wheel zoom.
- With two VMs in App Windows, a window Windows brings forward in one VM now
  moves the Virtual Machine menu and Control-Command-C to that VM, as a click
  on the window does.
- In App Windows, the Mac now keeps the window Windows brings forward below a
  notification or an always-on-top window (Task Manager), as Windows does;
  its shadow fell over them, and a click there went to its Mac window.
- In App Windows, VoiceOver gave each app window the size of the whole
  Windows desktop; it now says the size of the window it shows.
- In App Windows, ⌘M and Window › Minimize did nothing to an app window, and
  File › Close was greyed out. They now minimize or close the window in
  Windows too.
- In App Windows, Window › Minimize All (Option-Command-M) also minimized
  the Windows taskbar shown on the Mac into the Dock. It now minimizes the
  app windows only.
- Open Display in the library while a VM was in App Windows showed its VM
  window but brought App Windows back the next time the window opened, and
  while App Windows waited for Guest Tools (after a Windows restart) it hid
  the window again once Guest Tools ran. For a running VM without an open
  window, such as one started from the command line, it entered App Windows
  instead of showing the VM window. Open Display now leaves App Windows for
  that VM, as Leave App Windows does.
- In App Windows, moving a Windows window filled the VM's Guest Tools
  activity with every step of the move, pushing Guest Tools' own messages
  out, and made the app redraw the VM's views at each step.
- In App Windows, while the Windows taskbar or a notification showed, a
  window Windows brought forward took the keys but could stay hidden behind
  the library or another VM's windows. It now comes to the front, with the
  taskbar or notification still above it.
- In App Windows, a Windows window kept off the taskbar, such as a tray app's
  settings window, no longer disappears from the Mac when another window is
  brought forward. The fix arrives with the Guest Tools update BridgeVM
  installs when Windows starts.
- In App Windows, one Windows window titled with only an invisible character
  (a byte-order mark, U+FEFF) ended App Windows: BridgeVM said it couldn't get
  the window list. Such a window now shows like any other. The fix arrives
  with the Guest Tools update BridgeVM installs when Windows starts.
- In App Windows, restoring a minimized app window from the Window menu or
  its Dock tile no longer logs a refused focus request in the Guest Tools
  activity; the restore brings the window forward in Windows.
- Text typed faster than Windows took it, such as by a text expander, or typed
  while Windows was busy, dropped keys once 64 were waiting. Typed text now
  waits as one piece behind the text Windows is taking.
- In App Windows, the clipboard history and emoji panel (Win+V, Win+.) and the
  snap layouts over a window's maximize button showed only inside the app
  windows they overlapped. They now show whole, as windows of their own. The
  fix arrives with the Guest Tools update BridgeVM installs when Windows
  starts.
- In App Windows, the Windows taskbar came back inside the app windows over
  the bottom of the screen after Windows Explorer restarted (a crash, an
  installer). It is now hidden again within a moment. The fix arrives with
  the Guest Tools update BridgeVM installs when Windows starts.
- Typing into Windows paused for about 20 seconds, and keys typed meanwhile
  could be lost, when another Windows window opened or closed while you typed.
  Guest Tools now types the text the older way when Windows does not take it
  within a second. The fix arrives with the Guest Tools update BridgeVM
  installs when Windows starts.
- In App Windows, Virtual Machine › Settings…, Show Open Windows and Windows
  Apps › All Apps… showed nothing: they opened on the hidden VM window, and
  Settings left that way kept Windows from starting. They now open in a window
  of their own.
- In App Windows, a window dragged in Windows moved its Mac window about 16
  times a second, so the Mac window trailed it in steps. It now follows nearly
  every move Windows makes (about 36 of 38 a second, measured). The fix
  arrives with the Guest Tools update BridgeVM installs when Windows starts.
- In App Windows, a Windows Terminal window brought a small square under the
  Mac menu bar, at the left of the screen, and a "PseudoConsoleWindow" item in
  the Window menu. They no longer appear. The fix arrives with the Guest Tools
  update BridgeVM installs when Windows starts.
- In App Windows, Window › Move & Resize and Fill moved an app window but
  kept its size. A window Windows lets you resize now takes the new size in
  Windows too; a dialog of fixed size or a maximized window still only moves,
  and a window Windows will not make that small keeps the size Windows gives
  it. The fix arrives with the Guest Tools update BridgeVM installs when
  Windows starts.
- After a VM pause, or long playback on an output whose clock runs slightly
  fast, sound could keep clicking until it stopped and started again. Playback
  now rebuilds its 40 ms reserve once it runs dry.
- On a busy Mac, BridgeVM could fetch Windows' sound too late, which can cause
  gaps or a short repeated sound. The thread that fetches it now runs with
  realtime scheduling.
- If the Mac's sound output stops asking for sound during playback, BridgeVM now
  reopens it after 2 to 3 seconds instead of staying silent.

### Removed

- `bridgevm hvf`, two developer reports for the experimental 3D graphics.

## [0.1.3] - 2026-12-07

A General Preview fix release built from main at `70d424f3b`. It fixes
keystrokes that were lost, or BridgeVM quitting unexpectedly, when typing while
BridgeVM was still pasting text into Windows; 0.1.1 and 0.1.2 have this bug.
The product state and the release contract are unchanged: an Engineering
Preview with 3D off, ad-hoc signed and not notarized. Installing it over 0.1.2
replaces the app only; VMs and settings are unaffected.

### Fixed

- Keys typed on the VM display while BridgeVM was still pasting text into
  Windows through the clipboard were lost, or BridgeVM quit unexpectedly. Text
  goes through the clipboard when it is not plain ASCII (Korean, for example)
  on the input path BridgeVM uses at the Windows sign-in, lock and UAC screens,
  for multi-line text, and with older Guest Tools. The compiler that builds the
  release (Xcode 16.4) freed the waiting keys before BridgeVM replayed them;
  BridgeVM's code now avoids that, and CI runs the app's tests built the way
  the release is.

## [0.1.2] - 2026-12-07

A General Preview update built from main at `42ff22fdb`, with everything
changed since 0.1.1 below. Most changes tidy the library, dashboard, Settings,
Create and Import screens. It also fixes Expand Disk, which never turned on in
0.1.1, and updates serde_json for two security advisories. The product state and
the release contract are unchanged: an Engineering Preview with 3D off, ad-hoc
signed and not notarized. Installing it over 0.1.1 replaces the app only; VMs
and settings are unaffected.

### Changed

- The VM dashboard has one row of actions: Start (or Open Display), then Shut
  Down, Restart and Pause as icons beside it, then Settings, Advanced Controls
  (now a wrench icon) and More Actions (…). In a narrow window the icons move
  to a second row, and then Settings shrinks to an icon, so no title is cut
  short. While Shut Down waits for Windows, the wait and Force Stop… appear
  under the buttons.
- The dashboard header no longer shows the engine and "Basic display · 3D off"
  for every VM. It adds a line only for experimental 3D ("Experimental 3D" or
  "Experimental 3D from the next start") or when the graphics mode is unknown.
  A failed start is shown once, in red under the buttons.
- One menu of VM actions: the "…" button beside a VM in the library, its
  right-click menu and the dashboard's More Actions all offer Settings…, Show
  in Finder, Start when BridgeVM opens, Pause, Duplicate…, Move to Another
  Folder…, Refresh Library and Delete…. Duplicate… is greyed out while the VM
  runs.
- Library: the redundant All VMs toolbar button is gone, and the search field
  reads "Search". With a VM selected, the command palette (⌘K) offers Start or
  Open Display for it, and Shut Down when Windows can be shut down. It lists
  "Go to" the VM once, without a second "Open Controls for" entry that did the
  same thing.
- Settings: "Keep Mac awake while Windows is running or installing" and "When
  the VM window closes" have their own All VMs section, because they apply to
  every VM. Memory and CPUs have a row each, with the stepper at the right edge
  like the other controls. Virtual disk size takes two rows: the current size,
  then the new size and Expand Disk…. Sharing shows "Mac folder" and "Windows
  folder" once each.
- Creating a VM: "Download from Microsoft" beside the Windows 11 Arm ISO opens
  Microsoft's download page. The driver folder and SHA-256 manifest are under
  "Use drivers you already have" instead of always on screen. The first-run
  page links the ISO too ("Get the Windows 11 Arm ISO from Microsoft").
- Importing a VM asks only for the Windows disk. The UEFI variables and TPM
  files are under "Keep BitLocker and boot settings from the original VM", and
  while Import is greyed out the page says what it still needs.
- Titles follow macOS conventions. An ellipsis marks buttons that ask before
  they act (Force Stop…, Expand Disk…, Restore… and Delete… on a snapshot,
  Verify and Restore…) and the busy Start button (Working…). Show Open Windows
  and Show All Warnings act at once and no longer have one. Choose or Drop
  File…, Choose or Drop Folder…, Ask Each Time and Install Display Driver are
  in title case. The VM menu says Pause instead of Pause VM, and a busy TPM is
  called "TPM" instead of "security chip".

### Fixed

- Expand Disk never turned on in 0.1.1. In release builds the size check
  rejected every number, so the button in Settings › Hardware stayed greyed out
  and the note kept asking for a whole number. Expand Disk… now accepts a valid
  size.
- Port forwards: changing a running VM's forward to another Windows port while
  keeping its Mac port no longer turns the forward off. BridgeVM closed and
  reopened the Mac port, which failed while a connection that had just used it
  was still closing. The Mac port now stays open.
- VoiceOver reads the "…" menus as "More Actions" on the dashboard and
  "Actions for" the VM's name in the library. Before, it read the symbol's own
  word ("More", or its equivalent in the system language).
- Accessibility tools no longer see each element on the Import page and in
  Advanced Controls listed two or three times under its card's title.
- Advanced Controls says "No Guest Tools activity yet" instead of showing an
  empty black box before Guest Tools report anything.
- In a narrow library window, the "Virtual machines" header fits (New VM keeps
  only its icon). The Configuration titles stay level when a value such as
  "Shared network (NAT)" wraps. The "Library items needing attention" line is
  no longer small orange text that was hard to read.
- Security: serde_json is updated to 1.0.157 for advisories RUSTSEC-2026-0649
  and RUSTSEC-2026-0650.

## [0.1.1] - 2026-12-05

A General Preview update built from main at `317b034ee`, with everything
changed since 0.1.0 below. The interface is in English; 0.1.0 opened in
Korean. The product state and the release contract are unchanged: an
Engineering Preview with 3D off, ad-hoc signed and not notarized. Installing
it over 0.1.0 replaces the app only; VMs and settings are unaffected.

### Changed

- Standard display: while frames are streaming, virtual CPU timers use a lower-latency host setting. In a full-screen Basic Display animation at 1280×800 on a 75 Hz monitor, BridgeVM published 56–57 frames per second, up from 51–55.
- Standard display: the app can now take a new Basic Display frame on the same display tick that requests it. In the same 75 Hz test setup, about 96% of measured frames were at most 17 ms old at their target display refresh, measured from when BridgeVM finished copying the frame. This is not a measurement of when the frame actually appeared on screen.
- Standard display: BridgeVM retries the copy when it detects Windows writing a Basic Display frame during the copy. In the full-screen animation test, about 4% of sampled frames were torn before the change and none were observed after it.
- Experimental 3D display: while Windows streams frames, the virtual CPUs now tell macOS they run on a frame deadline, so they move to the Mac's performance cores. A 75 Hz Direct3D window then costs Windows about half the CPU time and the virtual machine less than half. The slowest frames improve by about 2 ms. The Mac uses about 0.2 W more CPU power while frames stream and nothing extra when the screen is still. `BRIDGEVM_FRAME_WORKGROUP=0` turns this off.
- When no new keyboard or pointer input has arrived, the virtual machine's check of its input file no longer takes the file lock or looks up the path. Each check stalls the first virtual CPU for about 14 µs instead of 110 µs, 30 times a second.
- Experimental 3D display: when Windows hands the graphics device new commands, the virtual CPU no longer waits for the platform lock, which cuts the CPU time Windows spends in its kernel during a 75 Hz Direct3D window by about 7%.
- Experimental 3D display: the host thread that runs Windows' graphics commands no longer makes the virtual CPUs wait while it hands work to the renderer or copies a finished frame to the window. On a 75 Hz Direct3D window this cuts the CPU time Windows spends in its kernel by about 30%.
- Experimental 3D display: Windows' graphics commands now run on their own host thread, so the virtual CPU that sends one is free again at once. On a 75 Hz Direct3D window this halves the CPU time Windows spends in its graphics driver.
- Experimental 3D display: each Windows frame now takes one fewer full-screen copy on its way to the window, and page flips no longer remap the frame buffer. On a 75 Hz Direct3D window this cuts the CPU time Windows spends in its display driver by about a third.
- Experimental 3D display: the host renderer now reports finished GPU work by itself, so the virtual CPUs no longer stop to ask it. On a 75 Hz Direct3D window this cuts the renderer thread's CPU use by about 40%.
- With experimental 3D graphics, Windows now draws at the refresh rate of the
  Mac screen the VM starts on (for example 60 Hz on a 60 Hz monitor, 144 Hz on a
  144 Hz one) instead of always 120 Hz, at any window size. A 60 Hz or 75 Hz
  screen no longer does extra graphics work for frames it cannot show. Moving
  the window to another screen takes effect at the next start. The standard
  display is unchanged.
- Experimental 3D graphics, per VM, in builds that include the 3D components:
  Settings › Display › Use 3D graphics (experimental), then Install 3D Driver.
  Windows downloads an open-source, Microsoft-signed GPU driver from GitHub
  (about 2.7 MB) and checks it before installing. Apps may draw incorrectly.
  Remove 3D Driver returns Windows to the standard display driver from the next
  start; turning the switch off alone leaves Windows with a basic display while
  the 3D driver is installed.
- Experimental 3D: finished Direct3D and Vulkan GPU work reaches Windows as
  soon as the Mac's GPU completes it, instead of at the guest's next timer
  tick. A vsync'd Direct3D 11 window at 120 Hz now misses far fewer frames
  (measured: 95th-percentile frame gap 18 to 12 ms, no gaps over 25 ms).
- Experimental 3D: with a renderer that has Direct3D forwarding (Neptune), the
  signed open-source Windows GPU driver gets it next to Vulkan, so the desktop
  and Direct3D 11 apps can use the Mac's GPU in the lab setup.
- Development builds can bundle the pinned Venus and Neptune (DXMT) host 3D stack
  with `BRIDGEVM_BUNDLE_3D_STACK=1`; release builds still leave it out.
- A running VM uses about 190 MB less memory. The 3 MiB firmware no longer
  fills a 64 MiB region, and the UEFI variable file is read straight into the
  flash device instead of through two 64 MiB copies that stayed resident
  (measured: 6397 to 6208 MB footprint for a 6 GiB Windows VM at idle).
- The app now states and enforces macOS 15 as its minimum. The engine uses the
  Hypervisor.framework GIC API that first shipped in macOS 15, so on macOS 14 a
  VM could not start even though the app opened.
- The Fast VZ (Linux) and QEMU compatibility engines were removed from the app.
  A VM saved with one of them stays in the library, marked as no longer
  supported, with its files untouched, and can be deleted from there. The
  command palette, "Start when BridgeVM opens" and automatic startup no longer
  offer to start it.
- `bridgevm app start` runs the same start as the Start button: a failure now
  prints the app's own sentence with the underlying error, and a VM whose
  settings were saved after the app loaded them starts with the saved
  settings instead of being refused. Stop and install no longer refuse after
  a settings change either; install uses what is saved. The JSON schemas
  changed accordingly (`bridgevm.app-start.v2`, `bridgevm.app-stop.v2`,
  `bridgevm.app-install-command.v2`, `bridgevm.app-create-windows.v2`, which no
  longer carries `configurationDigest`).
- A VM started from the CLI keeps booting if Windows takes longer than 30 s to
  report ready, as after a Start click; the CLI still reports that readiness
  was not confirmed.
- A Windows install finishes sooner: the new disk is hashed once when it is
  sealed instead of six times (about 2–3 minutes less for a 64 GiB disk,
  estimated). Snapshot create, export and disk import no longer re-read the
  whole disk to verify right after writing it; a restore still verifies
  before it touches the VM. A restore reads the snapshot once instead of
  twice: it hashes only the staged copy it publishes (median 157 s to 74 s
  for a 64 GiB pair on one Mac). An A19 restore-boot lane, which creates,
  restores and exports a 64 GiB pair, took about 5 minutes instead of about 9
  on the same Mac.
- Two snapshot exports to different names in the same folder can run at the
  same time.

### Fixed

- Clipboard: switching **Share clipboard** off now stops copies in both
  directions, including a large file copy already under way. A Mac copy close
  to the 8 MiB limit is measured as Windows holds it (CRLF line ends), Windows
  images up to the 128 MiB image limit reach the Mac, and older Windows file
  copies kept for pasting expire.
- Clipboard: rich text copied in TextEdit (RTF only) keeps its point sizes in
  Windows instead of arriving at three quarters of its size.
- Typing: a left-Option dead key whose accent is ASCII (⌥N on a German Mac)
  reaches the Mac input method, ⌥⌦ deletes the next word, releasing Control or
  Option releases a held chord at once, Command pressed during a drag no
  longer opens Start, and Korean or Japanese input comes back when focus
  leaves the VM display.
- A paste typed on the older input route keeps waiting while the Mac sleeps,
  instead of expiring at wake and dropping the text typed behind it.
- Trackpad scrolling has the same speed with Retina resolution on, a drag past
  the display edge reaches the edge in Windows, and a held mouse button is
  released when a full disk pauses Windows mid-drag.
- Shut Down presses the power button when a Windows restart overtook the
  request; a close question answered after Windows stopped closes the window;
  Shut Down and Quit asks Windows again after it cancelled an earlier
  shutdown.
- Notices follow the Windows boot they describe: port forwards, audio,
  microphone, disk full, Guest Tools and "folder sharing is off for this
  start" are cleared or kept correctly across Windows restarts, and the
  "Close Settings" hint is no longer shown as a failure after Windows shuts
  down.
- Guest Tools: no repeated install prompt after a Windows restart, no
  needless restart when their drive is already in Windows, and a snapshot
  restore forgets that the replaced Windows had them.
- Settings: a CPU count saved above this Mac's limit can be lowered, live
  port-forward changes survive closing Settings during a Windows restart,
  vm.json keeps settings a newer BridgeVM wrote, Retina and clipboard choices
  are saved as made, and two Settings windows can't restore an old shared
  folder or removed forwards.
- Windows starts on the standard display when 3D graphics can't start.
- Start attaching to a VM that an earlier app left paused resumes it.
- The memory warning counts a running Windows install's VM, and VoiceOver
  announces a disk-full pause over the VM display.
- A logout, restart or shutdown held by a VM file copy says why.
- Typed text (including a Windows sign-in password) is no longer kept in the
  VM's bundle after the run ends.
- `bridgevm app status` matches a running VM whose folder name is decomposed
  Unicode, so `vmctl.py` no longer refuses its guest commands; status shows
  "Preparing to start" during a pending start; the CLI works with a symlinked
  library folder.
- Network: every DNS answer is delivered when a resolver reuses one port, and
  a refused upload resets the Windows connection.
- Snapshots, TPM and library: Reset TPM Identity works when the Keychain key
  is missing, a VM stays listed when its drive drops out during a move, a
  failed or cancelled install can be deleted, and Duplicate asks for a
  disconnected drive.
- The VM window no longer turns black after Windows switches off its basic
  display while the desktop is idle; the desktop stays visible.
- Development builds with the bundled 3D components no longer stop starting
  VMs after the first 3D start (a log file broke the app's signature), and
  never load 3D libraries from the machine that built them.
- VoiceOver no longer reads internal codes such as "hvf-import-invalid",
  "timed-out" or "none" after the error on the New VM sheet and the state and
  startup error on the VM status card. It reads only the text on screen.
- VoiceOver now reads the VM count, the disk size row, the install steps, the
  chosen import files and the Sidebar and folder buttons clearly, and it
  announces when a VM starts running, pauses, stops or needs attention.
- VoiceOver now names each notice over the VM window and its close button, and
  reads a notice aloud when it appears. Startup spinners no longer repeat the
  text beside them, and the VM display gives its size in pixels.
- Shift+Insert and Ctrl+Insert now reach Windows (Paste and Copy). A click that
  is refused while input is backed up no longer sends a lone mouse release, which
  could open a context menu.
- Ctrl+Alt+Delete reaches Windows right away after Windows stops confirming
  input, instead of 30 seconds later, or never if you switched apps. A key or
  button a secure desktop left down is released once input is quiet. Non-Roman
  input sources keep working while a Shut Down waits for Windows.
- When Windows stops confirming keyboard and mouse input, BridgeVM now switches
  to its basic keyboard and mouse (US key layout) instead of refusing every key
  and click. Restarting Windows brings full input back.
- The app does less work while Windows sits idle, with fewer redraws and file
  checks on each tick. The last Guest Tools response time now shows whole seconds.
- The shared-folder notice now says when Windows can't open its shared folder
  (and names it), when a conflict lost a file's Windows version, and that a
  renamed or moved Mac folder can't be found, instead of "can't verify" it.
- The Insert key of a PC keyboard works in Windows, and Num Lock and F14-F19
  no longer type a junk character.
- Windows' text looks sharp on a Retina screen when Retina resolution is
  off: each Windows pixel is shown as a 2x2 block instead of being smoothed.
- Shortcuts with - + / , . and other punctuation now reach Windows as the key
  your Mac keyboard types. On a German keyboard, ⌘- and ⌘+ now zoom in Edge,
  and ⌘- no longer toggles a comment in VS Code.
- With experimental 3D, restarting Windows shows its boot and update screens
  instead of freezing the window on the last desktop.
- A fast trackpad scroll no longer fills Windows' input queue: scrolls waiting
  to be sent are combined into one, so keys and clicks after it are not refused,
  and a mouse-button release is always taken, so the button is not left down.
- While "Shut down Windows" waits for Windows to close its apps, the open VM
  window still resizes the Windows desktop and keeps Windows' own pointer. A VM
  window that is starting now shows "Starting Windows…" until Windows draws its
  first picture, instead of staying black.
- When the drive with a running VM gets below 5 GB free, BridgeVM now warns
  once, before Windows pauses. If a VM on an external drive does pause because
  that drive is full, the notice names the drive instead of saying your Mac's
  disk is full.
- Duplicating or moving a VM to another drive now checks that drive's free
  space first and says so in one sentence, instead of filling the drive
  during the copy and then failing as if the move had broken something.
- When BridgeVM can't extend Windows' C: drive after you expand the disk,
  because a partition is in the way or the extend kept failing, the VM
  window now says so once. Before, only Settings said so.
- Switching to another app while Windows is busy no longer drops what you just
  typed: the rest still reaches the Windows app you typed it into. Keys and
  mouse buttons you were holding down are still let go.
- On a drive that can't give space back (exFAT, HFS+), the app now says once
  per run that the VM's disk file won't shrink when Windows frees space, and
  suggests moving the VM to an APFS drive. Before, this was silent.
- With Retina resolution on, a VM window you minimise on one display and
  restore on a display with another scale now gets the right Windows size,
  instead of staying soft until you resize it.
- Text a Windows program prints (command output, shared-folder listings,
  the serial log) can no longer pose as BridgeVM's own status lines, so it
  cannot show false disk-save or disk-full notices or stall typing and pasting.
- Deleting the selected VM selects the VM next to it, not the first VM
  in the library.
- A Mac file that never reaches Windows now gets a notice: when Windows
  refuses the copy (for example the file is open in a Windows app), and when
  two names differ only in letter case, such as “a.txt” and “A.txt”.
- A folder renamed or deleted on one side of a shared folder no longer
  leaves an empty copy of its old folders on the other side. On the
  Windows side this needs the Guest Tools update.
- Windows restored from a snapshot gets the Guest Tools update at its
  next start instead of only after BridgeVM is reopened.
- Clearing the Mac clipboard now clears Windows too, when Windows still holds
  that Mac copy, so a Mac password manager's auto-clear no longer leaves the
  password in Windows. A copy made in Windows is never cleared this way.
- Cells copied in Excel for Windows paste on the Mac as a table (their text
  and HTML), not as a picture of the cells. Needs the Guest Tools update.
- A Windows copy made while another app briefly held the clipboard (such as
  clipboard history or Office) now still reaches the Mac. Needs the Guest
  Tools update.
- When Windows can't start from the VM's disk, BridgeVM no longer also asks you
  to restart Windows for Guest Tools.
- When the VM's disk has nothing to start, such as an imported disk with
  Windows for Intel or AMD PCs, BridgeVM now says so instead of leaving the
  window on the firmware's text.
- Shared folders no longer lose a Windows save when the same file changes on the Mac before
  BridgeVM has copied that save over. The Windows version is kept next to it as
  "<name> (Windows copy)" and copied to the Mac, and the Mac version keeps the original name.
- Photos copied on the Mac now paste in Windows: the clipboard image limit
  is 128 MiB instead of 32 MiB. Needs the Guest Tools update.
- Importing a Windows disk can now be cancelled while it copies or converts,
  from the first-run import screen or the Create sheet. BridgeVM stops the
  copy, removes the partial files and returns to the import fields.
- A Mac change made just as the shared folder is renamed or deleted in
  Windows no longer makes the Windows folder again with only that file,
  after the Guest Tools update.
- Reopening BridgeVM while Windows runs no longer repeats an old "print
  job didn't reach your Mac" notice.
- Signing out of Windows and back in no longer loses the shared clipboard:
  the Mac's copy is sent to Windows again, so Ctrl+V pastes it without
  copying it once more on the Mac.
- "Keep Mac awake" no longer fails silently: when macOS refuses it, the
  library card of each running VM or Windows install says so and asks
  you to check the Mac's sleep settings.
- Setting the Mac's clock back by more than a couple of seconds while
  Windows runs now sets Windows' clock back too (through Guest Tools),
  instead of leaving it ahead until the next restart.
- Port forwards changed while Windows runs stay changed after Windows
  restarts, instead of going back to the ones the VM started with.
- Copying the same thing again now sends it again. If Windows refused or lost
  a Mac copy, press Command-C again. If files copied in Windows did not arrive,
  copy them again in Explorer.
- "Share clipboard" can be turned off and on while Windows runs; before,
  it was disabled until Windows shut down.
- A shared file with a long name (about 80 Korean or Chinese characters)
  edited on both sides at once keeps its Windows version as a
  "(Windows copy)" with a shortened name, instead of losing it.
- A time zone chosen in Windows stays after a restart or a Mac sleep;
  BridgeVM sets Windows' zone only when the Mac's zone has changed.
- Importing a RAW disk whose copy fails says to check the disk image and
  free space, instead of "Couldn't create the VM or save it to the
  library."
- Windows no longer shuts itself down when the Mac's battery gets low (it
  did at 5 %, losing unsaved work); the Mac handles its own low battery.
- In a VM whose Windows account isn't an administrator, BridgeVM no longer
  tries to update Guest Tools at every launch and reports "Guest Tools
  couldn't update" each time. That update can't work without administrator
  rights, so the current Guest Tools are left as they are.
- Port forwards can now be changed while Windows runs (with Guest
  Tools); before, the field was disabled until Windows shut down.
- When Windows refuses or doesn't answer a forwarded connection, such as RDP
  turned off or a port Windows Defender Firewall blocks, BridgeVM now says
  which Windows port and what to check. Before, the Mac app's connection
  just closed with no explanation.
- A new VM whose Guest Tools setup failed at the first Windows sign-in now
  offers Install Guest Tools after 10 minutes. Before, it said "Waiting for
  Windows to connect" on every start, with nothing to do.
- Importing a VMware VMDK other than qemu-img's default kind, a VMDK
  descriptor file or a Parallels disk now says to convert it, instead
  of importing a few-KB "VM" with no boot partition; the import
  progress shows a spinner until the converter reports a percent.
- Turning Print to Mac off now drops the print jobs waiting for the Mac,
  so they no longer open when printing is turned on again, and a printer
  Windows could not remove is tried again; printing notices no longer
  blame Microsoft Print to PDF for every failure or say "try again" when
  the Mac is out of space.
- A print job no longer prints twice when Windows restarts right after
  printing.
- Importing a disk onto a drive without enough free space now says so
  before copying, instead of filling the drive and failing at the end.
- Importing a disk that another app, such as another VM app, still has
  open now asks you to shut that VM down first, instead of copying a
  disk that is still being written.
- When Guest Tools that worked before can no longer connect, Install
  Guest Tools is offered again and attaches the drive at the next start;
  before, the notice only said to restart Windows.
- Quitting BridgeVM with a Settings sheet open now saves what was typed
  there, such as a new VM name or port forwards, instead of dropping it.
- A VM that alone uses more memory than this Mac can spare, such as one
  made on a Mac with more memory, now says so, as two VMs together
  already did.
- Print jobs from Windows waiting on the Mac are now limited to 32, so a
  Windows program can no longer fill the Mac's disk with them.
- Opening files with BridgeVM while it is closed now gives them to the
  VM that starts with BridgeVM, instead of refusing them before the
  library has loaded.
- When Windows has no driver for the new display adapter, for example
  after restoring an older snapshot, the notice now offers Install
  instead of pointing at Device Manager.
- Renaming, moving or deleting the shared folder in Windows no longer
  deletes the files in the Mac folder at the next Mac change; folder sync
  pauses and says so until the Windows folder is back.
- Windows shows the right time from the start of each boot, at the
  sign-in screen and during Setup too, instead of being off by the Mac's
  time-zone offset until someone signs in.
- Move to Another Folder on a running or busy VM now says why right away.
  Before, it first asked for a folder, and only then said the VM had to be
  shut down.
- Quitting BridgeVM while a VM runs with its window closed now shows that
  VM's window while Windows shuts down, so a Windows app asking to save your
  work can be seen. Before, nothing was shown for up to a minute.
- The "Mac microphone didn't start" notice now goes away once a later
  recording opens the microphone. Before, it stayed until the VM restarted.
- `bridgevm app create-windows` with a file that isn't a Windows 11 for Arm
  disc image now exits 2 (invalid input), as its help says, instead of 1,
  which means the VM may have been created. `install` and `inspect` with a
  mistyped ID, a display name used as an ID, and `stop` on a VM that isn't
  running now say what happened and what to do.
- `bridgevm app snapshot-create`, `snapshot-restore` and `snapshot-export` now
  give the app's plain sentence when they're refused, for example "Shut down
  the VM and wait for other operations to finish before creating a snapshot."
  Before, they printed the helper's lock error, including a process command
  line and pid. The helper's text is still in the JSON `detail` field.
- The VM window now says so when the drive with the VM's disk is unplugged
  or BridgeVM loses contact with Windows, and offers Stop or Force Stop.
  Before, only the library said so, and the VM window, often in full screen,
  just went black or froze.
- A UDP reply larger than 1,472 bytes no longer stops all networking in
  Windows until the VM restarts. Large replies, such as from VPN, voice-call
  or DNS servers, now reach Windows whole, as IPv4 fragments.
- Busy web browsing in Windows no longer drops VPN, voice-call or game
  connections. Each answered DNS lookup used to keep a slot in the
  256-entry UDP table for five minutes. Upload connections now also give
  back their buffer memory, up to about 6 MB each, once it has been sent.
- An idle connection in Windows, such as mail waiting for new messages or an
  RDP or SSH session, whose server became unreachable after the Mac changed
  networks or slept now fails after about two minutes, so the app can
  reconnect. Before, it looked alive to Windows indefinitely.
- A port forward from a Mac port below 1024, such as 80:80, is now refused
  when you enter it, with an example of what works. macOS doesn't let apps
  use those ports. Before, it was saved, didn't work, and the notice blamed
  another app.
- Windows' sound no longer drifts behind the picture during long videos or
  calls. When more than 120 ms of sound is waiting to play, the oldest part
  is dropped, as the microphone already does.
- When Windows' sound can't move to a newly chosen or connected Mac output,
  such as AirPods or AirPlay, the VM now shows a notice until sound plays
  again. Before, Windows was just silent.
- Files dropped on a VM window, or opened with BridgeVM from Finder, while
  Windows is still starting are now copied once Windows is ready. Before,
  they were refused with a message that stayed over the Windows taskbar. A
  failed copy's message now has a close button, and clicks go through the
  progress message to Windows.
- Dropping a folder that holds items the Mac isn't allowed to read, such as a
  whole USB drive with its hidden .Trashes folder, now copies everything else
  and says how many items were skipped. Before, nothing was copied.
- BridgeVM no longer freezes for a moment when a drop of a large folder, such
  as thousands of photos, finishes copying to Windows.
- Restoring a snapshot a second time for a VM on an exFAT drive now says that
  this drive can't do it and that moving the VM to an APFS drive fixes it.
  Before, it said only "Try restoring the snapshot again.", which could never
  work.
- A snapshot can now be deleted while Windows is running, to free space
  without shutting it down. While a snapshot is being made or restored,
  Settings now says to wait for it instead of asking you to shut down a
  Windows that is already off. The snapshot list no longer keeps showing the
  last result, such as "Snapshot restored", after Windows starts again.
- When the Mac refuses to save files coming from Windows through the shared
  folder, for example because the folder is read-only or on a network drive,
  BridgeVM now says so and what to do. Before, those files just never appeared
  on the Mac.
- Restart Now, shown after installing the display driver, no longer shuts
  Windows down and leaves it off when Settings is open for that VM. It now asks
  you to close Settings first, and if Windows still can't start again it says
  why.
- Windows' volume slider and mute button now change the VM's sound. Before,
  Windows always played at full volume, and only the Mac's volume worked.
- A VM window whose Windows has shut down, or failed to start, now has a
  Start Windows button. Before, it offered only Close Window and Open
  Library.
- When VMs running at the same time together use more memory than your Mac can
  spare, each of them now says so in one sentence and suggests stopping one or
  giving the VMs less memory in Settings. Before, macOS just started swapping
  and Windows and the Mac slowed down with no explanation. Nothing is refused.
- The VM window no longer stutters once a second while it shows a VM that
  BridgeVM did not start itself, such as one still running after the app was
  quit and reopened. The check that this VM is still running now happens in
  the background instead of pausing the window each time.
- The terminal installer works on a Mac without the Xcode Command Line Tools.
  It used to call Python and `lipo`, which on such a Mac only open the "install
  developer tools" dialog, so it failed or wrongly said the app was not Apple
  Silicon native. It now uses only tools that come with macOS, and every check
  it makes is as strict as before.
- "Guest agent response" in a VM's status no longer counts the time the Mac
  slept. Before, it showed, for example, "3600.0 s ago" for up to half a
  minute after waking from an hour's sleep.
- A guest tools update no longer goes back to the old version when the Mac
  sleeps while Windows is waiting to confirm it. Setting Windows's clock
  after the wake ended the wait early.
- Windows boot entries and Secure Boot settings now survive a crash, a power
  loss or a Force Stop that runs out of time while the VM runs. BridgeVM
  used to save the VM's UEFI settings only when the VM stopped cleanly, so
  every change made during the run could be lost: a boot entry added by a
  Windows update could go missing, or a Secure Boot revocation could be
  undone. Now a change is saved to the Mac's disk about a second after
  Windows makes it.
- Typing a Windows password with a Korean, Japanese or Chinese input source
  selected on the Mac now works at the sign-in screen after Windows starts and
  on the lock screen: while Windows can only take plain letters there, the VM
  window switches the Mac to a Roman layout, as a Mac password field does, and
  switches back afterwards. Before, the keys became Hangul syllables that
  Windows refused with a beep, or that went through the Windows clipboard.
- Switching the Mac's input source with ⌘Space (for example between Korean and
  English) in a VM window no longer opens the Windows Start menu, and ⌃⌘Space
  now opens the Mac's Emoji & Symbols picker instead of sending Ctrl+Space to
  Windows.
- The right Option key now types the character your Mac keyboard shows in a VM
  window, as AltGr does on a PC, for example € with ⌥E on a German keyboard.
  Before, every Option key combination that did not type a plain ASCII
  character went to Windows as Alt, so those characters could not be typed.
  The left Option key is still Alt.
- The installer no longer replaces BridgeVM while BridgeVM or one of its VMs is
  running. It stops before downloading and asks you to shut down your VMs and
  quit BridgeVM first. Before, the old app kept running on top of the new
  app's files, and `--launch` only brought that old app to the front.
- `curl … | bash` run inside an older BridgeVM source folder no longer picks up
  that folder's installer and fails with misleading advice. If the downloaded
  installer does not match, the message now says so and suggests trying again in
  a few minutes.
- When GitHub can't be reached or rate-limits the newest-release lookup, the
  installer says so in one sentence instead of printing a Python traceback.
- Duplicating a VM stored on another drive no longer writes the full size of
  its virtual disk to the library: the copy keeps the disk's unused space
  empty, as the original has it.
- Moving a VM to another drive no longer writes the full size of its virtual
  disk there, so the move takes less time and space.
- When one of a VM's virtual processors crashes in BridgeVM, the VM now stops
  the way it does after other errors: its firmware settings are saved and its
  disk is flushed to the Mac's drive. Before, the stop crashed too and skipped
  that save. A crash in the middle of handling a device can still end the VM
  without saving its firmware settings.
- When a VM's process crashes, or Force Stop has to end it, BridgeVM now still
  flushes the VM's disk to the Mac's drive. Before, Windows' last saved
  changes could stay in the drive's cache and be lost if the Mac then lost
  power. If that flush fails, BridgeVM says it couldn't finish saving the
  Windows disk.
- When quitting BridgeVM waits for more than one VM to shut down, the
  "still shutting down" question now names the VMs it is still waiting for.
- A VM's folder no longer grows by tens of megabytes each time Windows starts:
  the boot screenshots BridgeVM keeps for diagnostics are now replaced at the
  next start instead of piling up.
- The installers accept an Apple Silicon Mac when they are run from a Rosetta
  shell, such as an Intel Homebrew bash.
- The install guide no longer says Open Anyway is needed only once: each newly
  downloaded DMG version is blocked again on its first launch. The guide now
  also covers updating a DMG install.
- A Windows connection that BridgeVM has to drop, because Windows opened more
  than 256 at once or a closing connection sat idle, now fails at once in the
  Windows app instead of hanging until Windows gives up on its own.
- `bridgevm app install-status`, `install-cancel` and `install` now see a Windows installation
  started in the app window. Before, status and cancel answered `targetUnavailable`, and `install`
  failed as busy and then reported that failure while Windows went on installing. The code
  `targetUnavailable` also prints as "BridgeVM isn’t installing this VM." in text output.
- The library and VM page messages are clearer. Each VM no longer carries an
  "HVF" label (only a VM BridgeVM can’t run names its engine), and the alerts
  for moving, duplicating and deleting VMs no longer mention "registrations" or
  "bundles" and say what to do next.
- Stopping a VM that BridgeVM reconnected to after a relaunch no longer ends
  Windows mid-shutdown when the Mac sleeps during that shutdown. Its 180-second
  grace counted the time the Mac was asleep, so on wake the VM was ended at
  once.
- Quitting BridgeVM while it moves, duplicates or deletes a VM now asks to
  finish first and quits when it is done, as it already did while VM files were
  being prepared. Before, BridgeVM quit at once: a move cut short left the VM
  hidden from the library at the next launch.
- The Duplicate sheet now says that the duplicate starts with a new TPM, so
  on its first start you sign in to Windows with your password (your PIN won't
  work there) and, if BitLocker or device encryption is on, need the recovery
  key. Before, it only said the duplicate gets its own TPM.
- A VM whose disk and firmware settings files were removed outside BridgeVM
  (in Finder, say) can now be deleted. Every try said its library entry could
  not be removed from disk. BridgeVM still keeps the VM's folder when it holds a
  snapshot or any file BridgeVM didn't write, and after a delete that fails the
  library now shows what is still on disk.
- When a Mac port for port forwarding is taken, the notice now says another
  app or another BridgeVM VM may hold it, and to quit that app or shut down that
  VM. Two VMs set to the same Mac port (a duplicate keeps none, but a second VM
  set up the same way does) used to get only "Quit the app using it".
- Installing the display driver no longer pins the shared folder to Quick
  Access in Windows Explorer again after you unpinned it, and no longer leaves
  a `BridgeVM.unlocked-…` folder in `C:\ProgramData`. Before, BridgeVM kept its
  note that it had already pinned the folder in a place the driver install
  moves aside.
- Moving a VM whose files are on a disconnected drive now says "BridgeVM can't
  find this VM's files. Connect the drive that holds them, then try again."
  before it asks for a folder, and Show in Finder says the same. Before, Move
  asked for a folder and then said it could not confirm the move, though
  nothing had moved.
- Messages in the VM window and VM settings now use plain English. They call
  the in-Windows agent Guest Tools, no longer show helper output, byte counts
  or error codes, and say that a new display driver needs Windows to shut down
  and the VM to start again, not a restart inside Windows. The disk setting now
  says it waits until each Windows save reaches your Mac’s disk.
- Windows connections left idle, such as an SSH session or a database client,
  are no longer cut after 5 minutes without Windows being told. BridgeVM now
  keeps an idle connection open for at least 2 hours, as home routers do.
- If BridgeVM quits unexpectedly while it installs Windows, the installation
  now stops too, within a few seconds. Before, the installer VM kept running
  unseen with 4 GB of memory, and trying the installation again started a
  second one next to it.
- If you choose Deny or Cancel when macOS asks for your Mac password at Start,
  which can happen the first time after a BridgeVM update, BridgeVM now says it
  needs permission to use the VM's security key and to choose Always Allow
  next time. Before, it told you to unlock your login keychain, which was
  already unlocked. A locked keychain still asks you to unlock it.
- A Windows VM can start again after its VM process was killed or crashed. The
  VM's TPM helper kept running on its own and held the VM's TPM state, so every
  later start failed until you restarted the Mac. Start now stops that leftover
  helper first; a helper that belongs to a running VM is never touched.
- Importing a RAW Windows disk from another drive now copies only the space
  Windows uses, and no longer asks for room for the disk's full size: a
  256 GiB disk holding 40 GB needs about 40 GB free. Before, the import was
  refused unless the Mac had room for all 256 GiB, and then wrote all of it.
  Exporting or restoring a snapshot on another drive keeps unused space
  free the same way.
- TPM, import and installation messages now use plain words. The TPM card in
  Advanced Controls says "TPM" instead of "vTPM" and no longer shows
  fingerprints, receipt paths or key sizes. The startup checklist says "Windows
  disk" and "Windows boot settings file", and asks you to reinstall BridgeVM
  when an app component is missing instead of naming its path. Import explains
  how to make a recovery code file private in Finder instead of Terminal, the
  installer says "Canceling…" and "Canceled", and the library start screen
  says what went wrong instead of showing an internal code.
- If BridgeVM quit while a finished Windows installation was being saved, Start
  Installation now installs again. Before, every try said BridgeVM couldn't
  recover the interrupted installation, and deleting the VM was the only way
  out.
- A VPN tunnel or call running in Windows over UDP recovers after the Mac
  switches networks. Its traffic kept going to a connection tied to the old
  network, so it stayed dead for as long as Windows kept sending.
- When Windows can't start because BridgeVM couldn't use the VM's key in your
  login keychain, or because a move or installation cleanup hasn't finished,
  the message is now one plain sentence that says what to do. Before, it said
  "review the error below" and showed a raw system error or an internal note.
- More Actions > Refresh on a VM's page now also reads the library again, as
  messages that say "Refresh the library" expect. Before, it only checked
  whether the VM was running.
- Copying a large file or folder in Finder, or a large file arriving in a shared folder, no longer
  fills the Windows disk to zero: Windows now keeps 2 GB free, as the Mac side already does.
  Files copied in Finder also no longer pile up in Windows' Temp folder; only the current and the
  previous copy are kept, not the last four.
- Choosing a Windows installer ISO under **Import an installed disk** in the
  New VM sheet now says "This is a Windows installer ISO, not a disk with
  Windows installed. Install Windows from it instead." Before, only the first
  import screen refused it; the New VM sheet copied the ISO as a disk.
- Command-N now opens New VM in the library window, bringing that window back
  if you closed it. Before, it opened a second library window. The Window menu
  also has a Library item that brings the library back while a VM window is
  open.
- Starting a VM now empties its command file in the VM's folder
  (`metadata/hvf.ctl`). Before, every command BridgeVM sent to Windows in
  earlier runs, including the text and keys you typed, stayed in that file in a
  readable form and grew with each run; clones, moves and backups carried it
  along.
- Moving or duplicating a VM while BridgeVM is still cleaning up its Windows
  installation now says "BridgeVM is still cleaning up an earlier Windows
  installation for this VM. Choose Refresh, then try to move it again."
  instead of asking you to check "the saved installation transaction". The
  command palette names the Advanced Controls page by that name, not "HVF
  Engine".
- `bridgevm app start`, `stop`, `status`, `install`, `readiness` and `list` now
  say in plain sentences what happened and what to do, instead of printing
  internal codes, run tokens, process IDs and engineering notes. A failure code
  the command doesn't know yet still prints a sentence. `--json` output and exit
  codes are unchanged.
- The Delete dialog no longer tells you to shut the VM down first. BridgeVM
  already refuses to delete a running VM and tells you why.
- If BridgeVM can't archive a deleted VM's vTPM key, the warning now says to
  give a new VM a different name, instead of asking you to choose a VM ID that
  BridgeVM never lets you choose.
- When a running VM leaves the library, the page that keeps its controls now
  lists guest agent events as readable lines instead of internal program
  output.
- A Windows microphone that stops getting sound from the Mac in the middle of a
  call, for example after macOS restarts its audio service, now comes back by
  itself within a few seconds. Before, Windows recorded silence until the call
  app reopened the microphone.
- When Windows Setup fails during installation, BridgeVM now says "Windows Setup
  didn't finish. Choose Try Again." instead of showing the path to a log file
  that Try Again deletes. The log's location is still in the installation log.
- When Create VM fails for a reason you can fix, it now says so: the Windows
  ISO can't be read (its drive was ejected), the VM's folder can't be made in
  the chosen location, there isn't enough free space on another drive for the
  ISO copy, or another VM took the same ID at the same time. Before, each of
  these said only "Couldn't create the VM or save it to the library."
- When a Mac port for port forwarding is already in use, the notice now says to
  restart Windows after quitting the other app or choosing another port. The
  forward is set up only when Windows starts, so quitting the other app alone
  never brought it back.
- An import cut off by Force Quit, a crash or a power loss no longer blocks the
  next import of the same name. The half-made folder kept the name, so BridgeVM
  said "That name is already in your library" while the library was empty. The
  new import now gets the next free ID (such as `windows-11-2`), the old folder's
  files are left alone, and the library explains that a folder with no vm.json
  is usually left from a setup that did not finish and can be moved to the Trash.
- When macOS blocks BridgeVM from the local network, Windows can't reach the Mac's DNS
  server (usually the router) and no website opens. BridgeVM now says so in the VM's view and
  where to turn Local Network access back on, and clears the notice once DNS answers again.
- After an import fails, Virtual machines in the sidebar goes back to Get
  Started again and clears the error. Before, the failed import form stayed with
  no way back, and a later import form still showed the old red error.
- Delete, Duplicate and Move work right after Windows shuts down when a setting
  changed while it ran, such as "Start when BridgeVM opens" or the Command key.
  Before, saving that setting at shutdown could leave them saying the VM's
  registration changed until you chose Reload Library from Command-K.
- A Windows app that stops answering while it holds copied text no longer
  freezes BridgeVM's helper in Windows. Reading the clipboard text now gives up
  after 20 seconds and keeps the last text, so the shared clipboard, shared
  folders and window resizing keep working; before, they all stopped until
  Windows restarted.
- "Open Windows links on Mac" and "Print to Mac" can now be turned off (or on)
  while Windows runs: links stop opening and the printer goes at once, and the
  choice is saved when the VM stops.
- A DNS lookup Windows retries over TCP, as it does when an answer is too large for UDP,
  now reaches the Mac's DNS server. Before, the NAT dropped it without a reply and the lookup
  hung until Windows gave up.
- Importing a disk that a running VM is using now says "Shut down the VM that
  uses this disk, then import again." Before, it said only that the Windows
  files could not be imported and to check access and free space.
- The first-run import form now checks the name and files the way Create VM
  does, in plain sentences without file paths. A name too long for the
  library's folder name is refused at once instead of failing later with a
  general import error.
- Choosing a Windows installer ISO as the disk in the first-run import form now
  says "This is a Windows installer ISO. Use Install Windows instead." Before,
  the ISO was copied as the VM's disk and the import ended with "This disk has
  no UEFI boot partition."
- Putting the Mac to sleep while a key press or click was still on its way to
  Windows no longer stops the keyboard and mouse on wake until Windows restarts:
  the time Windows has to confirm input now counts only while the Mac is awake.
- VoiceOver now reads the Windows display in plain English, such as "Waiting for
  Windows to show a picture" or "1280 by 800". Before, it read internal test
  text such as "no-frame" and a click count after each click.
- After you choose Stop, the VM window now shows what Windows is doing while it
  shuts down, with Force Stop and, if Windows is still running after the wait,
  Shut Down Again. Before, only the library showed them, so a full-screen VM
  window gave no sign of the stop and no way out.
- A snapshot or export run from the command line no longer makes the stopped VM
  show as running in the app, and Start no longer "attaches" to it: Start,
  Delete, Duplicate and Move say another BridgeVM task is using the disk. A stop
  can no longer end that task in the middle of a copy.
- The microphone notice now follows what the running VM started with: after
  you allow the microphone in System Settings, it asks you to restart the VM
  (Windows still has none until then), and it no longer says Windows has no
  microphone when the run has one.
- Windows sound no longer goes silent when Windows or an app picks a playback
  rate other than 48 kHz (for example "16 bit, 44100 Hz" in Sound > Advanced).
  The VM now offers only the 48 kHz format the Mac side plays.
- After restoring a snapshot taken before a disk grow, the disk size setting no
  longer says "Expanded the disk to N GiB" about the disk that was replaced.
- If the drive with a running VM's disk is unplugged or ejected, the app now says
  so and shows Needs attention, with what to do, instead of staying silent while
  Windows gets disk errors.
- Download Drivers in the Create window now stops when you close the window,
  instead of downloading on for up to 30 minutes, and a download cut short by
  quitting is removed the next time you download. The download follows the
  Mac's proxy settings, shows its percent, and a failure now says whether the
  download couldn't be reached or didn't complete, instead of showing a curl
  error number.
- Choosing "Shut down Windows" when you close a VM window now keeps the window
  open while Windows shuts down, so you can still save work if an app asks, and
  the window then says Windows has shut down. A remembered "Shut down Windows"
  no longer stops you closing the window of a VM that is still starting or was
  started elsewhere; you are asked instead. Closing the window of a paused or
  already stopping VM now just closes it.
- A Windows driver touching a device from the very top of the address space can
  no longer crash the VM: the instruction pointer now wraps around as it does on
  real hardware.
- When Windows is still running after a Stop's waiting time (for example an app
  held the shutdown and you chose Cancel in Windows), the VM now offers Shut Down
  Again, which asks Windows once more, instead of only Force Stop.
- Stop now shuts Windows down after you signed out of Windows. Signing out ends
  Guest Tools, so Stop kept saying "Windows is closing apps" until Force Stop;
  it now also presses the VM's power button, and so does Shut Down Again.
- **Retina resolution** and **Start when BridgeVM opens** can now be changed
  while Windows runs, like the Command key setting. Retina applies to the window
  at once; both are saved when the VM stops. They were locked until shutdown.
- When Windows stops by itself because something failed (the VM process
  crashed or was ended, or the disk was still in use), the app says so and shows
  Needs attention, instead of "Windows has shut down."
- While a snapshot is being made, restored or deleted, Delete, Duplicate and Move
  say so, instead of "The VM is running" about a stopped VM. A disk being
  expanded or a security chip change says so too.
- Settings no longer offers up to 32 GiB of memory on any Mac: like Create, it
  stops 4 GiB short of the Mac's memory; a VM saved with more keeps it. **Keep
  Mac awake** and **When the VM window closes** now say they apply to all VMs.
- When keyboard and mouse stop because Windows didn't confirm input in time, the
  VM window now says so and how to get them back. Keys only beeped and clicks
  did nothing.
- After BridgeVM quits unexpectedly while Windows runs, reopening it shows that
  VM as running while Windows shuts down, instead of Stopped, and Start no longer
  launches a second run against the disk it still holds.
- Snapshots: restoring or deleting a snapshot that was deleted elsewhere since
  the list was shown now says so, instead of asking you to check the snapshots
  folder; a snapshot missing its disk or UEFI file now reads as damaged instead
  of offering a retry; and a Quit that waits for a snapshot no longer gets
  cancelled when only the snapshot's name could not be saved.
- A Command key, Retina or "Start when BridgeVM opens" choice made while Windows
  runs that can't be saved when it stops is now shown on the VM's dashboard, and
  a choice made later no longer gets overwritten by it at the next stop.
- The library dashboard now says when a run needs attention: a Windows disk
  BridgeVM couldn't finish saving at shutdown, or lost contact with Windows,
  used to show only in Advanced (the VM read "Stopped" or "Running"), and a
  failed stop read "Booting Windows". Open Display also stays available while
  Windows shuts down, since that window is where an app asking to save shows.
- Pausing Windows now lets go of the Mac microphone (the orange indicator turns
  off) instead of keeping it open for the whole pause; recording continues on
  resume.
- Shared folders: the "skipped because the per-file limit is …" notice now
  names the limit that applied (64 MiB until Guest Tools are updated, not
  always 16 GiB), gives advice that fits a Windows file, and goes away once the
  file syncs after the update.
- Starting a VM with **Use microphone** on now lets macOS ask for microphone
  access first if it has not asked yet (a reset permission, a re-signed build,
  another Mac). Before, Windows silently started without a microphone.
- "Start when BridgeVM opens" no longer skips a VM that is not ready (for
  example its disk is on a drive that is not connected) without a word: it
  starts it as the Start button does, which says why it could not.
- Settings now saves a shared folder whose Mac folder doesn't exist yet, such as
  a new VM's default folder before its first start or a folder on an unplugged
  drive. Turning on "Share a folder" no longer warns before you choose a folder,
  and a VM name typed in Settings is no longer lost if the sheet closes without Done.
- Shared folders: after you changed only the Windows folder of a share (the Mac
  folder stayed the same), the first sync could take same-named files in the new
  Windows folder for edits and copy them over the Mac's files. The saved sync
  state now belongs to both folders, so a new Windows folder starts fresh.
- A Windows driver folder you have opened in Finder no longer fails at Start
  Installation with "can't be used": Finder's `.DS_Store` file is not a driver
  file and is left out.
- When the Mac's audio output or microphone doesn't start for a VM, the VM's
  dashboard now says so in one sentence; before, Windows just had no sound or
  recorded silence with no explanation.
- Typing into a VM window that just opened, for example at the Windows sign-in
  screen, now reaches Windows. Before, keys went nowhere until you clicked
  inside the window.
- Copying more than about 24 MB of text in Windows stalled clipboard sharing,
  shared folders and input for the rest of the session. The copy is now
  refused like any text over 8 MB, and the rest keeps working.
- Create VM with a Windows ISO on another drive no longer stops copying it
  after 30 seconds and starts the copy again from the beginning.
- Importing a VM with its vTPM: a recovery code file other accounts can read, a
  mistyped code or a package for another vTPM now stops the import at once with
  a sentence that names the problem. It used to copy the whole disk first and
  then blame disk access or free space.
- `bridgevm app create-windows --resolution` was saved but never used: the VM
  started at 1280x800. It now sets the VM's startup resolution, and the default
  is the documented 1440x900.
- Installing Windows now keeps the Mac awake, as a running VM does (the "Keep
  Mac awake" setting). An unattended install used to stop when the Mac went to
  sleep, and looked stuck when you came back.
- Shared folders: while a file in the Mac folder kept changing (a log being
  written, a long Finder copy), files saved in the Windows folder never reached
  the Mac. A Windows listing now goes between the Mac's changes at least every
  12 seconds.
- Create VM (and `bridgevm app create-windows`) now looks inside the Windows
  ISO first. An x64 ISO, or a file that isn't a disc image, is refused there
  with a sentence to choose the Windows 11 for Arm ISO from Microsoft. It used
  to be copied into a new VM, and only Start Installation said to delete it.
- Installing Windows on a Mac whose disk fills now stops at once and says the
  disk is full. It sat on "Installing Windows" for up to 25 minutes, then
  failed with a general sentence.
- A duplicated Windows VM attached the Guest Tools disk again at its first start,
  and while its agent was still starting it could say Guest Tools were missing.
  The copy now keeps the record that Windows already has the guest agent.
- Print to Mac and Windows links: a "couldn't create the printer" or "couldn't
  set up links" notice no longer stays until you quit BridgeVM. It goes when
  Windows creates the printer or the VM starts again, and the printer notice
  now includes Windows' reason (for example a stopped Print Spooler) instead of
  always blaming Microsoft Print to PDF.
- Files and folders copied in Windows and pasted in Finder now carry the macOS
  quarantine mark, as files from the shared folder already did, so Gatekeeper
  checks a disk image, archive or app before it first opens. They are readable
  only by you, like shared-folder files. A copy that cannot be marked stays in
  Windows instead of reaching the Mac clipboard.
- Importing a Windows disk smaller than 64 GiB enlarged the disk to 64 GiB, but
  Windows' C: drive never grew into the added space. The next Windows start now
  extends C:, also for VMs imported with an earlier version.
- Clipboard: copying more than 8 MB of text in Windows now shows the "too large"
  notice. It was cleared again by the same poll, so the Mac silently kept its
  old clipboard.
- The VM dashboard said "Graphics mode unknown" for every Windows that BridgeVM
  itself had started. It now shows the running session's display mode.
- Canceling a Windows install, or quitting BridgeVM, while it prepares the setup
  files now stops the file copy too. It kept running and could leave a large
  scratch disk attached until the Mac restarted.
- Shared folder: a Mac file Windows couldn't take (open in a Windows app, or
  Windows out of space) is now copied again on its own a few seconds later, then
  less often, until it gets through. It stayed out of sync both ways until the
  Mac file changed, and Windows edits to it never reached the Mac.
- A failed Guest Tools update now says to quit and reopen BridgeVM to try
  again. "Restart BridgeVM" read like the Restart button beside it, which
  restarts Windows and does not retry the update.
- `bridgevm app install-status` now reports a finished install as done. Once
  Windows had installed, it failed with "unsupportedTarget".
- When Windows could not register BridgeVM as a browser or watch for links,
  "Open Windows links on Mac" stayed on and links silently never reached the
  Mac. The VM window now says so and suggests restarting Windows.
- Keyboard: on German, Swiss, Nordic and other Mac layouts that type @, [ ], { },
  | or ~ with Option, those characters now reach Windows. They were sent as
  Alt+L, Alt+5 and so on, so an email address could only be pasted.
- `bridgevm app create-windows` without `--memory-mib` now gets the memory the
  app recommends for this Mac (4 GiB on an 8 GiB Mac). It always sent 6 GiB.
- Installing from an x64 Windows ISO (not Windows for Arm) now stops as soon as
  the ISO is opened, with a sentence that says so and to create a new VM with
  the Arm64 ISO. It used to copy for minutes, then say only that the setup
  files couldn't be prepared, and Try Again repeated the same wait.
- Restoring a snapshot now gives back the space of the disk it replaces. The
  old disk stayed on the Mac, so a restored VM kept using about twice its disk
  space, even with every snapshot deleted.
- An interrupted snapshot create or export (for example, its process was
  killed) left a hidden, half-made copy of the VM's disk and vars in the
  snapshot folder, plus an empty folder for an app snapshot. The snapshot list
  never showed them and nothing removed them. On APFS each one held on to the
  disk's old blocks as the VM changed; on other volumes each was a full copy.
  The next create or export into the same folder now removes them, and keeps
  anything it does not recognise.
- Moving a VM's bundle into a folder that already holds another VM's bundle, or
  into the folder it is already in, now says so before anything starts, instead
  of "BridgeVM could not confirm the move".
- Display settings: the resolution menu's first entry is now "Automatic", not
  "Automatic (1280x800)", and its help says Automatic keeps the resolution
  Windows last started with. Going back to it after choosing 1920x1080 kept
  1920x1080.
- Canceling a snapshot export now removes the partial copy. It stayed in a
  hidden folder next to the destination, up to the size of the whole disk.
- After 256 starts or stops from the CLI in one app session, every further
  one was refused until the app was reopened.
- Memory and CPU limits now agree across the app. Importing a VM offered up to
  64 GiB and 16 CPUs, and Create offered every core but one, but Settings
  accepted only 32 GiB and 10 CPUs, so changing such a VM's resources later was
  refused. Import now offers Create's choices, and Settings accepts up to every
  core but one.
- A Stop could end as "not confirmed", needing Force Stop, when the app and
  the runner disagreed on a harmless detail of a status message. Both sides
  now ignore fields they do not know.
- Port forwarding: when another app already uses a forward's Mac port, the VM
  now says so ("Mac port 8080 is already in use, so it doesn't reach Windows
  port 80 …") instead of running without that forward in silence. Two rules for
  the same Mac port are refused when you enter them.
- A never-started VM in a folder that reports itself group- or
  world-writable, as exFAT and some shared folders do, can be deleted. The
  check refused it without protecting anything.
- Quitting BridgeVM after a VM's runner stopped unexpectedly no longer waits
  about two minutes behind "Shut down Windows and quit BridgeVM?", "Windows is
  still shutting down." and a Force Stop button that did nothing.
- Display driver install: the result now reads as plain sentences ("Installed
  the display driver.", "Windows didn't answer, so try again when Windows is
  idle.") instead of device status tokens and protocol names such as
  "status=OK" or "BVDRIVER result (exit -1)".
- The guest agent's input capability line is accepted when it carries extra
  keywords from a newer agent.
- Settings: the Command key choice (Mac shortcuts or Windows key) can now be
  changed while Windows runs. It applies at once and is saved when the VM
  stops; it was locked until you shut Windows down, though it only changes how
  BridgeVM maps keys.
- After an unclean stop, the shared folder keeps the Windows version of a file
  beside the Mac one as "(Windows copy)". If the VM stopped again before the
  Mac version was sent back, the next start made a second, identical
  "(Windows copy 2)"; now it keeps one copy and sends the Mac version again
  (#675).
- `create-windows` on an 8 GiB Mac now gives the VM 4 GiB by default, as the
  app's Create sheet does, instead of 6 GiB that left macOS 2 GiB.
- Expanding the disk of an imported VM whose C: drive is followed by another
  partition (usually Windows Recovery) now says that partition keeps C: from
  growing, instead of claiming C: already uses all available space.
- A VM with a Korean name finds its vTPM key even when its ID reaches the
  keychain in the other Unicode form (composed or decomposed, for example
  after the library was copied). Before, the VM refused to start with a
  missing-key error (#689).
- Creating a VM with your own driver folder now says what is wrong with it
  (for example a manifest inside the folder, or a file that isn't a BridgeVM
  driver manifest) before the ISO is copied. It said only "Couldn't create the
  VM", or created the VM and then failed at setup, blaming the ISO.
- Ctrl-C or SIGTERM during `bridgevm app snapshot-create`, `snapshot-restore`
  or `snapshot-export` left the snapshot helper running, so a restore could
  still change the VM after the command had ended. The command now stops the
  helper, waits for it, reports `cancelled` and exits 130 (143 for SIGTERM).
- The library now shows "Moving…", "Duplicating…" or "Deleting…" on a VM while
  that runs, and its Start button waits. A large copy read "Stopped" for
  minutes, and Start was refused only when pressed.
- Importing a VM: the file chooser now opens other VM apps' bundles, so you can
  pick the disk and UEFI variables file inside one. It showed such a bundle as
  a single file that could not be opened.
- Moving a VM's bundle to a folder BridgeVM can't write to no longer makes the
  VM disappear from the library. Nothing had moved, but a leftover "move in
  progress" record hid the VM, and nothing in the app could bring it back.
- Long typed or pasted text in a Windows app built on a RichEdit 5 control
  (for example a WinForms RichTextBox) went in one character at a time,
  about 5 ms each, and from roughly 2,000 characters failed partway with an
  input error. It now goes in as one undoable edit, as in Notepad: 5,000
  mixed characters in under half a second (#665). Needs the updated guest
  agent.
- Duplicate: a copy no longer inherits "Start when BridgeVM opens" (both VMs
  booted at every launch), and a failed duplicate says what is missing or that
  the Mac needs free space, instead of pointing at a destination bundle that had
  already been removed.
- Create VM now says what it still needs when Create is greyed out: the
  Windows ISO, then drivers (Download Drivers, or your folder and manifest),
  then a name. Before, it said nothing until the drivers were chosen.

### Removed

- The legacy Rust CLI commands (`bridgevm --store …`, `--socket`, the daemon,
  disk, snapshot-store and QEMU/VZ commands) and their crates. `bridgevm app …`
  is the CLI for the app's library; `bridgevm hvf` keeps three Graphics Lab
  report tools.

## [0.1.0] - 2026-11-23

Version numbers restart at 0.1.0. This release is built from the same source as
the withdrawn `v1.1.1` tag (`3b01ef93`); its changes are the ones listed under
1.1.1, 1.1.0 and 1.0.0 below. The preview tags `v1.0.0`, `v1.1.0` and `v1.1.1`
and their GitHub releases were withdrawn. An installed 1.1.1 app is replaced by
running the installer again; VMs and settings are unaffected.

## 1.1.1 (withdrawn tag, now 0.1.0) - 2026-11-21

Fixes and interface polish for the 1.1.0 General Preview; the product state
and the release contract are unchanged.

### Fixed

- `bridgevm app install` and `start` find a VM that `bridgevm app create-windows`
  created while the app was already open, instead of answering
  `targetUnavailable` until the app is reopened (#684).
- Windows no longer shows a warning "Red Hat VirtIO SCSI controller" in Device
  Manager: the unused installer slot is left out when no ISO is attached (#685).
- A Mac file put into the shared folder while Windows still ran an older guest
  agent is no longer copied back over itself at the next start (new date,
  quarantine mark): an identical Windows copy is recognised and left alone (#651).

### Changed

- The remaining English labels in the 가상 머신 menu (Windows 창 목록…) and the
  고급 view are in Korean; the developer diagnostics say what they are for.
- Memory and disk sizes say GiB everywhere, as the create sheet already did.
- The snapshot name field looks like a field, and 고급 has one entry point (the
  action grid) instead of three.

## 1.1.0 (withdrawn tag) - 2026-11-20

First General Preview release, replacing the superseded 1.0.0. The product is
still an **Engineering Preview**: Windows 11 Arm on BridgeVM's own
Hypervisor.framework VMM, 3D-off, in an ad-hoc-signed app without Developer ID
or notarization (`docs/install.md` has the first-open step). ISO installation
needs your own Windows 11 Arm ISO; the app downloads the signed ARM64
storage/serial/network drivers from the official virtio-win source on your
click, or you choose your own payload. BridgeVM has only been run on M4 and M5 Macs; M1, M2 and M3
are untested. The 1.0.0 claim that every release-blocking criterion was proven
no longer stands: 2 of 5 release scenarios are met, and A9 (in-app install on
a clean Mac) and A19 (disk safety) are open. See `STATUS.md`.

### Added

- **Install from an ISO alone:** "드라이버 자동 준비" in the create sheet, or
  `bridgevm app create-windows --fetch-drivers`, downloads the pinned
  Microsoft-signed Red Hat virtio-win drivers (about 95 MB) once, checks their
  SHA-256 and seals them in the VM; your own payload still works.
- **Import:** QCOW2 and Hyper-V VHDX disks are converted to sparse RAW,
  the UEFI vars file is optional, and an imported Windows that has the virtio
  serial driver but no guest tools is offered a guest tools installer.
- **Display:** One-click install of the Microsoft-signed virtio-win display
  driver; after a VM restart Windows follows the window and shows its pointer
  as the Mac cursor. Per-VM resolution (1280x800 default, up to 2560x1600), an
  experimental Retina option (off by default); the window reopens where it was.
- **Input:** Command acts as Ctrl (or, per VM, as the Windows key) and Option
  as Alt; held keys, modifier-clicks and F13 as Print Screen reach Windows.
- **Korean input:** Ctrl shortcuts work with the Korean input source, a syllable
  is committed before a shortcut or click, and candidates follow the caret.
- **Audio:** An opt-in per-VM microphone that uses the Mac's default input.
- **Clipboard:** Images, rich text, and files or folders (up to 4096 entries
  and 16 GiB) copy both ways between Finder and Explorer.
- **Shared folder:** New VMs share `~/BridgeVM 공유/<VM name>` as
  `C:\bridgevm-share` by default; existing VMs are unchanged. Files dropped on
  the VM window or opened with BridgeVM from Finder are copied into Windows.
- **Snapshots:** Several snapshots per stopped VM, to name, restore or delete.
- **Network:** Per-VM inbound TCP port forwards, on the Mac's 127.0.0.1 only.
- **Storage:** Grow a stopped VM's disk; deleting in Windows frees Mac space.
- **App:** A per-VM Settings sheet, a 가상 머신 menu (Pause/Resume, Restart,
  Windows apps), printing to Mac printers (on by default), opt-in Windows links
  in the Mac browser, Mac battery in Windows, stay-awake and opt-in auto-start.
- **Guest tools:** Updated at VM start; a crashed agent is back within a minute.
- **CLI:** `bridgevm app` lists, installs, starts, stops and snapshots VMs.

### Changed

- **Storage/flush:** Flushes are ordered and durable within about a second, so
  a Mac power loss can drop the last second of writes but never leaves the disk
  inconsistent; per-VM "안전한 쓰기" makes every flush wait for a full sync.
- **Stop and quit:** Stop, Quit and an app crash shut Windows down, by the ACPI
  power button if no agent runs; closing the last window no longer quits.
- **Boot and clock:** Boots skip a 5-second firmware countdown; Windows takes
  the Mac's time and time zone at every boot and its time after the Mac sleeps.
- **Network:** Guest DNS follows the Mac's resolver after a network change.
- **Shared folder:** Large Mac files reach Windows about six times faster, files
  keep their dates, and sync handles 16 GiB files and 262,144-entry shares.
- **Messages:** Start, install, import and snapshot failures read as one plain
  Korean sentence; a missing shared folder only turns sharing off for a start.
- **Dashboard:** Actions stay readable at any window width, the status shows
  the VM as observed, and the VM window shows startup progress or the failure
  instead of staying black.
- **First run:** The empty library shows one set of create and import choices
  in plain words; the sidebar no longer shows a fixed engine list.
- **Security:** The installer checks a General Preview release contract,
  checksum, archive and signature, rolls back on failure and refuses v1.0.0;
  new Windows installs let only administrators change `C:\BridgeVM`.

### Fixed

- **Audio:** Every other 10 ms of Windows playback reached the Mac as silence,
  and output did not follow the Mac's default device.
- **Network:** Large downloads stalled or timed out in the built-in NAT, and the
  last bytes of an upload could be lost.
- **Storage:** A full Mac disk failed Windows' writes; the VM now pauses so you
  can free space and resume, and the app warns if writes were not made safe.
- **Shared folder:** Windows edits were overwritten after a guest restart, just
  before a shutdown or in folders over the listing limit; a Force Stop or crash
  could leave uploads as zeros or fetch an empty Windows copy over the Mac's; a
  junction deleted Mac files; Korean names split; 260+ character paths failed.
- **Shared folder:** A Windows edit saved within about 20 seconds of a sync, or
  one whose copy to the Mac failed, was overwritten by the Mac's older copy
  after a Force Stop, a crash or a Windows restart; it is now kept beside the
  Mac's file as "(Windows copy)" (#643, #648).
- **Clipboard:** The "클립보드 공유" switch is saved per VM, so dashboard and
  command-line starts no longer turn sync back on; change it while stopped.
- **Clipboard:** Some Mac copies, including any text over 8 KiB, were lost or
  reverted, and legacy paste text could reach the Mac pasteboard; a copy made
  just before Ctrl+V or Shift+Insert could paste the previous text.
- **Input:** Input stopped after a Windows restart, an agent restart or update,
  or at the lock screen, and trackpads scrolled far too fast; a left click
  could open a context menu; input could stay off when the guest agent
  answered before the app saw it start.
- **Korean input:** Long text committed into Windows 11 Notepad repeated or
  lost characters; compatible editors now receive it in one piece.
- **Display:** A VM started without its window came back from a Windows
  restart at the boot resolution instead of the saved one.
- **Lifecycle:** Windows was powered off without a shutdown after 50 million
  hypervisor exits on one vCPU (about a day idle or 4-8 hours busy, estimated
  from exit rates), and a quote in a disk path crashed the app at Start; on
  M5 Macs some boots stopped in the firmware before Windows started.
- **vTPM:** A failed TPM reset could destroy the VM's TPM state, and a deleted
  VM's TPM key could be picked up by a new VM with the same name.
- **Security:** Guest-controlled values could crash device models, exhaust host
  memory or reach paths outside the shared folder.
- **Graphics Lab only:** Legacy TGSI shaders now infer integer buffer sampler
  types, restoring classic Notepad captions in the tested scene (B6 open).

### Removed

- **3D acceleration** left General Preview and the v1 scope on 2026-09-16: VMs
  start 3D-off, the app never injects a test-signed driver or enables
  TESTSIGNING, and Vulkan and D3D11 stay in the separate Graphics Lab.
- The "Guest windows" button over Windows' close button (now in the menu).

### Known issues

- In-app install and import are unproven on a clean Mac, the window may be
  choppy and sound may stutter (A9), so keep your ISO or source disk handy.
- Windows keeps the resolution set before start until you install the display
  driver from the VM window and restart (S2), so pick it in Settings first.
- Disk safety is open (A19): interrupted operations are only partly tested,
  power loss during a snapshot not at all, and VMs relocated by older builds
  before identity migration are refused; snapshot on mains power, keep backups.
- Titles, tabs and menus can be blank on the Graphics Lab 3D path (B6).
- After a Force Stop, a crash or a Windows restart within about 20 seconds of a
  shared file's last sync, a differing Windows copy arrives beside the Mac's as
  "(Windows copy)", even when it is only damage from the stop; keep the one you
  want. A second stop during that recovery can add a "(Windows copy 2)" (#675).
- Long text into editors other than Windows 11 Notepad and compatible controls
  can still repeat or lose characters (#665); paste through the clipboard.
- Files added to the share while an older guest agent updates come back once,
  unchanged but with a new date and quarantine flag (#651); wait a minute first.

## 1.0.0 (withdrawn tag) - 2026-08-20

Every release-blocking criterion in `capabilities/windows-hvf.json` is proven
by live evidence, including the final Windows closure gate
(driver-loadable image, host-driven resolution adoption, and the shipped
window-Coherence verbs answered live; receipt
`fefad903a56fa2f1c63e6067079208928d1dae1f415ff966611629ea37727a97`).

### Added

- A Mac-native Windows 11 Arm engine built directly on
  Hypervisor.framework, alongside the existing Apple Virtualization.framework
  and QEMU compatibility engines.
- Windows HVF support for persistent storage, display and input, networking,
  audio, guest integration, TPM/Secure Boot workflows, snapshots, and
  experimental 3D.
- An experimental Vulkan path and an experimental D3D11-compatible subset
  through virtio-gpu.
- Ad-hoc-signed `.dmg` and curl-installable `.tar.gz` packaging, with a
  documented macOS installation flow for builds distributed without Developer
  ID or notarization.
- A machine-readable Windows HVF capability registry backed by deterministic
  checks and dated live-gate evidence.

### Changed

- Defined the guest platform as a QEMU `virt`-compatible contract with
  documented deviations.
- Separated deterministic hosted checks from serialized, sealed-input live
  gates that require real Apple-silicon hardware or private Windows media.

### Security

- Guest-visible random values use the host CSPRNG and fail closed when entropy
  is unavailable.
- Release builds reject repository and `PATH` overrides for bundled helper
  binaries.
