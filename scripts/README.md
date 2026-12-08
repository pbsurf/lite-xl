# Scripts

Scripts used to build, run, package and work on Lite XL. The build itself is CMake's
(`CMakeLists.txt`, `cmake/`).

### Build and run

- **run.sh**:        Builds Lite XL (configuring `build/` the first time) and runs it from
                     the source tree, with a separate user dir.
- **lpm**:           Runs lpm, the plugin manager, for the editor `run.sh` runs.
- **configure.bat**, **build.bat**, **run.bat**, **msvc.bat**: The same on Windows, with MSVC.

### Package

- **release-linux.sh**:          The Linux packages: a portable `.tar.gz` and an [AppImage][1].
- **release-macos.sh**:          The macOS package: `Lite XL.app`, zipped (arm64, x86_64 or universal).
- **innosetup/**:                The [Inno Setup][2] script template (configured by CMake) and
                                 images for the Windows installer.
- **generate-release-notes.sh**: Generates the release notes for a release.

### Utility

- **lxeval**:               Evaluates Lua in a running Lite XL (with the repl plugin).
- **screenshot**:           Saves what a running Lite XL draws as a PNG.
- **fontello-config.json**: Used by the icons generator.
- **generate_header.sh**:   Generates the header file for the native plugin API.
- **keymap-generator**:     Generates a JSON file containing the keymap.

[1]: https://docs.appimage.org/
[2]: https://jrsoftware.org/isinfo.php
