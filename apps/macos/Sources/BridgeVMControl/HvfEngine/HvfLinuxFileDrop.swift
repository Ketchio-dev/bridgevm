import BridgeVMRuntimeIO
import Foundation

/// Files dropped on a Linux VM's window. They go as one tar file through qemu-guest-agent (the probe's
/// qemu_guest_agent.rs): three `BVQGA` lines, which it runs in order, make a private folder, put the tar file there
/// and unpack it as the user at the screen. Without the first two, the last one unpacks nothing.
enum HvfLinuxFileDrop {
    static let noAgent = "Linux’s guest agent isn’t answering. If Linux has started, install qemu-guest-agent there, then try again."
    static let unconfirmed = "Linux didn’t confirm the copy. Check for the files in Linux before you try again."
    static let tooLarge = "BridgeVM can copy up to 4 GB to Linux at a time. Drop fewer files, or use the network."
    /// The agent's own limit for one file (qemu_guest_copy.rs) is 4 GiB, tar's headers included.
    static let maxBytes: Int64 = 4_000_000_000

    static func pack(_ folder: URL, to tar: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["--format", "gnutar", "--no-xattrs", "--no-mac-metadata", "-cf", tar.path, "-C", folder.path, "."]
        process.environment = ["LC_ALL": "en_US.UTF-8"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    static func lines(id: String, tar: URL) throws -> [String] {
        let size = try FileManager.default.attributesOfItem(atPath: tar.path)[.size] as? Int64 ?? 0
        let stage = "/var/tmp/bridgevm-drop.\(id)"
        func b64(_ text: String) -> String { Data(text.utf8).base64EncodedString() }
        return ["BVQGA exec \(id)-folder 3600 " + b64("umask 077; mkdir \(stage)"),
                "BVQGA put \(id)-files 3600 \(b64(tar.path)) \(b64(stage + "/files.tar"))",
                "BVQGA exec \(id) 7200 " + b64("stage=\(stage) size=\(size) shared=\(shared(id))\n" + unpack)]
    }

    /// Where a drop goes when Linux won't let the agent write in the user's home folder.
    private static func shared(_ id: String) -> String { "/var/tmp/bridgevm/\(id.prefix(8))" }

    /// How the unpacking ended: `drop=<n>` in the output of command `BVQGA <id>`, or `BVQGA failed <id>: <reason>`.
    static func ended(_ event: BvAgentEvent) -> (id: String, exit: Int?)? {
        switch event {
        case let .commandOutput(label, body) where label.hasPrefix("BVQGA "):
            let result = body.split(separator: "\n").last { $0.hasPrefix("drop=") }
            return (String(label.dropFirst(6)), result.flatMap { Int($0.dropFirst(5)) })
        case let .unknown(line) where line.hasPrefix("BVQGA failed "):
            let words = line.split(separator: " ")
            return words.count > 2 ? (String(words[2].dropLast()), nil) : nil
        default:
            return nil
        }
    }

    static func result(_ id: String, exit: Int?, amount: String) -> HvfFileDropQueue.Notice {
        switch exit {
        case 0: return .init(text: "Copied to the Linux desktop (\(amount)).", failed: false)
        case 10: return .init(text: "Copied to your home folder in Linux (\(amount)).", failed: false)
        case 11, 12:
            let path = shared(id)
            let access = exit == 12 ? " Only root can open it: use sudo." : ""
            // Keep the destination visible until the user closes the notice.
            return .init(text: "Copied to \(path) in Linux (\(amount)).\(access)", failed: true, linuxPaths: [path])
        case 3: return .init(text: "Some files may have been copied. Check the Linux desktop and your home folder, then copy only the missing files.", failed: true)
        case 4: return .init(text: "Linux needs the tar package to receive files. Install it, then try again.", failed: true)
        case nil: return .init(text: unconfirmed, failed: true)
        default: return .init(text: "Linux couldn’t save all the files. Check its free disk space, then try again.", failed: true)
        }
    }

    /// Runs as root. It finds the user and folder as vmctl.py's put-file does, and writes there as that user. Items
    /// are unpacked beside their final place, then moved to names that are free.
    private static let unpack = #"""
    trap 'echo "drop=$?"; rm -rf "$stage"' EXIT
    [ -f "$stage/files.tar" ] && [ "$(wc -c < "$stage/files.tar")" -eq "$size" ] || exit 2
    command -v tar >/dev/null || exit 4
    umask 022
    unpack='cd "$1" || exit 1
    new=$(mktemp -d ./.bridgevm-XXXXXXXXXX) || exit 1
    trap "rm -rf $new" EXIT
    mkdir "$new/items" || exit 1
    tar --no-same-owner --no-same-permissions -C "$new/items" -xf - || exit 1
    for item in "$new/items"/* "$new/items"/.[!.]* "$new/items"/..?*; do
      [ -e "$item" ] || continue
      name=${item##*/} stem=${item##*/} end= n=1
      [ -d "$item" ] || case $name in ?*.*) stem=${name%.*} end=.${name##*.} ;; esac
      while [ -e "./$name" ] || [ -L "./$name" ]; do
        n=$((n + 1)); [ $n -lt 1000 ] || exit 3
        # Keep numbered names within 255 bytes. Trim whole UTF-8 characters only.
        LC_ALL=C
        suffix=" ($n)"
        if [ $((${#end} + ${#suffix})) -ge 255 ]; then stem=$stem$end; end=; fi
        limit=$((255 - ${#end} - ${#suffix}))
        if [ ${#stem} -gt $limit ]; then
          cont=$(printf "\200-\277")
          while :; do
            last=${stem#"${stem%?}"}
            stem=${stem%?}
            case $last in [$cont]) continue ;; esac
            [ ${#stem} -le $limit ] && break
          done
        fi
        name="$stem$suffix$end"
      done
      # Move into the parent, not a path that may now be someone else’s folder.
      # Rename numbered items outside the unpacked list to avoid a sibling collision.
      if [ "$name" != "${item##*/}" ]; then
        mv "$item" "$new/$name" || exit 3
        item=$new/$name
      fi
      mv -n "$item" . && [ ! -e "$item" ] || exit 3
    done'
    user=
    for id in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
      show() { loginctl show-session "$id" -p "$1" 2>/dev/null | cut -d= -f2-; }
      [ "$(show Active) $(show Remote) $(show Class)" = "yes no user" ] || continue
      user=$(show Name)
      case $(show Type) in wayland|x11|mir) break ;; esac
    done
    [ -n "$user" ] || user=$(who 2>/dev/null | awk '$2 ~ /^(tty|:)/ {print $1; exit}')
    home=$(getent passwd "$user" 2>/dev/null | cut -d: -f6)
    if [ -n "$user" ] && [ -d "$home" ]; then
      as_user() { runuser -u "$user" -- env HOME="$home" "$@"; }
      desktop=$(as_user xdg-user-dir DESKTOP 2>/dev/null)
      [ -d "$desktop" ] || desktop=$home/Desktop
      for folder in "$desktop" "$home"; do
        as_user sh -c "$unpack" sh "$folder" < "$stage/files.tar" >/dev/null 2>&1
        case $? in 0) [ "$folder" -ef "$home" ] && exit 10; exit 0 ;; 3) exit 3 ;; esac
      done
    fi
    folder=${shared%/*}
    mkdir "$folder" 2>/dev/null
    # Any user can make this folder first: only root's own is used.
    [ ! -L "$folder" ] && [ -O "$folder" ] && [ ! -e "$shared" ] || exit 1
    # Only the user gets to open the files, or only root if there is none. They change owner while still in root's
    # private folder, where that user can't swap one for a link.
    umask 077
    copy=$stage/${shared##*/}
    mkdir "$copy" && tar --no-same-owner --no-same-permissions -C "$copy" -xf "$stage/files.tar" >/dev/null 2>&1 || exit 1
    code=12
    [ -z "$user" ] || ! chown -hR "$user:" "$copy" 2>/dev/null || code=11
    mv -n "$copy" "$folder" && [ ! -e "$copy" ] && exit $code
    exit 1
    """#
}

extension HvfEngineSession {
    func sendLinuxDrop(_ id: String, tar: URL) -> Bool {
        do {
            for line in try HvfLinuxFileDrop.lines(id: id, tar: tar) {
                try HvfControlFileAppend.appendLine(line, to: config.ctlFilePath)
            }
            return true
        } catch {
            return false
        }
    }
}
