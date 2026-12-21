#!/usr/bin/env bash
set -euo pipefail

# build_app.sh
# Builds FineTune.app (Release) into ./build/FineTune.app.
# Strategy:
#   1. If Xcode.app is installed (active via xcode-select OR present in /Applications/Xcode*.app),
#      uses `xcodebuild` automatically (exporting DEVELOPER_DIR even if xcode-select points to CLT).
#   2. If Xcode.app is NOT installed (pure macOS Command Line Tools environment),
#      automatically selects a SwiftUIMacros-compatible SDK (e.g. MacOSX26.sdk when macOS 27 CLT
#      omits libSwiftUIMacros.dylib), resolves SwiftPM dependencies, strips Xcode-only `#Preview`
#      blocks from both app sources and third-party checkouts (e.g. KeyboardShortcuts Recorder.swift),
#      and builds a complete native FineTune.app bundle embedding Sparkle.framework, resource bundles,
#      AppIcon.icns, MenuBarIcon.pdf, and HALSupport.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
BUILD_DIR="${ROOT_DIR}/build"
HAL_STAGE_DIR="${BUILD_DIR}/HALSupport"
DERIVED_DATA="${BUILD_DIR}/DerivedData"
OUT_APP="${BUILD_DIR}/FineTune.app"

mkdir -p "${BUILD_DIR}"

if [[ ! -d "${HAL_STAGE_DIR}/FineTuneHAL.driver" ]]; then
    "${SCRIPT_DIR}/build_hal_components.sh" "${HAL_STAGE_DIR}"
fi

# Locate full Xcode.app Developer directory if installed anywhere on the machine
detect_xcode_developer_dir() {
    if [[ -n "${DEVELOPER_DIR:-}" && -x "${DEVELOPER_DIR}/usr/bin/xcodebuild" ]]; then
        if DEVELOPER_DIR="${DEVELOPER_DIR}" xcodebuild -version >/dev/null 2>&1; then
            echo "${DEVELOPER_DIR}"
            return 0
        fi
    fi

    local active_dir
    active_dir="$(xcode-select -p 2>/dev/null || true)"
    if [[ -n "${active_dir}" && "${active_dir}" != *"/CommandLineTools"* ]]; then
        if DEVELOPER_DIR="${active_dir}" xcodebuild -version >/dev/null 2>&1; then
            echo "${active_dir}"
            return 0
        fi
    fi

    for candidate in /Applications/Xcode.app/Contents/Developer /Applications/Xcode-*.app/Contents/Developer /Applications/Xcode_*.app/Contents/Developer; do
        if [[ -d "${candidate}" ]] && DEVELOPER_DIR="${candidate}" xcodebuild -version >/dev/null 2>&1; then
            echo "${candidate}"
            return 0
        fi
    done

    return 1
}

if XCODE_DEV_DIR="$(detect_xcode_developer_dir)"; then
    echo "[App Build] Found Xcode at: ${XCODE_DEV_DIR}"
    echo "[App Build] Building FineTune.app via xcodebuild (Release)..."
    DEVELOPER_DIR="${XCODE_DEV_DIR}" xcodebuild \
        -project "${ROOT_DIR}/FineTune.xcodeproj" \
        -scheme FineTune \
        -configuration Release \
        -derivedDataPath "${DERIVED_DATA}" \
        CODE_SIGN_STYLE=Automatic \
        CODE_SIGN_IDENTITY="-" \
        DEVELOPMENT_TEAM="" \
        REGISTER_APP_GROUPS=NO \
        ENABLE_HARDENED_RUNTIME=NO \
        build

    rm -rf "${OUT_APP}"
    cp -a "${DERIVED_DATA}/Build/Products/Release/FineTune.app" "${OUT_APP}"
    mkdir -p "${OUT_APP}/Contents/Resources/HALSupport"
    cp -a "${HAL_STAGE_DIR}/." "${OUT_APP}/Contents/Resources/HALSupport/"
    codesign --force --deep --sign - "${OUT_APP}"
    echo ""
    echo "[App Build] Built Dual-Engine FineTune.app -> ${OUT_APP}"
    exit 0
fi

echo "[App Build] Full Xcode.app not found (Command Line Tools active)."

# Detect macOS 27+ Command Line Tools missing `libSwiftUIMacros.dylib` bug:
# Under MacOSX27*.sdk, SwiftUICore's `@State` is an `#externalMacro(module: "SwiftUIMacros", type: "StateMacro")`,
# which fails under standalone Command Line Tools because Apple omits `libSwiftUIMacros.dylib`.
# Explicitly select `MacOSX26*.sdk` (or `MacOSX15*.sdk`) shipped alongside it in `/Library/Developer/CommandLineTools/SDKs`.
CLT_PLUGINS_DIR="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins"
if [[ -z "${SDKROOT:-}" && ! -e "${CLT_PLUGINS_DIR}/libSwiftUIMacros.dylib" ]]; then
    if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk" ]]; then
        export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.sdk"
    else
        shopt -s nullglob
        for older_sdk in /Library/Developer/CommandLineTools/SDKs/MacOSX15*.sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk; do
            if [[ -d "${older_sdk}" ]]; then
                export SDKROOT="${older_sdk}"
            fi
        done
        shopt -u nullglob
    fi
    if [[ -n "${SDKROOT:-}" ]]; then
        echo "[App Build] Selected SwiftUIMacros-free Command Line Tools SDK: ${SDKROOT}"
    else
        echo "[Warning] Only MacOSX27+ SDK found in /Library/Developer/CommandLineTools/SDKs and libSwiftUIMacros.dylib is missing."
        echo "          If compilation fails on @State macro, install Xcode.app from the App Store / developer.apple.com."
    fi
fi

EFFECTIVE_SDK="${SDKROOT:-$(xcrun --show-sdk-path 2>/dev/null || echo default)}"
echo "[App Build] Building FineTune.app natively via Command Line Tools (SwiftPM Release, SDK=${EFFECTIVE_SDK})..."

CLT_PKG_DIR="${BUILD_DIR}/clt_spm"
mkdir -p "${CLT_PKG_DIR}"

# If SDKROOT changed since a previous build attempt (e.g. switching away from MacOSX27.2.sdk),
# clear compiled intermediates while preserving downloaded package checkouts & artifacts!
LAST_SDK_FILE="${CLT_PKG_DIR}/.last_sdkroot"
PREV_SDK="$(cat "${LAST_SDK_FILE}" 2>/dev/null || echo "")"
if [[ "${PREV_SDK}" != "${EFFECTIVE_SDK}" ]]; then
    echo "[App Build] Cleaning stale SDK intermediates (${PREV_SDK:-none} -> ${EFFECTIVE_SDK})..."
    rm -rf \
        "${CLT_PKG_DIR}/.build/out" \
        "${CLT_PKG_DIR}/.build/arm64-apple-macosx" \
        "${CLT_PKG_DIR}/.build/x86_64-apple-macosx" \
        "${CLT_PKG_DIR}/.build/ModuleCache.noindex" \
        "${CLT_PKG_DIR}/.build/build.db"
    printf '%s' "${EFFECTIVE_SDK}" > "${LAST_SDK_FILE}"
fi

# Write reusable #Preview macro stripper (used for both FineTune sources and SwiftPM checkouts,
# since standalone macOS Command Line Tools do not ship Xcode's libPreviewsMacros.dylib).
PREVIEW_STRIPPER="${CLT_PKG_DIR}/strip_previews.py"
cat > "${PREVIEW_STRIPPER}" << 'PYEOF'
import re
import sys
from pathlib import Path

# Matches line-anchored attributes (e.g. `@available(macOS 14, *)`, `@MainActor`) directly attached to `#Preview`
ATTACHED_ATTR_RE = re.compile(
    r'(?:(?:^|(?<=\n))[ \t]*@[A-Za-z_][A-Za-z0-9_]*(?:\([^()\n]*\))?[ \t]*(?:\r?\n)?)+[ \t]*$'
)

def strip_previews(code: str) -> str:
    """Strips `#Preview... { ... }` blocks (plus any immediately attached @available/@MainActor
    attributes) while respecting strings and comments."""
    out = []
    i = 0
    n = len(code)
    while i < n:
        if code.startswith("#Preview", i) and (i == 0 or not (code[i - 1].isalnum() or code[i - 1] == "_")):
            after = i + len("#Preview")
            if after < n and (code[after].isspace() or code[after] in "({"):
                j = after
                paren_depth = 0
                in_str = False
                while j < n:
                    ch = code[j]
                    if in_str:
                        if ch == "\\" and j + 1 < n:
                            j += 2
                            continue
                        elif ch == '"':
                            in_str = False
                    else:
                        if ch == '"':
                            in_str = True
                        elif ch == "(":
                            paren_depth += 1
                        elif ch == ")":
                            if paren_depth > 0:
                                paren_depth -= 1
                        elif ch == "{" and paren_depth == 0:
                            break
                    j += 1
                if j < n and code[j] == "{":
                    brace_depth = 1
                    j += 1
                    in_str = False
                    in_line_comment = False
                    in_block_comment = False
                    while j < n and brace_depth > 0:
                        ch = code[j]
                        nxt = code[j + 1] if j + 1 < n else ""
                        if in_line_comment:
                            if ch == "\n":
                                in_line_comment = False
                        elif in_block_comment:
                            if ch == "*" and nxt == "/":
                                in_block_comment = False
                                j += 2
                                continue
                        elif in_str:
                            if ch == "\\" and j + 1 < n:
                                j += 2
                                continue
                            elif ch == '"':
                                in_str = False
                        else:
                            if ch == "/" and nxt == "/":
                                in_line_comment = True
                                j += 2
                                continue
                            elif ch == "/" and nxt == "*":
                                in_block_comment = True
                                j += 2
                                continue
                            elif ch == '"':
                                in_str = True
                            elif ch == "{":
                                brace_depth += 1
                            elif ch == "}":
                                brace_depth -= 1
                        j += 1
                    tail = "".join(out[-256:])
                    m = ATTACHED_ATTR_RE.search(tail)
                    if m:
                        del out[-len(m.group(0)):]
                    i = j
                    continue
        out.append(code[i])
        i += 1
    return "".join(out)

mode = sys.argv[1]
if mode == "--stage":
    src_root = Path(sys.argv[2])
    dst_root = Path(sys.argv[3])
    for path in src_root.rglob("*.swift"):
        rel = path.relative_to(src_root)
        target = dst_root / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        content = strip_previews(path.read_text(encoding="utf-8"))
        if "HALBackend" in rel.parts:
            content = "import FineTuneSHMBridge\n" + content
        target.write_text(content, encoding="utf-8")
elif mode == "--inplace":
    checkouts_root = Path(sys.argv[2])
    if checkouts_root.is_dir():
        patched = 0
        for path in checkouts_root.rglob("*.swift"):
            try:
                orig = path.read_text(encoding="utf-8")
            except Exception:
                continue
            if "#Preview" not in orig:
                continue
            cleaned = strip_previews(orig)
            if cleaned != orig:
                path.chmod(0o644)
                path.write_text(cleaned, encoding="utf-8")
                patched += 1
        if patched > 0:
            print(f"[App Build] Stripped Xcode-only #Preview macros from {patched} SwiftPM dependency file(s).")
PYEOF

rm -rf "${CLT_PKG_DIR}/Sources"
mkdir -p "${CLT_PKG_DIR}/Sources/FineTuneSHMBridge/include"
mkdir -p "${CLT_PKG_DIR}/Sources/FineTune"

# 1. Stage C Shared-Memory & ASRC target
cp "${ROOT_DIR}/FineTune/Audio/HALBackend/FineTuneSHMBridge.h" "${CLT_PKG_DIR}/Sources/FineTuneSHMBridge/include/FineTuneSHMBridge.h"
cp "${ROOT_DIR}/FineTune/Audio/HALBackend/FineTuneSHM.h" "${CLT_PKG_DIR}/Sources/FineTuneSHMBridge/FineTuneSHM.h"
cp "${ROOT_DIR}/FineTune/Audio/HALBackend/FineTuneSHMBridge.c" "${CLT_PKG_DIR}/Sources/FineTuneSHMBridge/FineTuneSHMBridge.c"

# 2. Stage FineTune Swift sources (import FineTuneSHMBridge & strip Xcode-only #Preview macro blocks)
python3 "${PREVIEW_STRIPPER}" --stage "${ROOT_DIR}/FineTune" "${CLT_PKG_DIR}/Sources/FineTune"

# 3. Probe which SWIFT_APPROACHABLE_CONCURRENCY + MemberImportVisibility upcoming features
#    are genuinely upcoming (not yet default) in `-swift-version 6` on the active compiler
PROBE_SWIFT="$(mktemp "${TMPDIR:-/tmp}/ft_swift_probe.XXXXXX.swift")"
printf 'public struct Probe {}\n' > "${PROBE_SWIFT}"
SWIFT_SETTINGS_LINES=('                .define("ENABLE_TCC_SPI")')
for feat in \
    DisableOutwardActorInference \
    InferIsolatedConformances \
    NonisolatedNonsendingByDefault \
    MemberImportVisibility; do
    PROBE_OUT="$(xcrun swiftc -swift-version 6 -parse-as-library -typecheck -enable-upcoming-feature "${feat}" "${PROBE_SWIFT}" 2>&1 || echo "__FAIL__")"
    if [[ "${PROBE_OUT}" != *"__FAIL__"* && "${PROBE_OUT}" != *"already enabled"* ]]; then
        SWIFT_SETTINGS_LINES+=("                .enableUpcomingFeature(\"${feat}\")")
    fi
done
rm -f "${PROBE_SWIFT}"

SWIFT_SETTINGS_JOINED="$(printf '%s,\n' "${SWIFT_SETTINGS_LINES[@]}" | sed '$ s/,$//')"

# 4. Write SwiftPM Package.swift matching FineTune.xcodeproj
cat > "${CLT_PKG_DIR}/Package.swift" << PKGEOF
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FineTuneCLT",
    platforms: [
        .macOS("15.4")
    ],
    dependencies: [
        .package(url: "https://github.com/wadetregaskis/FluidMenuBarExtra", from: "1.0.0"),
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.0.0"),
        .package(url: "https://github.com/sindresorhus/KeyboardShortcuts", from: "2.0.0")
    ],
    targets: [
        .target(
            name: "FineTuneSHMBridge",
            path: "Sources/FineTuneSHMBridge",
            publicHeadersPath: "include"
        ),
        .executableTarget(
            name: "FineTune",
            dependencies: [
                "FineTuneSHMBridge",
                .product(name: "FluidMenuBarExtra", package: "FluidMenuBarExtra"),
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts")
            ],
            path: "Sources/FineTune",
            swiftSettings: [
${SWIFT_SETTINGS_JOINED}
            ],
            linkerSettings: [
                .unsafeFlags(["-weak_framework", "IOBluetooth"])
            ]
        )
    ]
)
PKGEOF

# 5. Resolve SwiftPM dependencies & strip Xcode-only `#Preview` blocks from checkouts
#    (e.g. KeyboardShortcuts/Sources/KeyboardShortcuts/Recorder.swift) when libPreviewsMacros.dylib is absent
if [[ ! -d "${CLT_PKG_DIR}/.build/checkouts/KeyboardShortcuts" || ! -d "${CLT_PKG_DIR}/.build/checkouts/FluidMenuBarExtra" ]]; then
    swift package resolve --package-path "${CLT_PKG_DIR}"
fi
if [[ ! -e "${CLT_PLUGINS_DIR}/libPreviewsMacros.dylib" && -d "${CLT_PKG_DIR}/.build/checkouts" ]]; then
    chmod -R u+w "${CLT_PKG_DIR}/.build/checkouts" 2>/dev/null || true
    python3 "${PREVIEW_STRIPPER}" --inplace "${CLT_PKG_DIR}/.build/checkouts"
fi

# 6. Build Release executable via SwiftPM
swift build -c release --package-path "${CLT_PKG_DIR}"
BIN_DIR="$(swift build -c release --package-path "${CLT_PKG_DIR}" --show-bin-path)"

# 7. Assemble FineTune.app bundle
rm -rf "${OUT_APP}"
mkdir -p "${OUT_APP}/Contents/MacOS"
mkdir -p "${OUT_APP}/Contents/Frameworks"
mkdir -p "${OUT_APP}/Contents/Resources/HALSupport"

EXEC_BIN="${BIN_DIR}/FineTune"
if [[ ! -f "${EXEC_BIN}" ]]; then
    EXEC_BIN="$(find "${CLT_PKG_DIR}/.build" -type f -perm -100 -name "FineTune" ! -path "*/checkouts/*" | head -n 1)"
fi
cp "${EXEC_BIN}" "${OUT_APP}/Contents/MacOS/FineTune"
chmod 755 "${OUT_APP}/Contents/MacOS/FineTune"
install_name_tool -add_rpath "@executable_path/../Frameworks" "${OUT_APP}/Contents/MacOS/FineTune" 2>/dev/null || true

# Embed Sparkle.framework preserving macOS framework symlinks
SPARKLE_FW="$(find "${CLT_PKG_DIR}/.build" -type d -path "*macos-arm64_x86_64/Sparkle.framework" | head -n 1 || true)"
if [[ -z "${SPARKLE_FW}" ]]; then
    SPARKLE_FW="$(find "${CLT_PKG_DIR}/.build" -type d -name "Sparkle.framework" | head -n 1 || true)"
fi
if [[ -n "${SPARKLE_FW}" && -d "${SPARKLE_FW}" ]]; then
    ditto "${SPARKLE_FW}" "${OUT_APP}/Contents/Frameworks/Sparkle.framework"
fi

# Copy SwiftPM resource bundles (e.g. KeyboardShortcuts_KeyboardShortcuts.bundle)
COPIED_BUNDLES=0
shopt -s nullglob
for bundle_path in "${BIN_DIR}"/*.bundle; do
    if [[ -d "${bundle_path}" ]]; then
        cp -a "${bundle_path}" "${OUT_APP}/Contents/Resources/"
        COPIED_BUNDLES=1
    fi
done
shopt -u nullglob
if [[ "${COPIED_BUNDLES}" -eq 0 ]]; then
    while IFS= read -r bundle_path; do
        [[ -n "${bundle_path}" && -d "${bundle_path}" ]] || continue
        bname="$(basename "${bundle_path}")"
        if [[ ! -d "${OUT_APP}/Contents/Resources/${bname}" ]]; then
            cp -a "${bundle_path}" "${OUT_APP}/Contents/Resources/"
        fi
    done < <(find "${CLT_PKG_DIR}/.build" -maxdepth 5 -type d -name "*.bundle" ! -path "*/checkouts/*" ! -path "*.dSYM*" ! -path "*.xcframework*" 2>/dev/null || true)
fi

# Build AppIcon.icns via /usr/bin/iconutil and copy MenuBarIcon.pdf
ICONSET_TMP="${BUILD_DIR}/AppIcon.iconset"
rm -rf "${ICONSET_TMP}"
mkdir -p "${ICONSET_TMP}"
cp "${ROOT_DIR}/FineTune/Assets.xcassets/fineTuneIcon.appiconset/"*.png "${ICONSET_TMP}/"
if /usr/bin/iconutil -c icns "${ICONSET_TMP}" -o "${OUT_APP}/Contents/Resources/AppIcon.icns" 2>/dev/null; then
    true
fi
rm -rf "${ICONSET_TMP}"
cp "${ROOT_DIR}/FineTune/Assets.xcassets/MenuBarIcon.imageset/MenuBarIcon.pdf" "${OUT_APP}/Contents/Resources/MenuBarIcon.pdf"

# Copy Zero-Dot HAL driver & installer resources
cp -a "${HAL_STAGE_DIR}/." "${OUT_APP}/Contents/Resources/HALSupport/"

# Generate complete Contents/Info.plist merging FineTune/Info.plist + bundle metadata
python3 - "${ROOT_DIR}/FineTune/Info.plist" "${OUT_APP}/Contents/Info.plist" << 'PLISTEOF'
import plistlib
import sys

with open(sys.argv[1], "rb") as f:
    info = plistlib.load(f)

defaults = {
    "CFBundleDevelopmentRegion": "en",
    "CFBundleExecutable": "FineTune",
    "CFBundleIconFile": "AppIcon",
    "CFBundleIdentifier": "com.finetuneapp.FineTune",
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleName": "FineTune",
    "CFBundleDisplayName": "FineTune",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": "1.9.0",
    "CFBundleVersion": "1",
    "LSApplicationCategoryType": "public.app-category.utilities",
    "LSMinimumSystemVersion": "15.4",
    "NSHighResolutionCapable": True,
}
for k, v in defaults.items():
    info.setdefault(k, v)

with open(sys.argv[2], "wb") as f:
    plistlib.dump(info, f)
PLISTEOF

# Ad-hoc sign nested frameworks/binaries and the outer .app bundle
if [[ -d "${OUT_APP}/Contents/Frameworks/Sparkle.framework" ]]; then
    codesign --force --deep --sign - "${OUT_APP}/Contents/Frameworks/Sparkle.framework"
fi
codesign --force --deep --sign - "${OUT_APP}"

echo ""
echo "[App Build] Built Dual-Engine FineTune.app (Command Line Tools) -> ${OUT_APP}"
