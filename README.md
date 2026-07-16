# SFMono

An Ammonia tweak that replaces AppKit and CoreText font creation with SF Mono
in every process into which Ammonia loads tweaks. It covers system fonts,
weighted fonts, explicit named fonts, font descriptors, attributed-string
layout, SwiftUI-backed text, menus, controls, labels, titles, tooltips, and
fixed-pitch requests. Draw-time attributed-string rewriting also replaces fonts
that were cached before the tweak loaded.

Unsupported glyphs use an explicit fallback cascade: Menlo, then Courier, then
SF Pro Rounded. This prevents CoreText from silently selecting Helvetica.

`SFMonoSettings` is a one-view SwiftUI app with a radio-button Form for choosing
SF Mono, SF Pro, or SF Pro Rounded. Changes are broadcast to running tweak
processes through distributed preferences.

`libsfmono.dylib.blacklist` excludes Font Book, stable Raycast, and Notification
Center. Every other Ammonia-eligible GUI process is selected, including Finder,
Raycast Beta, Dock, Control Center, and SystemUIServer.

## Build

```sh
make verify
```

The dylib contains `x86_64`, `arm64`, and `arm64e` slices.

## Install

Ammonia must already be installed and configured. Then run:

```sh
make install
```

Restart affected applications after installation. Remove it with:

```sh
make uninstall
```

## Settings app

Generate the Xcode project with:

```sh
cd SFMonoSettings
xcodegen generate
```
