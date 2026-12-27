# CI port review: GitHub Actions -> CircleCI

Written after the 247 build shipped a tunnel library that could not load. The port
dropped a step nobody noticed until the phone refused to connect. This file records
what the old pipeline did, what the new one does, and what is still missing.

Old: `.github/workflows/build.yml` (25 steps, GitHub-hosted runner, 4 vCPU / 16 GB)
New: `.circleci/config.yml` (cimg/android:2024.11, `large` = 4 vCPU / 8 GB)

## Step by step

| # | GitHub Actions step | CircleCI today | Verdict |
|---|---|---|---|
| 1 | Download native libs: Xray AAR + `libhev-socks5-tunnel.so` out of the v2rayNG APK | AAR downloaded; the v2rayNG `.so` download was **removed** | **Fixed.** That `.so` asks for `com/v2ray/ang/service/TProxyService`; our app has `hev/htproxy/TProxyService`, so `JNI_OnLoad` returned `JNI_ERR` and 247 could not connect at all. |
| 2 | Build hev-socks5-tunnel from source + `tools/gen_tproxy.py` to generate the matching JNI class | Not run: the image has no NDK (`ANDROID_NDK_HOME` unset, no `$ANDROID_SDK_ROOT/ndk/*`) | **Replaced, not reproduced.** The exact binaries that shipped in 239 are committed at `native/jniLibs/<abi>/libhev-socks5-tunnel.so` (arm64 `d4ae78e5…`, v7a `a15b9e39…`) with `native/tproxy_class.txt` = `hev/htproxy/TProxyService`. Deterministic and byte-identical to 239; no NDK needed. |
| 3 | Detect JNI class of hev tunnel | `حارس مكتبة hev` fails the build unless both `.so` files ask for exactly the class in `tproxy_class.txt` | **Equivalent, earlier.** Fails before the build instead of shipping a broken library. |
| 4 | Signing key from secrets, else the `signing` release, else generate | Keystore downloaded from the `signing` release with `GH_TOKEN`; `KS_PATH` + `KS_PASS` (project env var) exported | **Ported.** The first port silently skipped this and shipped a debug-signed APK (100005). Now the build fails if `KS_PATH` is missing and the guard compares the APK certificate against the keystore. |
| 5 | Python wheels pre-flight (`pip download` for android/cp311) | Not run | **Dropped.** Informational only (`continue-on-error`), never blocked a build. Worth re-adding as a diagnostic. |
| 6 | Check free disk space (fail under 5 GB) | Not run | **Dropped.** Matters: a full disk produced truncated APKs and "الحزمة تبدو غير صالحة" on the phone. The CircleCI box has more headroom, but the check is two lines. |
| 7 | Widget tests (`flutter test`) before building | Not run | **Dropped, and it matters most.** This is the step that caught screen-build exceptions before they reached the phone. |
| 8 | Build APK: `--build-name=3.0 --build-number=<run> --obfuscate --split-debug-info --dart-define=BUILD=<run> --dart-define=LITE_BUILD=<branch friend*> --dart-define=API_BASE=<var>` | Same command; `--build-number=100000+CIRCLE_BUILD_NUM`, `BUILD=100000+N`, `DISPLAY_BUILD=239+N`, `LITE_BUILD=false`, `API_BASE=` | **Ported with a deliberate change.** versionCode keeps a 100000 offset because CircleCI's counter starts at 1 and a versionCode of 1 is a downgrade from 239. `LITE_BUILD` is now hard-coded false: a `friend*` branch build would no longer produce a lite APK. |
| 9 | Check Dart symbol files exist; zip them; keep them on a `symbols` branch | Only `--split-debug-info` is written, never checked or archived | **Dropped.** Without the symbols, a crash from an obfuscated build is an unreadable stack trace. |
| 10 | Check APK is real and from this run (size, age, `aapt` versionCode == run number) | Guard checks size ≤ 85 MB and both ABIs; no versionCode assertion | **Partly dropped.** The versionCode check is what proves the APK came from this run. |
| 11 | Verify embedded Python is inside the APK (`assets/chaquopy`, `libpython` per ABI) | Not run | **Dropped.** The app depends on embedded Python; a build without it must not publish. |
| 12 | Show APK signature (`apksigner verify --print-certs`) | `tools/apk_cert_sha256.py` compares the signing certificate with the keystore, and fails the build on a mismatch | **Ported and stronger.** `apksigner` is not on PATH in the image; the parser is dependency-free and was validated against `keytool -printcert` on real APKs. |
| 13 | Verify `TProxyService` inside the APK | Covered earlier, against the `.so` files, before the build | **Equivalent.** |
| 14 | Verify WireGuard library inside the APK | Not run | **Dropped.** Cheap to re-add: `unzip -l` for `libwg-go.so` / `libtun2socks`. |
| 15 | Verify APK archive integrity (`unzip -t`) | Not run | **Dropped.** Catches a truncated APK before it is published. |
| 16 | Confirm both ABIs and size before publishing | Guard: ABI entry counts for both, size ≤ 85 MB | **Ported.** |
| 17 | Publish to the private release (`build-<N>`) | Same: creates `build-<N>` prerelease and uploads | **Ported.** |
| 18 | Publish per-build release (for download counts) | Same release serves both purposes | **Equivalent.** |
| 19 | Verify the published release asset | Not run | **Dropped.** Would have caught a failed upload before the mirror swap. |
| 20 | Publish to the public mirror: `record-installs.py` first, then upload | Same order: record the outgoing build's count, delete the asset, upload, retitle | **Ported.** The record-before-replace order is preserved, which is what makes `installs.jsonl` name the outgoing build. |
| 21 | Save failure log to the summary | Not run | **Not needed.** CircleCI keeps the full step log and the API exposes it. |

## What this cost

Step 2 is the whole 247 outage. The port kept the download and dropped the source
build, so the pipeline shipped a library whose JNI entry point names a class that
does not exist in this app. Nothing failed to compile, the signature was valid, and
the APK installed; the failure only appeared when the tunnel tried to start.

The same shape as `6381ecc` deleting a whole screen with nothing referencing it:
the build stays green while a feature silently disappears.

## Recommended next batch (in order)

1. `flutter test` in CI, before the build. The gate exists locally; it should be the pipeline's gate too.
2. Verify embedded Python inside the APK, and `unzip -t` for archive integrity.
3. Archive the Dart symbols (zip + `symbols` branch), and fail if none were produced.
4. Assert `versionCode == 100000 + CIRCLE_BUILD_NUM` with `aapt`, so an APK from another run cannot be published.
5. Free-disk check, WireGuard library check, and verify the release asset after upload.
6. Decide what a `friend*` branch build should do about `LITE_BUILD` and `API_BASE`.
