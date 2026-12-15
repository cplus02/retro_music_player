// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Shared default locations for the app's on-disk stores.
enum AppPaths {
    /// Application Support directory, falling back to the temporary
    /// directory when the system returns no URL (indexing `[0]` here
    /// would trap; the fallback keeps stores writable).
    static var applicationSupportDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }
}
