# Mac Cleaner

Uninstalls Mac apps with their leftover files, plus Homebrew, npm, pip and pipx packages and anything installed from a `.pkg` file.
Also cleans junk files, finds large and duplicate files, and turns startup items on or off.

Build with `./build.sh`, which also runs the checks on fake folders, then open `dist/Mac Cleaner.app`.

- `Sources/CleanerCore`: scanning, matching and removal. `Remover.swift` has the final safety checks.
- `Sources/MacCleaner`: the SwiftUI interface.
- `Sources/CoreChecks`: the checks. `.build/checks survey`, `packages`, `cleanup`, `large` and `duplicates` print what would match on this Mac and change nothing.

Apps and leftover files go to the Trash. So do `.pkg` installs, as one folder, after macOS asks for your password.
Homebrew, npm, pip and pipx packages are removed permanently.
Full Disk Access may need to be granted again after a rebuild, because the app isn't signed with a developer certificate.
