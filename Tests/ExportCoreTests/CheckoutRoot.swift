// SPDX-FileCopyrightText: 2026 Colin Edward Wood and contributors
// SPDX-License-Identifier: FSL-1.1-ALv2

import Foundation

/// The repository checkout, for tests that read its files. `scripts/ios-package-tests.sh`
/// runs the package through a mirror of top-level symlinks, and a directory walk does not
/// follow a symlink at its root, so this resolves to the real checkout first: walking
/// `<mirror>/Apps` would find nothing and let a source guard pass without checking anything.
let checkoutRoot = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
