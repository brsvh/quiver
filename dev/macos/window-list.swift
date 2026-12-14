// SPDX-License-Identifier: GPL-3.0-or-later
// Identify the actual on-screen WindowServer window without guessing from
// an Emacs internal pointer or capturing other applications.
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 3,
      let pid = Int(CommandLine.arguments[1]),
      let windows = CGWindowListCopyWindowInfo(
          [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
          as? [[String: Any]] else {
    fputs("Cannot enumerate on-screen windows\n", stderr)
    exit(1)
}
let title = CommandLine.arguments[2]
let matches = windows.filter {
    ($0[kCGWindowOwnerPID as String] as? Int) == pid &&
    ($0[kCGWindowLayer as String] as? Int) == 0 &&
    ($0[kCGWindowName as String] as? String) == title
}
guard matches.count == 1,
      let id = matches[0][kCGWindowNumber as String] as? Int,
      let bounds = matches[0][kCGWindowBounds as String] as? [String: Any] else {
    fputs("Expected one on-screen window named \(title) for PID \(pid); found \(matches.count)\n", stderr)
    exit(1)
}
let data = try JSONSerialization.data(withJSONObject: ["id": id, "bounds": bounds])
FileHandle.standardOutput.write(data)
