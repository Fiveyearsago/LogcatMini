# Third-party notices

The root MIT license applies to original Logcat Mini code, not to third-party components.

## Markdown reports

The macOS report viewer bundles [Marked 15.0.12](https://github.com/markedjs/marked/tree/v15.0.12) from the npm package `marked@15.0.12` (MIT). See the [bundled license and attribution](Sources/LogcatMini/Resources/Analysis/marked-LICENSE.md). The SHA-256 of `marked.min.js` is `3e7e7d7feb3e5d58cb6c804f68ab5c24cc7e5eb6270fd6e5cbb9124739217d0c`.

## iOS simulator control

`IOSSimulatorBridge` adapts simulator XPC lookup, input protocol and framebuffer interfaces from Meta idb (MIT). See [the idb license](docs/licenses/idb.txt), also included in the compiled app. Apple Xcode frameworks are dynamically loaded from the user's installed Xcode and are not redistributed.

## USB iPhone control

`Sources/LogcatMini/Resources/IOSPhysicalControl/webdriveragent-17.1.7.tgz` contains the Appium WebDriverAgent 17.1.7 source package, used to build a locally signed control helper. WebDriverAgent is distributed under its BSD license; see [the bundled license](Sources/LogcatMini/Resources/IOSPhysicalControl/WebDriverAgent-LICENSE.txt). Personal signing certificates and provisioning profiles are generated on the user's Mac and are not included in the repository.

## macOS recording and mirroring

The source repository does not distribute third-party recording executables. `scripts/prepare-recording-runtime.sh` downloads official scrcpy 5.0.1 archives, verifies their SHA-256 digests and prepares a local Universal executable plus the matching Android server.

- scrcpy: Apache-2.0, Genymobile and contributors.
- SDL: zlib license.
- FFmpeg and libusb dependencies in the official static runtime: LGPL-2.1-or-later, subject to their upstream terms.

See [the runtime notice](Sources/LogcatMini/Resources/Recording/NOTICE.txt) and the adjacent license texts for source and build-recipe references. Anyone distributing a compiled bundle must comply with each bundled component's license, including applicable source / relinking requirements; the project MIT license does not replace those obligations. The runtime remains a separate executable and can be replaced with a compatible version.

## Windows

Avalonia, .NET, SkiaSharp, HarfBuzzSharp, MicroCom, Tmds.DBus and related dependencies retain their original licenses. License copies and component attribution are in [windows/licenses](windows/licenses). Windows recording components are fetched separately by `scripts/prepare-windows-recording.py`.

## Android metadata helper

`android-helper/` is original project code under the root MIT license. Its bundled JAR can be rebuilt using `scripts/build-android-helper.sh`. ADB and Android SDK tools are not redistributed by this repository.

## Android device-info helper

`android-helper/device-info/` is original project code. The bundled `DeviceInfo.apk` includes Google Play services Ads Identifier 18.2.0 and its transitive dependencies, obtained from Google Maven. These components retain their upstream licenses and [Google APIs terms](https://developers.google.com/terms); they are not relicensed under this repository's MIT license. The helper has no network permission and can be rebuilt with `scripts/build-device-info-helper.sh`. Local signing keys are not distributed.
