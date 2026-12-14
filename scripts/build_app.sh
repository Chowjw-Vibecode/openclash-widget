#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="OpenClashWidget"
EXT_NAME="OpenClashWidgetExtension"
BUNDLE_ID="io.github.openclashwidget"
EXT_BUNDLE_ID="io.github.openclashwidget.widget"
VERSION="1.2.8"
BUILD_VERSION="7"

BUILD_DIR="$(mktemp -d /tmp/OpenClashWidgetBuild.XXXXXX)"
trap 'rm -rf "${BUILD_DIR}"' EXIT
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
EXT_BUNDLE="${APP_BUNDLE}/Contents/PlugIns/${EXT_NAME}.appex"
INSTALL_DEST="/Applications/${APP_NAME}.app"
EXT_ENTITLEMENTS="${BUILD_DIR}/WidgetExtension.entitlements"
ICON_PATH="${ROOT_DIR}/assets/AppIcon.icns"

DO_INSTALL=false
DO_ZIP=false
for arg in "$@"; do
    case "${arg}" in
        --install) DO_INSTALL=true ;;
        --zip) DO_ZIP=true ;;
    esac
done

echo "==> Building ${APP_NAME} & ${EXT_NAME} (release)..."
cd "${ROOT_DIR}"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="${BIN_DIR}/${APP_NAME}"
EXT_BIN="${BIN_DIR}/${EXT_NAME}"
TEST_BIN="${BIN_DIR}/OpenClashWidgetTests"

if [[ ! -f "${APP_BIN}" || ! -f "${EXT_BIN}" ]]; then
    echo "Error: compiled binaries not found in ${BIN_DIR}" >&2
    exit 1
fi

if [[ ! -x "${TEST_BIN}" ]]; then
    echo "Error: unit test binary OpenClashWidgetTests not found or not executable in ${BIN_DIR}" >&2
    exit 1
fi
echo "==> Running unit tests..."
"${TEST_BIN}"

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources" "${APP_BUNDLE}/Contents/PlugIns"
cp "${APP_BIN}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

if [[ -f "${ICON_PATH}" ]]; then
    cp "${ICON_PATH}" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi

cat > "${APP_BUNDLE}/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_VERSION}</string>
    <key>OCWInstallProtocolVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Editor</string>
            <key>CFBundleURLName</key>
            <string>${BUNDLE_ID}.url</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>openclashwidget</string>
            </array>
        </dict>
    </array>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
EOF

echo "==> Assembling ${EXT_BUNDLE}..."
mkdir -p "${EXT_BUNDLE}/Contents/MacOS" "${EXT_BUNDLE}/Contents/Resources"
cp "${EXT_BIN}" "${EXT_BUNDLE}/Contents/MacOS/${EXT_NAME}"
chmod +x "${EXT_BUNDLE}/Contents/MacOS/${EXT_NAME}"

cat > "${EXT_BUNDLE}/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>OpenClash 小组件</string>
    <key>CFBundleExecutable</key>
    <string>${EXT_NAME}</string>
    <key>CFBundleIdentifier</key>
    <string>${EXT_BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${EXT_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>XPC!</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_VERSION}</string>
    <key>OCWInstallProtocolVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSExtension</key>
    <dict>
        <key>NSExtensionPointIdentifier</key>
        <string>com.apple.widgetkit-extension</string>
    </dict>
</dict>
</plist>
EOF

cat > "${EXT_ENTITLEMENTS}" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <true/>
    <key>com.apple.security.temporary-exception.files.home-relative-path.read-only</key>
    <array>
        <string>/Library/Application Support/OpenClashWidget/WidgetShared/</string>
    </array>
</dict>
</plist>
EOF

verify_app_bundle() {
    local bundle="$1"
    local info_plist="${bundle}/Contents/Info.plist"
    local ext_plist="${bundle}/Contents/PlugIns/${EXT_NAME}.appex/Contents/Info.plist"
    if [[ ! -d "${bundle}" || ! -f "${info_plist}" || ! -x "${bundle}/Contents/MacOS/${APP_NAME}" ]]; then
        echo "Error: invalid app bundle structure at ${bundle}" >&2
        return 1
    fi
    local bid exec_name ext_bid proto_ver
    bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${info_plist}" 2>/dev/null || true)"
    exec_name="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "${info_plist}" 2>/dev/null || true)"
    ext_bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${ext_plist}" 2>/dev/null || true)"
    proto_ver="$(/usr/libexec/PlistBuddy -c "Print :OCWInstallProtocolVersion" "${info_plist}" 2>/dev/null || true)"
    if [[ "${bid}" != "${BUNDLE_ID}" || "${exec_name}" != "${APP_NAME}" || "${ext_bid}" != "${EXT_BUNDLE_ID}" || "${proto_ver}" != "1" ]]; then
        echo "Error: bundle metadata mismatch (bid=${bid} exec=${exec_name} ext=${ext_bid} proto=${proto_ver})" >&2
        return 1
    fi
    codesign --verify --deep --strict "${bundle}"
}

echo "==> Clearing extended attributes and signing (ad-hoc)..."
xattr -cr "${APP_BUNDLE}"
codesign --force --sign - --entitlements "${EXT_ENTITLEMENTS}" "${EXT_BUNDLE}"
codesign --force --sign - "${APP_BUNDLE}"
verify_app_bundle "${APP_BUNDLE}"

if [[ "${DO_ZIP}" == true ]]; then
    if [[ -L "${ROOT_DIR}/dist" ]] || ([[ -e "${ROOT_DIR}/dist" ]] && [[ ! -d "${ROOT_DIR}/dist" ]]); then
        echo "Error: release directory '${ROOT_DIR}/dist' must not be a symlink or non-directory" >&2
        exit 1
    fi
    mkdir -p "${ROOT_DIR}/dist"
    if [[ -L "${ROOT_DIR}/dist/.batches" ]] || ([[ -e "${ROOT_DIR}/dist/.batches" ]] && [[ ! -d "${ROOT_DIR}/dist/.batches" ]]); then
        echo "Error: release batches directory '${ROOT_DIR}/dist/.batches' must not be a symlink or non-directory" >&2
        exit 1
    fi
    ARCH="$(uname -m)"
    ZIP_NAME="${APP_NAME}-${VERSION}-macos-${ARCH}.zip"
    ZIP_PATH="${ROOT_DIR}/dist/${ZIP_NAME}"

    REL_STAGE="${BUILD_DIR}/release-stage"
    mkdir -p "${REL_STAGE}"
    STAGE_ZIP="${REL_STAGE}/${ZIP_NAME}"
    STAGE_SHA="${REL_STAGE}/${ZIP_NAME}.sha256"
    STAGE_SIG="${REL_STAGE}/${ZIP_NAME}.sig"

    ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${STAGE_ZIP}"
    SHA_HEX="$(shasum -a 256 "${STAGE_ZIP}" | awk '{print $1}')"
    printf '%s\n' "${SHA_HEX}" > "${STAGE_SHA}"

    RELEASE_SIGNING_KEY="${OPENCLASH_WIDGET_SIGNING_KEY:-${HOME}/.config/openclash-widget/release-ed25519.key}"
    HAS_SIG=false
    if [[ -f "${RELEASE_SIGNING_KEY}" ]]; then
        "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" --sign-release "${RELEASE_SIGNING_KEY}" "${ZIP_NAME}" "${SHA_HEX}" > "${STAGE_SIG}"
        if ! "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" --verify-release "${ZIP_NAME}" "${SHA_HEX}" "${STAGE_SIG}"; then
            echo "Error: generated Ed25519 signature does not match pinned client public key!" >&2
            exit 1
        fi
        HAS_SIG=true
    fi

    # 通过内核 flock 串行发布整套产物：先落盘不可变批次目录，再通过 mv -hf 单调用原子切换符号链接入口，
    # 顶层兼容路径统一经由 current-<ver>-<arch> 符号链接解析，杜绝跨批次混配与残锁
    PUBLISH_SCRIPT="${BUILD_DIR}/publish_dist.sh"
    cat > "${PUBLISH_SCRIPT}" << 'PUBEOF'
#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$1"
APP_BIN="$2"
VERSION="$3"
ARCH="$4"
ZIP_NAME="$5"
SHA_HEX="$6"
STAGE_ZIP="$7"
STAGE_SHA="$8"
STAGE_SIG="$9"
HAS_SIG="${10}"

DIST_DIR="${ROOT_DIR}/dist"
BATCH_NAME="v${VERSION}-${ARCH}-$$-$(date +%s)"
BATCH_DIR="${DIST_DIR}/.batches/${BATCH_NAME}"
CURRENT_REL="current-${VERSION}-${ARCH}"
CURRENT_LINK="${DIST_DIR}/${CURRENT_REL}"
ZIP_PATH="${DIST_DIR}/${ZIP_NAME}"

if [[ -L "${DIST_DIR}" || ! -d "${DIST_DIR}" ]]; then
    echo "Error: release directory '${DIST_DIR}' is a symlink or missing directory" >&2
    exit 1
fi
if [[ -L "${DIST_DIR}/.batches" ]] || ([[ -e "${DIST_DIR}/.batches" ]] && [[ ! -d "${DIST_DIR}/.batches" ]]); then
    echo "Error: release batches directory '${DIST_DIR}/.batches' is a symlink or non-directory" >&2
    exit 1
fi
mkdir -p "${DIST_DIR}/.batches"
if [[ -L "${BATCH_DIR}" ]]; then
    echo "Error: batch directory '${BATCH_DIR}' must not be a symlink" >&2
    exit 1
fi
mkdir -p "${BATCH_DIR}"
cp "${STAGE_ZIP}" "${BATCH_DIR}/${ZIP_NAME}"
cp "${STAGE_SHA}" "${BATCH_DIR}/${ZIP_NAME}.sha256"
if [[ "${HAS_SIG}" == "true" ]]; then
    cp "${STAGE_SIG}" "${BATCH_DIR}/${ZIP_NAME}.sig"
fi

# 切换任何入口前，先在不可变批次目录内完成完整摘要与签名核验
BATCH_SHA="$(shasum -a 256 "${BATCH_DIR}/${ZIP_NAME}" | awk '{print $1}')"
BATCH_STORED_SHA="$(tr -d '\r\n ' < "${BATCH_DIR}/${ZIP_NAME}.sha256")"
if [[ "${BATCH_SHA}" != "${SHA_HEX}" || "${BATCH_STORED_SHA}" != "${SHA_HEX}" ]]; then
    echo "Error: batch ZIP SHA-256 verification failed before switching current link" >&2
    exit 1
fi
if [[ "${HAS_SIG}" == "true" ]]; then
    "${APP_BIN}" --verify-release "${ZIP_NAME}" "${SHA_HEX}" "${BATCH_DIR}/${ZIP_NAME}.sig"
fi

atomic_symlink() {
    local target="$1"
    local dest="$2"
    local tmp="${dest}.tmp-$$"
    rm -f "${tmp}"
    ln -s "${target}" "${tmp}"
    mv -hf "${tmp}" "${dest}"
}

for release_entry in "${CURRENT_LINK}" "${ZIP_PATH}" "${ZIP_PATH}.sha256" "${ZIP_PATH}.sig"; do
    if [[ -e "${release_entry}" && ! -L "${release_entry}" && ! -f "${release_entry}" ]]; then
        echo "Error: unexpected non-file release entry blocking atomic publish: ${release_entry}" >&2
        exit 1
    fi
done

PREV_TARGET="$(readlink "${CURRENT_LINK}" 2>/dev/null || true)"
PREV_ZIP_LINK="$(readlink "${ZIP_PATH}" 2>/dev/null || true)"
PREV_SHA_LINK="$(readlink "${ZIP_PATH}.sha256" 2>/dev/null || true)"
PREV_SIG_LINK="$(readlink "${ZIP_PATH}.sig" 2>/dev/null || true)"
PREV_REG_BACKUP="$(mktemp -d /tmp/OpenClashWidgetDistBackup.XXXXXX)"
if [[ -f "${CURRENT_LINK}" && ! -L "${CURRENT_LINK}" ]]; then
    cp -p "${CURRENT_LINK}" "${PREV_REG_BACKUP}/current"
fi
if [[ -f "${ZIP_PATH}" && ! -L "${ZIP_PATH}" ]]; then
    cp -p "${ZIP_PATH}" "${PREV_REG_BACKUP}/zip"
fi
if [[ -f "${ZIP_PATH}.sha256" && ! -L "${ZIP_PATH}.sha256" ]]; then
    cp -p "${ZIP_PATH}.sha256" "${PREV_REG_BACKUP}/sha"
fi
if [[ -f "${ZIP_PATH}.sig" && ! -L "${ZIP_PATH}.sig" ]]; then
    cp -p "${ZIP_PATH}.sig" "${PREV_REG_BACKUP}/sig"
fi
PUBLISH_COMMITTED=false

rollback_on_exit() {
    if [[ "${PUBLISH_COMMITTED}" == "true" ]]; then
        rm -rf "${PREV_REG_BACKUP}" 2>/dev/null || true
        return 0
    fi
    local rollback_ok=true
    restore_release_entry() {
        local backup_reg="$1"
        local prev_link="$2"
        local dest="$3"
        if [[ -f "${backup_reg}" ]]; then
            if [[ -L "${dest}" || -e "${dest}" ]]; then
                if ! rm -f "${dest}" 2>/dev/null || [[ -L "${dest}" || -e "${dest}" ]]; then
                    rollback_ok=false
                    return 0
                fi
            fi
            if ! cp -p "${backup_reg}" "${dest}" 2>/dev/null || [[ ! -f "${dest}" || -L "${dest}" ]] || ! cmp -s "${backup_reg}" "${dest}"; then
                rollback_ok=false
            fi
        elif [[ -n "${prev_link}" ]]; then
            if ! atomic_symlink "${prev_link}" "${dest}" 2>/dev/null || [[ "$(readlink "${dest}" 2>/dev/null || true)" != "${prev_link}" ]]; then
                rollback_ok=false
            fi
        elif [[ -L "${dest}" || -e "${dest}" ]]; then
            rm -f "${dest}" 2>/dev/null || true
            if [[ -L "${dest}" || -e "${dest}" ]]; then
                rollback_ok=false
            fi
        fi
    }
    restore_release_entry "${PREV_REG_BACKUP}/current" "${PREV_TARGET}" "${CURRENT_LINK}"
    restore_release_entry "${PREV_REG_BACKUP}/zip" "${PREV_ZIP_LINK}" "${ZIP_PATH}"
    restore_release_entry "${PREV_REG_BACKUP}/sha" "${PREV_SHA_LINK}" "${ZIP_PATH}.sha256"
    restore_release_entry "${PREV_REG_BACKUP}/sig" "${PREV_SIG_LINK}" "${ZIP_PATH}.sig"
    if [[ "${rollback_ok}" == "true" ]]; then
        rm -rf "${PREV_REG_BACKUP}" 2>/dev/null || true
    else
        echo "CRITICAL: release rollback incomplete; original backup preserved at: ${PREV_REG_BACKUP}" >&2
    fi
}
trap rollback_on_exit EXIT

# 兼容顶层入口统一指向单一 current-<ver>-<arch> 符号链接，确保三件套随单次 mv -hf 同步切换；
# 任何命令（含回读摘要/验签）失败时由 EXIT trap 统一回滚入口与顶层链接
atomic_symlink ".batches/${BATCH_NAME}" "${CURRENT_LINK}"
atomic_symlink "${CURRENT_REL}/${ZIP_NAME}" "${ZIP_PATH}"
atomic_symlink "${CURRENT_REL}/${ZIP_NAME}.sha256" "${ZIP_PATH}.sha256"
if [[ "${HAS_SIG}" == "true" ]]; then
    atomic_symlink "${CURRENT_REL}/${ZIP_NAME}.sig" "${ZIP_PATH}.sig"
else
    rm -f "${ZIP_PATH}.sig"
fi

# 发布返回成功前强制回读核验：确认入口目标、实际 ZIP 摘要、.sha256 与 .sig 全部一致
READ_TARGET="$(readlink "${CURRENT_LINK}")"
if [[ "${READ_TARGET}" != ".batches/${BATCH_NAME}" ]]; then
    echo "Error: current release symlink mismatch: got '${READ_TARGET}', expected '.batches/${BATCH_NAME}'" >&2
    exit 1
fi
[[ -f "${ZIP_PATH}" && ! -d "${ZIP_PATH}" ]] || { echo "Error: published ZIP path invalid" >&2; exit 1; }
[[ -f "${ZIP_PATH}.sha256" && ! -d "${ZIP_PATH}.sha256" ]] || { echo "Error: published .sha256 path invalid" >&2; exit 1; }
ACTUAL_SHA="$(shasum -a 256 "${ZIP_PATH}" | awk '{print $1}')"
STORED_SHA="$(tr -d '\r\n ' < "${ZIP_PATH}.sha256")"
if [[ "${ACTUAL_SHA}" != "${SHA_HEX}" || "${STORED_SHA}" != "${SHA_HEX}" ]]; then
    echo "Error: published ZIP SHA-256 verification failed (actual=${ACTUAL_SHA} stored=${STORED_SHA} expected=${SHA_HEX})" >&2
    exit 1
fi
if [[ "${HAS_SIG}" == "true" ]]; then
    [[ -f "${ZIP_PATH}.sig" && ! -d "${ZIP_PATH}.sig" ]] || { echo "Error: published .sig path invalid" >&2; exit 1; }
    "${APP_BIN}" --verify-release "${ZIP_NAME}" "${SHA_HEX}" "${ZIP_PATH}.sig"
fi
PUBLISH_COMMITTED=true
PUBEOF
    chmod 700 "${PUBLISH_SCRIPT}"

    "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" --with-flock \
        "${ROOT_DIR}/dist/.publish.flock" 30 \
        /bin/bash "${PUBLISH_SCRIPT}" \
        "${ROOT_DIR}" \
        "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" \
        "${VERSION}" \
        "${ARCH}" \
        "${ZIP_NAME}" \
        "${SHA_HEX}" \
        "${STAGE_ZIP}" \
        "${STAGE_SHA}" \
        "${STAGE_SIG}" \
        "${HAS_SIG}"

    echo "==> Release archive created: ${ZIP_PATH}"
    echo "==> SHA-256 checksum saved: ${ZIP_PATH}.sha256"
    if [[ "${HAS_SIG}" == true ]]; then
        echo "==> Ed25519 signature verified & saved: ${ZIP_PATH}.sig"
    else
        echo "Warning: Ed25519 signing key not found at ${RELEASE_SIGNING_KEY}; removed stale .zip.sig if any." >&2
    fi
fi

if [[ "${DO_INSTALL}" == true ]]; then
    echo "==> Delegating install & startup readiness verification to scripts/install.sh..."
    "${ROOT_DIR}/scripts/install.sh" --trusted-local-build "${APP_BUNDLE}"
fi

if [[ "${DO_INSTALL}" == false && "${DO_ZIP}" == false ]]; then
    if [[ -n "${OPENCLASH_WIDGET_OUTPUT_APP:-}" ]]; then
        OUT_DEST="${OPENCLASH_WIDGET_OUTPUT_APP}"
        OUT_PARENT="$(dirname "${OUT_DEST}")"
        mkdir -p "${OUT_PARENT}"
    else
        mkdir -p "${ROOT_DIR}/build"
        OUT_DEST="${ROOT_DIR}/build/${APP_NAME}.app"
        OUT_PARENT="${ROOT_DIR}/build"
    fi
    # APP_BUNDLE 已在非 FileProvider 的 /tmp 构建目录完成签名与 codesign --strict 校验；
    # 导出到目标目录（可能位于 iCloud Desktop，fileproviderd 会注入 FinderInfo xattr）时直接原子落位，不再在目标目录内重签
    LOCAL_STAGE_PARENT="$(mktemp -d "${OUT_PARENT}/.${APP_NAME}.stage.XXXXXXXX")"
    LOCAL_STAGE="${LOCAL_STAGE_PARENT}/${APP_NAME}.app"
    cp -R "${APP_BUNDLE}" "${LOCAL_STAGE}"
    "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}" --atomic-swap "${LOCAL_STAGE}" "${OUT_DEST}"
    rm -rf "${LOCAL_STAGE_PARENT}"
    echo "==> Built app bundle: ${OUT_DEST}"
fi

echo "==> Done: v${VERSION}"
