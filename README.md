# SFMono

An Ammonia tweak that replaces AppKit and CoreText font creation with SF Mono
in every process into which Ammonia loads tweaks. It covers system fonts,
weighted fonts, explicit named fonts, font descriptors, attributed-string
layout, SwiftUI-backed text, menus, controls, labels, titles, tooltips, and
fixed-pitch requests. Draw-time attributed-string rewriting also replaces fonts
that were cached before the tweak loaded.

`libsfmono.dylib.blacklist` excludes Font Book, stable Raycast, Raycast Beta,
and Notification Center. Every other Ammonia-eligible GUI process is selected,
including Dock, Control Center, and SystemUIServer.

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
