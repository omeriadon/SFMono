# SFMono

An Ammonia tweak that replaces AppKit and CoreText font creation with SF Mono
in every process into which Ammonia loads tweaks. It covers system fonts,
weighted fonts, explicit named fonts, font descriptors, SwiftUI-backed text,
menus, controls, labels, titles, tooltips, and fixed-pitch requests.

The empty `libsfmono.dylib.blacklist` is intentional. Ammonia requires either a
whitelist or blacklist sidecar before it loads a tweak; an empty blacklist
selects every eligible GUI process.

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
