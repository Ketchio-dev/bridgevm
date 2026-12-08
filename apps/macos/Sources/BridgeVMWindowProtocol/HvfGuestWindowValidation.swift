import CoreGraphics
import Foundation

public enum HvfGuestWindowValidation {
  public static func handle(_ value: String) -> String? {
    guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
      let id = UInt64(value), id > 0 else { return nil }
    return String(id)
  }

  public static func bounds(x: Int, y: Int, width: Int, height: Int) -> Bool {
    Int32(exactly: x) != nil && Int32(exactly: y) != nil
      && width > 0 && height > 0
      && Int32(exactly: width) != nil && Int32(exactly: height) != nil
  }

  /// An `outer=<x>,<y>,<w>,<h>` value: the window rect around the visible frame `visible` (Windows' invisible
  /// resize border), nil when it does not read or does not contain the frame.
  public static func outer(_ value: Substring, around visible: CGRect) -> CGRect? {
    let fields = value.split(separator: ",", omittingEmptySubsequences: false).map { Int($0) }
    guard fields.count == 4, let x = fields[0], let y = fields[1], let width = fields[2], let height = fields[3],
      bounds(x: x, y: y, width: width, height: height)
    else { return nil }
    let outer = CGRect(x: x, y: y, width: width, height: height)
    return outer.contains(visible) ? outer : nil
  }
}
