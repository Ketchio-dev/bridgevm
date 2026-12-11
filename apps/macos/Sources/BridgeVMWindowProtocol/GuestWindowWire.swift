import CoreGraphics
import Foundation

/// Window commands and the guest agent's replies and notices as the relay writes them to run.log.
public enum GuestWindowWire {
  public static let shellBarHide = "SHELLBAR hide"
  public static let shellBarShow = "SHELLBAR show"
  public static let watchOn = "WINWATCH on"
  public static let watchOff = "WINWATCH off"

  private static let trafficVerbs: Set<String> = [
    "WINLIST", "WINCHANGED", "WINWATCH", "WINBOUNDS", "WINFOCUS", "WINCLOSE", "WINMIN", "WINRESTORE", "SHELLBAR",
  ]

  /// Window lists, watch notices and replies, excluding errors so they stay visible in the activity feed.
  public static func isTraffic(_ raw: String) -> Bool {
    let line = withoutCR(raw)
    guard line.hasPrefix("BVAGENT ") else { return false }
    let tokens = line.split(separator: " ")
    return tokens.count > 1 && trafficVerbs.contains(String(tokens[1])) && !tokens.contains("ERR")
  }

  /// A new agent has no watch, taskbar state or outstanding inventory from the previous one.
  public static func agentRestarted(_ line: String) -> Bool {
    line.hasPrefix("BVAGENT READY ") || line.hasPrefix("BVAGENT re-READY ") || line.hasPrefix("BVAGENT SERVICE start")
  }

  public static func watchStarted(_ raw: String) -> Bool {
    withoutCR(raw) == "BVAGENT \(watchOn) -> OK WINWATCH"
  }

  /// The window Windows answered a WINBOUNDS for, whether it accepted the frame or returned an error.
  public static func boundsAnswered(_ raw: String) -> String? {
    let line = withoutCR(raw)
    let prefix = "BVAGENT WINBOUNDS "
    guard line.hasPrefix(prefix), line.contains(" -> ") else { return nil }
    return HvfGuestWindowValidation.handle(String(line.dropFirst(prefix.count).prefix { $0 != " " }))
  }

  /// The relay prefixes the agent's pushed notice with `BVAGENT `; later fields are allowed.
  public static func isChangedNotice(_ raw: String) -> Bool {
    let line = withoutCR(raw)
    return line == "BVAGENT WINCHANGED" || line.hasPrefix("BVAGENT WINCHANGED ")
  }

  /// `move=<hwnd>,<x>,<y>,<w>,<h>` tokens in a WINCHANGED notice, in WINLIST units. A missing or invalid
  /// `outer=` falls back to the visible frame. A plain notice or any malformed move returns no moves:
  /// the caller needs a fresh list. Unknown tokens are ignored.
  public static func moves(in raw: String) -> [(id: String, frame: CGRect, outer: CGRect)] {
    var moves: [(id: String, frame: CGRect)] = []
    var outers: [String: Substring] = [:]
    for token in withoutCR(raw).split(separator: " ").dropFirst(2) {
      if token.hasPrefix("outer=") {
        let value = token.dropFirst(6)
        if let comma = value.firstIndex(of: ","),
          let id = HvfGuestWindowValidation.handle(String(value[..<comma])) {
          outers[id] = value[value.index(after: comma)...]
        }
        continue
      }
      guard token.hasPrefix("move=") else { continue }
      let fields = token.dropFirst(5).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
      guard fields.count == 5, let id = HvfGuestWindowValidation.handle(fields[0]),
        let x = Int(fields[1]), let y = Int(fields[2]), let width = Int(fields[3]), let height = Int(fields[4]),
        HvfGuestWindowValidation.bounds(x: x, y: y, width: width, height: height)
      else { return [] }
      moves.append((id, CGRect(x: x, y: y, width: width, height: height)))
    }
    return moves.map { move in
      let outer = outers[move.id].flatMap { HvfGuestWindowValidation.outer($0, around: move.frame) }
      return (move.id, move.frame, outer ?? move.frame)
    }
  }

  private static func withoutCR(_ raw: String) -> Substring {
    raw.hasSuffix("\r") ? raw.dropLast() : Substring(raw)
  }
}
