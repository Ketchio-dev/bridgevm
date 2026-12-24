import CoreGraphics
import Foundation

/// One `WIN <hwnd> <pid> <x> <y> <w> <h> <b64 title> [key=value ...]` row of WINLIST. Rows come in
/// z-order, front first; bounds are the visible frame in physical guest pixels, as WINBOUNDS takes
/// them (`outer=` adds the window rect around it). Trailing tokens are optional, and unknown ones are ignored.
public struct GuestWindowRecord: Equatable, Identifiable {
  public let id: String
  public let processID: UInt32
  public let x: Int
  public let y: Int
  public let width: Int
  public let height: Int
  public let title: String
  /// `min=1`: the window is minimized (its bounds are Windows' minimized placeholder).
  public let isMinimized: Bool
  /// `fg=1`: the window is Windows' foreground window.
  public let isForeground: Bool
  /// `exe=<b64>`: the process image's file name, such as `notepad.exe`.
  public let exe: String?
  /// `own=<hwnd>`: the listed app window this one belongs to: it is owned (a dialog, a message box) or a popup.
  public let owner: String?
  /// `pop=1`: a popup of `owner` without a caption bar (a menu, a drop-down list), or without `owner` an open shell
  /// flyout (Start, Search, Quick Settings), listed first; its title may be its class name.
  public let isPopup: Bool
  /// `bar=1`: the Windows taskbar, listed while Windows shows it (a `pop=1` row without `owner`).
  public let isTaskbar: Bool
  /// `outer=<x>,<y>,<w>,<h>`: the window rect around the visible frame, Windows' invisible resize border included,
  /// in the same pixels; only sent when it differs, and nil when it does not contain the visible frame.
  public let outer: CGRect?
  /// `resize=1`: an app window Windows lets the user resize (a sizing border), neither minimized nor maximized: the
  /// Mac may resize it too.
  public let isResizable: Bool
  /// `d2=<x>,<y>,<w>,<h>`, on the first row: where Windows' second display is on its desktop, in the same pixels.
  public let secondDisplay: CGRect?

  public init?(protocolLine: String) {
    let parts = protocolLine.split(separator: " ").map(String.init)
    guard parts.count >= 8, parts[0] == "WIN",
      let id = HvfGuestWindowValidation.handle(parts[1]),
      let pid = UInt32(parts[2]), pid > 0,
      let x = Int(parts[3]), let y = Int(parts[4]),
      let width = Int(parts[5]), let height = Int(parts[6]),
      HvfGuestWindowValidation.bounds(x: x, y: y, width: width, height: height),
      let title = Self.text(parts[7]), !title.isEmpty
    else { return nil }
    var isMinimized = false, isForeground = false, isPopup = false, isTaskbar = false, isResizable = false
    var exe: String?, owner: String?, outer: CGRect?, secondDisplay: CGRect?
    for token in parts.dropFirst(8) {
      let pair = token.split(separator: "=", maxSplits: 1).map(String.init)
      guard pair.count == 2 else { continue }
      switch pair[0] {
      case "min": isMinimized = pair[1] == "1"
      case "fg": isForeground = pair[1] == "1"
      case "exe": exe = Self.text(pair[1]).flatMap { $0.isEmpty ? nil : $0 }
      case "own": owner = HvfGuestWindowValidation.handle(pair[1])
      case "pop": isPopup = pair[1] == "1"
      case "bar": isTaskbar = pair[1] == "1"
      case "resize": isResizable = pair[1] == "1"
      case "d2":
        let place = pair[1].split(separator: ",", omittingEmptySubsequences: false).compactMap { Int($0) }
        if place.count == 4, HvfGuestWindowValidation.bounds(x: place[0], y: place[1], width: place[2], height: place[3]) {
          secondDisplay = CGRect(x: place[0], y: place[1], width: place[2], height: place[3])
        }
      case "outer":
        outer = HvfGuestWindowValidation.outer(
          Substring(pair[1]), around: CGRect(x: x, y: y, width: width, height: height))
      default: continue
      }
    }
    self.id = id
    self.processID = pid
    self.x = x
    self.y = y
    self.width = width
    self.height = height
    self.title = title
    self.isMinimized = isMinimized
    self.isForeground = isForeground
    self.exe = exe
    self.owner = owner
    self.isPopup = isPopup
    self.isTaskbar = isTaskbar
    self.outer = outer
    self.isResizable = isResizable
    self.secondDisplay = secondDisplay
  }

  /// Foundation drops a leading byte-order mark as it decodes: a title of only U+FEFF came out empty, failing the whole
  /// list (App Windows ended), and one starting with it lost it. It is kept.
  private static func text(_ base64: String) -> String? {
    guard let data = Data(base64Encoded: base64), let text = String(data: data, encoding: .utf8) else { return nil }
    return data.starts(with: [0xEF, 0xBB, 0xBF]) && !text.hasPrefix("\u{FEFF}") ? "\u{FEFF}" + text : text
  }
}
