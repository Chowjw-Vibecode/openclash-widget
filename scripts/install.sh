#!/usr/bin/env bash
set -euo pipefail

# 一键安装脚本：
# 1. 若传入已解压的 OpenClashWidget.app 路径，先校验应用包完整性再原子替换并注册小组件；
# 2. 否则从当前仓库源码使用本机 Swift CommandLineTools 编译、运行单元测试并安装。

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="OpenClashWidget"
EXT_NAME="OpenClashWidgetExtension"
BUNDLE_ID="io.github.openclashwidget"
EXT_BUNDLE_ID="io.github.openclashwidget.widget"
INSTALL_DEST="/Applications/${APP_NAME}.app"

verify_app_bundle() {
    local bundle="$1"
    local info_plist="${bundle}/Contents/Info.plist"
    local ext_plist="${bundle}/Contents/PlugIns/${EXT_NAME}.appex/Contents/Info.plist"
    if [[ ! -d "${bundle}" || ! -f "${info_plist}" || ! -x "${bundle}/Contents/MacOS/${APP_NAME}" ]]; then
        echo "Error: '${bundle}' 不是有效的 ${APP_NAME}.app 应用包，已中止安装。" >&2
        return 1
    fi
    local bid exec_name ext_bid proto_ver
    bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${info_plist}" 2>/dev/null || true)"
    exec_name="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "${info_plist}" 2>/dev/null || true)"
    ext_bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${ext_plist}" 2>/dev/null || true)"
    proto_ver="$(/usr/libexec/PlistBuddy -c "Print :OCWInstallProtocolVersion" "${info_plist}" 2>/dev/null || true)"
    if [[ "${bid}" != "${BUNDLE_ID}" || "${exec_name}" != "${APP_NAME}" || "${ext_bid}" != "${EXT_BUNDLE_ID}" ]]; then
        echo "Error: 应用包元数据校验失败（bid=${bid} exec=${exec_name} ext=${ext_bid}），已中止安装。" >&2
        return 1
    fi
    if [[ "${proto_ver}" != "1" ]]; then
        echo "Error: 应用包缺少受支持的安装协议声明（OCWInstallProtocolVersion=${proto_ver}），已中止安装（原有应用未受影响）。" >&2
        return 1
    fi
    codesign --verify --deep --strict "${bundle}"
}

HELPER_DIR="$(mktemp -d /tmp/OpenClashWidgetInstall.XXXXXX)"
trap 'rm -rf "${HELPER_DIR}"' EXIT
SWAP_HELPER="${HELPER_DIR}/swap-helper"

TRUST_LOCAL_APP=false
INPUT_PATH=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --trusted-local-build|--trust-local-app)
            TRUST_LOCAL_APP=true
            shift
            ;;
        *)
            INPUT_PATH="$1"
            shift
            ;;
    esac
done

validate_existing_dest_identity() {
    local dest="$1"
    local expected_bid="$2"
    if [[ ! -e "${dest}" && ! -L "${dest}" ]]; then
        return 0
    fi
    if [[ -L "${dest}" || ! -d "${dest}" ]]; then
        echo "Error: 安装目标路径 '${dest}' 是符号链接或非目录文件，为保护原有文件已拒绝安装。" >&2
        return 1
    fi
    if [[ -L "${dest}/Contents" || ! -d "${dest}/Contents" || -L "${dest}/Contents/MacOS" || ! -d "${dest}/Contents/MacOS" || -L "${dest}/Contents/Info.plist" || ! -f "${dest}/Contents/Info.plist" ]]; then
        echo "Error: 现有目录 '${dest}' 不是标准 macOS 应用包，为防止误删目录内原有文件已中止安装。" >&2
        return 1
    fi
    local exist_bid
    exist_bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${dest}/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "${exist_bid}" != "${expected_bid}" ]]; then
        echo "Error: 现有目录 '${dest}' 的 CFBundleIdentifier ('${exist_bid}') 与 '${expected_bid}' 不匹配，已拒绝替换。" >&2
        return 1
    fi
    return 0
}

# 在执行任何编译、验签或外部辅助程序前，先核验目标路径身份合法性
validate_existing_dest_identity "${INSTALL_DEST}" "${BUNDLE_ID}"

# 独立可信的 Ed25519 发布验签器：直接基于脚本内固定的维护者公钥由系统 CryptoKit 编译生成，绝不信任或调用待替换目录中的旧二进制
compile_standalone_ed25519_verifier() {
    local out_bin="$1"
    local src_swift="${HELPER_DIR}/ed25519_verify.swift"
    if ! /usr/bin/xcrun --find swiftc >/dev/null 2>&1; then
        echo "Error: 独立验证外部发布包 Ed25519 签名需要 Xcode Command Line Tools (xcode-select --install)，已拒绝执行未经核实的二进制。" >&2
        return 1
    fi
    cat > "${src_swift}" << 'SWIFTEOF'
import CryptoKit
import Foundation

let pinnedPublicKeyHex = "00eb9ccbc6538bec54b424011621aa1e8af9c626fd85ea1603bd006e1bcb3b12"

func decodeHex(_ hex: String) -> Data? {
    let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
    guard clean.count % 2 == 0 else { return nil }
    var out = Data(capacity: clean.count / 2)
    var idx = clean.startIndex
    while idx < clean.endIndex {
        let next = clean.index(idx, offsetBy: 2)
        guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
        out.append(b)
        idx = next
    }
    return out
}

guard CommandLine.arguments.count == 4 else { exit(1) }
let assetName = CommandLine.arguments[1].trimmingCharacters(in: .whitespacesAndNewlines)
let shaHex = CommandLine.arguments[2].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
let sigPath = CommandLine.arguments[3]
guard !assetName.isEmpty,
      shaHex.count == 64,
      shaHex.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }),
      let sigText = try? String(contentsOfFile: sigPath, encoding: .utf8),
      let pubData = decodeHex(pinnedPublicKeyHex), pubData.count == 32,
      let sigData = decodeHex(sigText), sigData.count == 64,
      let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData) else {
    exit(1)
}
let message = Data("openclash-widget-release-v1\n\(assetName)\n\(shaHex)".utf8)
exit(pubKey.isValidSignature(sigData, for: message) ? 0 : 1)
SWIFTEOF
    /usr/bin/xcrun swiftc -O "${src_swift}" -o "${out_bin}"
    chmod 700 "${out_bin}"
}

if [[ -z "${INPUT_PATH}" ]]; then
    echo "==> Building from source..."
    SRC_APP="${HELPER_DIR}/${APP_NAME}.app"
    OPENCLASH_WIDGET_OUTPUT_APP="${SRC_APP}" "${ROOT_DIR}/scripts/build_app.sh"
    TRUST_LOCAL_APP=true
elif [[ "${INPUT_PATH}" == *.zip ]]; then
    # 外部预编译发布包：在解压或执行包内任何代码前，先用由系统 CryptoKit 编译的独立验签程序完成 SHA-256 + 固定 Ed25519 公钥验签
    if [[ ! -f "${INPUT_PATH}" || ! -f "${INPUT_PATH}.sha256" || ! -f "${INPUT_PATH}.sig" ]]; then
        echo "Error: 外部预编译安装必须同时提供 .zip、.zip.sha256 与 .zip.sig 文件，已中止安装。" >&2
        exit 1
    fi
    STANDALONE_VERIFIER="${HELPER_DIR}/ed25519-verifier"
    compile_standalone_ed25519_verifier "${STANDALONE_VERIFIER}"

    ZIP_BASENAME="$(basename "${INPUT_PATH}")"
    # 先将三件套拷贝到私有临时目录，对同一份不可变副本完成摘要、验签与解压，杜绝验签与解压间 TOCTOU
    PKG_COPY_DIR="${HELPER_DIR}/pkg"
    mkdir -p "${PKG_COPY_DIR}"
    cp -L "${INPUT_PATH}" "${PKG_COPY_DIR}/${ZIP_BASENAME}"
    cp -L "${INPUT_PATH}.sha256" "${PKG_COPY_DIR}/${ZIP_BASENAME}.sha256"
    cp -L "${INPUT_PATH}.sig" "${PKG_COPY_DIR}/${ZIP_BASENAME}.sig"

    ACTUAL_SHA="$(shasum -a 256 "${PKG_COPY_DIR}/${ZIP_BASENAME}" | awk '{print $1}')"
    EXPECTED_SHA="$(tr -d '\r\n ' < "${PKG_COPY_DIR}/${ZIP_BASENAME}.sha256")"
    if [[ "${ACTUAL_SHA}" != "${EXPECTED_SHA}" ]]; then
        echo "Error: 外部发布包 SHA-256 校验失败，已中止安装。" >&2
        exit 1
    fi
    if ! "${STANDALONE_VERIFIER}" "${ZIP_BASENAME}" "${ACTUAL_SHA}" "${PKG_COPY_DIR}/${ZIP_BASENAME}.sig"; then
        echo "Error: 外部发布包 Ed25519 发布者签名核验失败，已拒绝安装。" >&2
        exit 1
    fi
    UNPACK_DIR="${HELPER_DIR}/unpacked"
    mkdir -p "${UNPACK_DIR}"
    ditto -x -k "${PKG_COPY_DIR}/${ZIP_BASENAME}" "${UNPACK_DIR}"
    SRC_APP="${UNPACK_DIR}/${APP_NAME}.app"
    TRUST_LOCAL_APP=true
else
    SRC_APP="${INPUT_PATH}"
    if [[ "${TRUST_LOCAL_APP}" != true ]]; then
        echo "Error: 拒绝直接安装未经发布者签名核验的外部 .app 目录。请传入含 .sha256/.sig 的发布 .zip，运行无参 ./scripts/install.sh 从源码构建，或显式传入 --trust-local-app 确认信任本地应用包。" >&2
        exit 1
    fi
fi

if [[ ! -d "${SRC_APP}" || ! -f "${SRC_APP}/Contents/Info.plist" || ! -x "${SRC_APP}/Contents/MacOS/${APP_NAME}" ]]; then
    echo "Error: '${SRC_APP}' 不是有效的 ${APP_NAME}.app 应用包，已中止安装。" >&2
    exit 1
fi

SRC_REAL="$(cd "${SRC_APP}" && pwd -P)"
DEST_REAL="${INSTALL_DEST}"
if [[ -d "${INSTALL_DEST}" ]]; then
    DEST_REAL="$(cd "${INSTALL_DEST}" && pwd -P)"
fi

# 在执行任何待安装包二进制、加锁或停服务之前，先在独立临时目录清除扩展属性并完成完整元数据 + 代码签名核验
VERIFIED_APP="${HELPER_DIR}/verified.app"
if [[ "${SRC_REAL}" != "${DEST_REAL}" ]]; then
    cp -R "${SRC_APP}" "${VERIFIED_APP}"
    xattr -cr "${VERIFIED_APP}"
    verify_app_bundle "${VERIFIED_APP}"
else
    # 原地重装在获取安装锁前严格保持只读核验，绝不预先篡改原应用扩展属性
    verify_app_bundle "${INSTALL_DEST}"
    VERIFIED_APP="${INSTALL_DEST}"
fi

cp "${VERIFIED_APP}/Contents/MacOS/${APP_NAME}" "${SWAP_HELPER}"
chmod 700 "${SWAP_HELPER}"

LOCKED_RUNNER="${HELPER_DIR}/locked_install.sh"
cat > "${LOCKED_RUNNER}" << 'INSTEOF'
#!/usr/bin/env bash
set -euo pipefail

VERIFIED_APP="$1"
SRC_REAL="$2"
DEST_REAL="$3"
SWAP_HELPER="$4"
APP_NAME="$5"
EXT_NAME="$6"
BUNDLE_ID="$7"
EXT_BUNDLE_ID="$8"
INSTALL_DEST="$9"
READY_FILE="${HOME}/Library/Application Support/OpenClashWidget/.ready.json"
HOST_INSTANCE_LOCK="${HOME}/Library/Application Support/OpenClashWidget/.host-instance.lock"
HOST_LOCK_HOLDER_PID=""
LAUNCH_NONCE="install-$$-$(date +%s)"
STAGE_PARENT=""
STAGE_DEST=""
CLEAN_STAGE_ON_PRE_SWAP_ABORT=false
SWAPPED_BACKUP=false
INSTALL_MODE="fresh"
INSTALLED_DEV_INO=""

release_host_instance_lock() {
    { exec 9>&-; } 2>/dev/null || true
    if [[ -n "${HOST_LOCK_HOLDER_PID}" ]]; then
        for _ in 1 2 3 4 5; do
            if ! kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then break; fi
            sleep 0.05
        done
        if kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
            kill -TERM "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
            sleep 0.05
            kill -KILL "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
        fi
        wait "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
        HOST_LOCK_HOLDER_PID=""
    fi
}
cleanup_on_exit() {
    release_host_instance_lock
    if [[ "${CLEAN_STAGE_ON_PRE_SWAP_ABORT}" == true && -n "${STAGE_PARENT}" && -d "${STAGE_PARENT}" ]]; then
        rm -rf "${STAGE_PARENT}" 2>/dev/null || true
    fi
}
trap 'cleanup_on_exit' EXIT

hold_host_instance_lock() {
    local target_exec="${INSTALL_DEST}/Contents/MacOS/${APP_NAME}"
    if [[ -n "${HOST_LOCK_HOLDER_PID}" ]] && kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
        if stop_exact_exec_instances "${target_exec}"; then
            return 0
        fi
        release_host_instance_lock
        return 1
    fi
    local marker_dir
    marker_dir="$(dirname "${SWAP_HELPER}")"
    local marker="${marker_dir}/.host-lock-held.$$"
    local lock_pipe="${marker_dir}/.host-lock-pipe.$$"
    rm -f "${marker}" "${lock_pipe}" 2>/dev/null || true
    mkfifo -m 0600 "${lock_pipe}" || return 1
    mkdir -p "$(dirname "${HOST_INSTANCE_LOCK}")"
    if [[ ! -e "${HOST_INSTANCE_LOCK}" && ! -L "${HOST_INSTANCE_LOCK}" ]]; then
        (umask 077 && : > "${HOST_INSTANCE_LOCK}") 2>/dev/null || true
    fi
    # 原生 --hold-host-flock 启动即关闭继承的 OCW_LOCK_FD，按宿主一致的 O_RDWR 契约持锁并通过 kqueue 同时监听管道 EOF 与父进程 PID 退出（含 SIGKILL 自动释放）
    "${SWAP_HELPER}" --hold-host-flock "${HOST_INSTANCE_LOCK}" 2 "${marker}" "$$" < "${lock_pipe}" >/dev/null 2>&1 &
    HOST_LOCK_HOLDER_PID="$!"
    exec 9>"${lock_pipe}"
    rm -f "${lock_pipe}" 2>/dev/null || true
    for _ in $(seq 1 25); do
        if [[ -s "${marker}" ]]; then
            local marker_line
            marker_line="$(tr -d '\r\n' < "${marker}" 2>/dev/null || true)"
            rm -f "${marker}" 2>/dev/null || true
            local marker_pid="${marker_line%%:*}"
            local marker_tok="${marker_line#*:}"
            if [[ -n "${marker_tok}" && "${marker_tok}" != "${marker_line}" && "${marker_pid}" == "${HOST_LOCK_HOLDER_PID}" ]] && kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null && stop_exact_exec_instances "${target_exec}" && kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
                HOST_LOCK_TOKEN="${marker_tok}"
                return 0
            fi
            release_host_instance_lock
            return 1
        fi
        if ! kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
            break
        fi
        sleep 0.1
    done
    rm -f "${marker}" 2>/dev/null || true
    release_host_instance_lock
    return 1
}

perform_locked_helper_cmd() {
    local op="$1"
    local stage_arg="$2"
    local dest_arg="$3"
    if [[ -z "${HOST_LOCK_HOLDER_PID}" ]] || ! kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
        return 1
    fi
    local res_file
    res_file="$(dirname "${SWAP_HELPER}")/.swap-res.$$.${RANDOM}"
    rm -f "${res_file}" 2>/dev/null || true
    # 直接通过 FD 9 管道通知当前实际持有宿主排他锁的 --hold-host-flock 进程原地执行操作，零 TOCTOU 窗口
    if ! printf '%s\t%s\t%s\t%s\n' "${op}" "${stage_arg}" "${dest_arg}" "${res_file}" >&9 2>/dev/null; then
        rm -f "${res_file}" 2>/dev/null || true
        return 1
    fi
    for _ in $(seq 1 100); do
        if [[ -s "${res_file}" ]]; then
            local status_line
            status_line="$(head -n 1 "${res_file}" 2>/dev/null || true)"
            rm -f "${res_file}" 2>/dev/null || true
            [[ "${status_line}" == "OK" ]] && return 0
            echo "Error: locked ${op} failed: ${status_line}" >&2
            return 1
        fi
        if ! kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
            break
        fi
        sleep 0.05
    done
    # 超时或助手异常：在返回前强制终止并等待持锁助手彻底退出，杜绝超时后迟到交换导致误判与误删旧版备份
    if [[ -n "${HOST_LOCK_HOLDER_PID}" ]] && kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
        kill -9 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
        wait "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
    fi
    release_host_instance_lock
    rm -f "${res_file}" 2>/dev/null || true
    return 1
}

perform_locked_swap() {
    perform_locked_helper_cmd "SWAP" "$1" "$2"
}

perform_locked_fresh_install() {
    perform_locked_helper_cmd "INSTALL_FRESH" "$1" "$2"
}

validate_existing_dest_identity() {
    local dest="$1"
    local expected_bid="$2"
    if [[ ! -e "${dest}" && ! -L "${dest}" ]]; then
        return 0
    fi
    if [[ -L "${dest}" || ! -d "${dest}" ]]; then
        echo "Error: 安装目标路径 '${dest}' 是符号链接或非目录文件，为保护原有文件已拒绝安装。" >&2
        return 1
    fi
    if [[ -L "${dest}/Contents" || ! -d "${dest}/Contents" || -L "${dest}/Contents/MacOS" || ! -d "${dest}/Contents/MacOS" || -L "${dest}/Contents/Info.plist" || ! -f "${dest}/Contents/Info.plist" ]]; then
        echo "Error: 现有目录 '${dest}' 不是标准 macOS 应用包，为防止误删目录内原有文件已中止安装。" >&2
        return 1
    fi
    local exist_bid
    exist_bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${dest}/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "${exist_bid}" != "${expected_bid}" ]]; then
        echo "Error: 现有目录 '${dest}' 的 CFBundleIdentifier ('${exist_bid}') 与 '${expected_bid}' 不匹配，已拒绝替换。" >&2
        return 1
    fi
    return 0
}

verify_app_bundle() {
    local bundle="$1"
    local info_plist="${bundle}/Contents/Info.plist"
    local ext_plist="${bundle}/Contents/PlugIns/${EXT_NAME}.appex/Contents/Info.plist"
    if [[ ! -d "${bundle}" || ! -f "${info_plist}" || ! -x "${bundle}/Contents/MacOS/${APP_NAME}" ]]; then
        return 1
    fi
    local bid exec_name ext_bid proto_ver
    bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${info_plist}" 2>/dev/null || true)"
    exec_name="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "${info_plist}" 2>/dev/null || true)"
    ext_bid="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${ext_plist}" 2>/dev/null || true)"
    proto_ver="$(/usr/libexec/PlistBuddy -c "Print :OCWInstallProtocolVersion" "${info_plist}" 2>/dev/null || true)"
    [[ "${bid}" == "${BUNDLE_ID}" && "${exec_name}" == "${APP_NAME}" && "${ext_bid}" == "${EXT_BUNDLE_ID}" && "${proto_ver}" == "1" ]] || return 1
    codesign --verify --deep --strict "${bundle}"
}

register_widget_extension() {
    local ext_path="${INSTALL_DEST}/Contents/PlugIns/${EXT_NAME}.appex"
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "${INSTALL_DEST}" >/dev/null 2>&1 || true
    pluginkit -a "${ext_path}" >/dev/null 2>&1 || return 1
    pluginkit -e use -i "${EXT_BUNDLE_ID}" >/dev/null 2>&1 || return 1
    pluginkit -m -v -i "${EXT_BUNDLE_ID}" 2>/dev/null | awk -F'\t' 'NF>=4 {print $4}' | grep -Fxq "${ext_path}"
}

list_exact_exec_pids() {
    local target_exec="$1"
    /bin/ps -axo pid=,comm= 2>/dev/null | awk -v target="${target_exec}" '{
        pid = $1
        sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
        if ($0 == target) print pid
    }'
}

is_pid_running_exact_exec() {
    local pid="$1"
    local target_exec="$2"
    [[ "${pid}" =~ ^[0-9]+$ ]] || return 1
    local cur_comm
    cur_comm="$(/bin/ps -p "${pid}" -o comm= 2>/dev/null | sed 's/^[[:space:]]*//')"
    [[ "${cur_comm}" == "${target_exec}" ]]
}

stop_exact_exec_instances() {
    local target_exec="$1"
    local pids pid
    for _ in 1 2 3; do
        pids="$(list_exact_exec_pids "${target_exec}")"
        local has_target=false
        for pid in ${pids}; do
            if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                has_target=true
                kill -TERM "${pid}" 2>/dev/null || true
            fi
        done
        if [[ "${has_target}" != true ]]; then
            return 0
        fi
        for _ in $(seq 1 15); do
            pids="$(list_exact_exec_pids "${target_exec}")"
            local alive=false
            for pid in ${pids}; do
                if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                    alive=true
                fi
            done
            if [[ "${alive}" != true ]]; then
                return 0
            fi
            sleep 0.2
        done
        pids="$(list_exact_exec_pids "${target_exec}")"
        for pid in ${pids}; do
            if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                kill -KILL "${pid}" 2>/dev/null || true
            fi
        done
        sleep 0.1
    done
    pids="$(list_exact_exec_pids "${target_exec}")"
    for pid in ${pids}; do
        if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
            return 1
        fi
    done
    return 0
}

stop_existing_dest_instances() {
    stop_exact_exec_instances "${INSTALL_DEST}/Contents/MacOS/${APP_NAME}"
}

stop_existing_ext_instances() {
    stop_exact_exec_instances "${INSTALL_DEST}/Contents/PlugIns/${EXT_NAME}.appex/Contents/MacOS/${EXT_NAME}" || true
}

stop_launched_instance() {
    local target_exec="${INSTALL_DEST}/Contents/MacOS/${APP_NAME}"
    local pids=""
    local by_arg
    by_arg="$(/usr/bin/pgrep -f -- "--launch-nonce ${LAUNCH_NONCE}" 2>/dev/null || true)"
    if [[ -n "${by_arg}" ]]; then pids="${by_arg}"; fi
    if [[ -f "${READY_FILE}" ]]; then
        local r_nonce r_pid
        r_nonce="$(/usr/bin/plutil -extract nonce raw -o - "${READY_FILE}" 2>/dev/null || true)"
        r_pid="$(/usr/bin/plutil -extract pid raw -o - "${READY_FILE}" 2>/dev/null || true)"
        if [[ "${r_nonce}" == "${LAUNCH_NONCE}" && -n "${r_pid}" ]]; then
            pids="${pids} ${r_pid}"
        fi
    fi
    for pid in ${pids}; do
        if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
            kill -TERM "${pid}" 2>/dev/null || true
        fi
    done
    for _ in $(seq 1 15); do
        local alive=false
        for pid in ${pids}; do
            if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                alive=true
            fi
        done
        if [[ "${alive}" != true ]]; then return 0; fi
        sleep 0.2
    done
    for pid in ${pids}; do
        if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
            kill -KILL "${pid}" 2>/dev/null || true
        fi
    done
    for _ in $(seq 1 10); do
        local alive=false
        for pid in ${pids}; do
            if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                alive=true
            fi
        done
        if [[ "${alive}" != true ]]; then return 0; fi
        sleep 0.1
    done
    return 1
}

restore_old_service() {
    local target_exec="${INSTALL_DEST}/Contents/MacOS/${APP_NAME}"
    local ext_ok=true
    if ! register_widget_extension; then
        ext_ok=false
        echo "Warning: 恢复旧版本时小组件扩展注册未通过路径核验。" >&2
    fi
    local old_proto old_ver restore_nonce pre_pids
    old_proto="$(/usr/libexec/PlistBuddy -c "Print :OCWInstallProtocolVersion" "${INSTALL_DEST}/Contents/Info.plist" 2>/dev/null || true)"
    old_ver="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${INSTALL_DEST}/Contents/Info.plist" 2>/dev/null || true)"
    restore_nonce="restore-$$-$(date +%s)"
    pre_pids=" $(list_exact_exec_pids "${target_exec}" | tr '\n' ' ') "
    rm -f "${READY_FILE}" 2>/dev/null || true
    release_host_instance_lock

    if ! open -n "${INSTALL_DEST}" --args --launch-nonce "${restore_nonce}"; then
        return 1
    fi
    local host_ok=false
    for _ in $(seq 1 16); do
        if [[ "${old_proto}" == "1" && -f "${READY_FILE}" ]]; then
            local r_pid r_ver r_path r_nonce
            r_pid="$(/usr/bin/plutil -extract pid raw -o - "${READY_FILE}" 2>/dev/null || true)"
            r_ver="$(/usr/bin/plutil -extract version raw -o - "${READY_FILE}" 2>/dev/null || true)"
            r_path="$(/usr/bin/plutil -extract bundlePath raw -o - "${READY_FILE}" 2>/dev/null || true)"
            r_nonce="$(/usr/bin/plutil -extract nonce raw -o - "${READY_FILE}" 2>/dev/null || true)"
            if [[ -n "${r_pid}" && "${r_ver}" == "${old_ver}" && "${r_path}" == "${INSTALL_DEST}" && "${r_nonce}" == "${restore_nonce}" ]] && is_pid_running_exact_exec "${r_pid}" "${target_exec}"; then
                sleep 0.5
                if is_pid_running_exact_exec "${r_pid}" "${target_exec}"; then host_ok=true; break; fi
            fi
        elif [[ "${old_proto}" != "1" ]]; then
            local cur_pids
            cur_pids="$(list_exact_exec_pids "${target_exec}")"
            for p in ${cur_pids}; do
                if [[ "${pre_pids}" != *" ${p} "* ]] && is_pid_running_exact_exec "${p}" "${target_exec}"; then
                    sleep 0.5
                    if is_pid_running_exact_exec "${p}" "${target_exec}"; then host_ok=true; break 2; fi
                fi
            done
        fi
        sleep 0.5
    done
    if [[ "${host_ok}" != true ]]; then
        return 1
    fi
    if [[ "${ext_ok}" != true ]]; then
        return 2
    fi
    return 0
}

# 停机前先校验 .ready.json 路径非目录且父目录可写，避免原地重装停服后无法写入就绪标记
READY_DIR="$(dirname "${READY_FILE}")"
mkdir -p "${READY_DIR}"
if [[ -d "${READY_FILE}" ]]; then
    echo "Error: 就绪标记路径 '${READY_FILE}' 被目录占据，已中止安装（原有应用未受影响）。" >&2
    exit 1
fi
if ! (touch "${READY_DIR}/.ready-write-probe-$$" && rm -f "${READY_DIR}/.ready-write-probe-$$"); then
    echo "Error: 目录 '${READY_DIR}' 不可写，已中止安装（原有应用未受影响）。" >&2
    exit 1
fi

echo "==> Installing verified app into ${INSTALL_DEST}..."
# 在安装排他锁内再次核验目标目录的文件类型、结构与 CFBundleIdentifier，并明确区分首次安装 / 原地重装 / 升级换包三种模式
validate_existing_dest_identity "${INSTALL_DEST}" "${BUNDLE_ID}"
if [[ ! -e "${INSTALL_DEST}" && ! -L "${INSTALL_DEST}" ]]; then
    INSTALL_MODE="fresh"
elif [[ "${SRC_REAL}" == "${DEST_REAL}" ]]; then
    INSTALL_MODE="inplace"
else
    INSTALL_MODE="upgrade"
fi

PRE_DEST_INO=""
PRE_STAGE_INO=""
PRE_OLD_VER=""

if [[ "${INSTALL_MODE}" != "inplace" ]]; then
    DEST_PARENT="$(dirname "${INSTALL_DEST}")"
    STAGE_PARENT="$(mktemp -d "${DEST_PARENT}/.${APP_NAME}.stage.XXXXXXXX")"
    CLEAN_STAGE_ON_PRE_SWAP_ABORT=true
    STAGE_DEST="${STAGE_PARENT}/${APP_NAME}.app"
    cp -R "${VERIFIED_APP}" "${STAGE_DEST}"
    xattr -cr "${STAGE_DEST}"
    verify_app_bundle "${STAGE_DEST}"
    EXPECTED_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${STAGE_DEST}/Contents/Info.plist" 2>/dev/null || true)"
    STAGE_DEV_INO="$(stat -f '%d:%i' "${STAGE_DEST}" 2>/dev/null || true)"

    if [[ "${INSTALL_MODE}" == "upgrade" ]]; then
        PRE_OLD_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${INSTALL_DEST}/Contents/Info.plist" 2>/dev/null || true)"
        PRE_DEST_INO="$(stat -f '%d:%i' "${INSTALL_DEST}" 2>/dev/null || true)"
        PRE_STAGE_INO="${STAGE_DEV_INO}"
        if [[ -z "${PRE_DEST_INO}" || -z "${PRE_STAGE_INO}" || "${PRE_DEST_INO}" == "${PRE_STAGE_INO}" ]]; then
            rm -rf "${STAGE_PARENT}"
            echo "Error: 无法获取升级前应用目录身份，已中止安装（原有应用未受影响）。" >&2
            exit 1
        fi
        if ! stop_existing_dest_instances; then
            rm -rf "${STAGE_PARENT}"
            echo "Error: 无法停止现有 ${APP_NAME} 实例，已中止安装（安装目录未修改，原有应用保持原状）。" >&2
            exit 1
        fi
        if ! hold_host_instance_lock; then
            rm -rf "${STAGE_PARENT}"
            echo "Error: 无法获取单实例宿主交接锁（可能存在其他位置运行的宿主或锁权限不可写），安装目录未修改，正在尝试重新拉起原有应用..." >&2
            if [[ -d "${INSTALL_DEST}/Contents" ]] && restore_old_service; then
                echo "==> 安装目录保持原状，原有应用已重新恢复运行。" >&2
            else
                echo "Error: 安装目录保持原状，但先前已停止原有宿主且自动拉起失败，请检查 ${HOST_INSTANCE_LOCK} 权限后手动启动 ${INSTALL_DEST}。" >&2
            fi
            exit 1
        fi
        stop_existing_ext_instances
        pluginkit -r "${INSTALL_DEST}/Contents/PlugIns/${EXT_NAME}.appex" 2>/dev/null || true
        rm -f "${READY_FILE}" 2>/dev/null || true

        SWAP_EXIT_OK=false
        CLEAN_STAGE_ON_PRE_SWAP_ABORT=false
        if perform_locked_swap "${STAGE_DEST}" "${INSTALL_DEST}"; then
            SWAP_EXIT_OK=true
        fi
        CUR_DEST_INO="$(stat -f '%d:%i' "${INSTALL_DEST}" 2>/dev/null || true)"
        CUR_STAGE_INO="$(stat -f '%d:%i' "${STAGE_DEST}" 2>/dev/null || true)"

        if [[ "${SWAP_EXIT_OK}" != true || "${CUR_DEST_INO}" != "${PRE_STAGE_INO}" || "${CUR_STAGE_INO}" != "${PRE_DEST_INO}" ]]; then
            if [[ "${CUR_DEST_INO}" == "${PRE_DEST_INO}" && "${CUR_STAGE_INO}" == "${PRE_STAGE_INO}" ]]; then
                # 内核确认交换未发生：旧版仍完整留在 INSTALL_DEST，暂存目录仅为新版副本，可安全清理并恢复旧版运行
                rm -rf "${STAGE_PARENT}"
                echo "Error: 原子替换 ${INSTALL_DEST} 未发生，正在恢复原有应用..." >&2
                if [[ -d "${INSTALL_DEST}/Contents" ]] && restore_old_service; then
                    echo "==> 原有应用已恢复运行并完成身份核验。" >&2
                else
                    echo "Error: 恢复原有应用失败，请手动启动 ${INSTALL_DEST}。" >&2
                fi
                exit 1
            elif [[ "${CUR_DEST_INO}" == "${PRE_STAGE_INO}" && "${CUR_STAGE_INO}" == "${PRE_DEST_INO}" ]]; then
                # 内核交换已经发生但助手进程异常退出：旧版唯一备份位于 STAGE_DEST，严禁直接删除 STAGE_PARENT！
                # 无论回滚助手退出码如何，均回读两侧目录身份判定实际落位
                echo "Error: 交换助手在完成目录交换后异常退出，正在重新确认宿主锁并尝试回滚旧版备份..." >&2
                if hold_host_instance_lock; then
                    perform_locked_swap "${STAGE_DEST}" "${INSTALL_DEST}" >/dev/null 2>&1 || true
                fi
                RB_DEST_INO="$(stat -f '%d:%i' "${INSTALL_DEST}" 2>/dev/null || true)"
                RB_STAGE_INO="$(stat -f '%d:%i' "${STAGE_DEST}" 2>/dev/null || true)"
                RB_DEST_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${INSTALL_DEST}/Contents/Info.plist" 2>/dev/null || true)"
                if [[ "${RB_DEST_INO}" == "${PRE_DEST_INO}" && "${RB_STAGE_INO}" == "${PRE_STAGE_INO}" && "${RB_DEST_VER}" == "${PRE_OLD_VER}" && -d "${INSTALL_DEST}/Contents" ]]; then
                    if restore_old_service; then
                        rm -rf "${STAGE_PARENT}"
                        echo "==> 已安全换回原有版本 v${PRE_OLD_VER} 并完成运行核验。" >&2
                    else
                        echo "Error: 原有版本 v${PRE_OLD_VER} 已换回正式目录 ${INSTALL_DEST}，但自动拉起核验未通过（暂存目录 ${STAGE_DEST} 内为本次未启用的新版副本，已保留现场），请手动启动 ${INSTALL_DEST}。" >&2
                    fi
                elif [[ "${RB_DEST_INO}" == "${PRE_STAGE_INO}" && "${RB_STAGE_INO}" == "${PRE_DEST_INO}" ]]; then
                    echo "Error: 回滚交换未发生，旧版唯一备份仍完整保留于 ${STAGE_DEST}（正式目录当前为新版），请人工检查。" >&2
                else
                    echo "Error: 回滚交换后目录身份不确定（dest=${RB_DEST_INO} stage=${RB_STAGE_INO}），已保留暂存目录 ${STAGE_DEST} 供核查。" >&2
                fi
                exit 1
            else
                echo "Error: 原子替换后目录身份不确定（dest=${CUR_DEST_INO} stage=${CUR_STAGE_INO}），已保留现场与备份于 ${STAGE_DEST}。" >&2
                exit 1
            fi
        fi
        SWAPPED_BACKUP=true
    else
        # 首次安装：移动前记录暂存包 dev:ino 并锁死宿主单实例锁防止外部并发拉起；无论助手退出码如何均回读两侧目录身份区分未落位、已落位与身份不确定
        if [[ -z "${STAGE_DEV_INO}" ]]; then
            rm -rf "${STAGE_PARENT}"
            echo "Error: 无法读取首次安装暂存目录身份，已中止安装。" >&2
            exit 1
        fi
        if ! hold_host_instance_lock; then
            rm -rf "${STAGE_PARENT}"
            echo "Error: 检测到已有宿主实例占用单实例锁或锁路径异常，已中止首次安装。" >&2
            exit 1
        fi
        rm -f "${READY_FILE}" 2>/dev/null || true
        FRESH_EXIT_OK=false
        CLEAN_STAGE_ON_PRE_SWAP_ABORT=false
        if perform_locked_fresh_install "${STAGE_DEST}" "${INSTALL_DEST}"; then
            FRESH_EXIT_OK=true
        fi
        POST_MOVE_INO="$(stat -f '%d:%i' "${INSTALL_DEST}" 2>/dev/null || true)"
        CUR_STAGE_INO="$(stat -f '%d:%i' "${STAGE_DEST}" 2>/dev/null || true)"

        if [[ "${POST_MOVE_INO}" == "${STAGE_DEV_INO}" && -z "${CUR_STAGE_INO}" && ! -e "${STAGE_DEST}" && ! -L "${STAGE_DEST}" ]]; then
            if [[ "${FRESH_EXIT_OK}" != true ]]; then
                echo "Warning: 安装助手在独占落位完成后异常退出，正在核实 ${INSTALL_DEST} 包完整性并继续执行启动就绪核验..." >&2
                if ! verify_app_bundle "${INSTALL_DEST}"; then
                    echo "Error: ${INSTALL_DEST} 包完整性校验未通过，保留现场供人工核查。" >&2
                    exit 1
                fi
            fi
            INSTALLED_DEV_INO="${STAGE_DEV_INO}"
        elif [[ "${CUR_STAGE_INO}" == "${STAGE_DEV_INO}" && "${POST_MOVE_INO}" != "${STAGE_DEV_INO}" ]]; then
            rm -rf "${STAGE_PARENT}"
            echo "Error: 首次安装独占写入 ${INSTALL_DEST} 未发生（目标路径可能在安装期间已被占用，现场未覆盖）。" >&2
            exit 1
        else
            echo "Error: 首次安装落位后目录身份不确定（expected=${STAGE_DEV_INO} dest=${POST_MOVE_INO} stage=${CUR_STAGE_INO}），已保留暂存目录 ${STAGE_PARENT} 供核查。" >&2
            exit 1
        fi
    fi
else
    echo "==> Source app is already in ${INSTALL_DEST}, verified before stopping services."
    EXPECTED_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${INSTALL_DEST}/Contents/Info.plist" 2>/dev/null || true)"
    if ! stop_existing_dest_instances; then
        echo "Error: 无法停止现有 ${APP_NAME} 实例，已中止原地重装（安装目录未修改，原有应用保持原状）。" >&2
        exit 1
    fi
    if ! hold_host_instance_lock; then
        echo "Error: 无法获取单实例宿主交接锁，安装目录未修改，正在尝试重新拉起原有应用..." >&2
        if [[ -d "${INSTALL_DEST}/Contents" ]] && restore_old_service; then
            echo "==> 安装目录保持原状，原有应用已重新恢复运行。" >&2
        else
            echo "Error: 安装目录保持原状，但先前已停止原有宿主且自动拉起失败，请检查 ${HOST_INSTANCE_LOCK} 权限后手动启动 ${INSTALL_DEST}。" >&2
        fi
        exit 1
    fi
    stop_existing_ext_instances
    pluginkit -r "${INSTALL_DEST}/Contents/PlugIns/${EXT_NAME}.appex" 2>/dev/null || true
    rm -f "${READY_FILE}" 2>/dev/null || true
fi

EXT_REGISTERED=false
if register_widget_extension; then
    EXT_REGISTERED=true
else
    echo "Warning: WidgetKit 扩展注册核验失败。" >&2
fi

sleep 1
release_host_instance_lock
STARTED=false
TARGET_HOST_EXEC="${INSTALL_DEST}/Contents/MacOS/${APP_NAME}"
if open -n "${INSTALL_DEST}" --args --launch-nonce "${LAUNCH_NONCE}"; then
    for _ in $(seq 1 16); do
        if [[ -f "${READY_FILE}" ]]; then
            NEW_PID="$(/usr/bin/plutil -extract pid raw -o - "${READY_FILE}" 2>/dev/null || true)"
            NEW_VER="$(/usr/bin/plutil -extract version raw -o - "${READY_FILE}" 2>/dev/null || true)"
            NEW_PATH="$(/usr/bin/plutil -extract bundlePath raw -o - "${READY_FILE}" 2>/dev/null || true)"
            NEW_NONCE="$(/usr/bin/plutil -extract nonce raw -o - "${READY_FILE}" 2>/dev/null || true)"
            if [[ -n "${NEW_PID}" && "${NEW_VER}" == "${EXPECTED_VER}" && "${NEW_PATH}" == "${INSTALL_DEST}" && "${NEW_NONCE}" == "${LAUNCH_NONCE}" ]] && is_pid_running_exact_exec "${NEW_PID}" "${TARGET_HOST_EXEC}"; then
                sleep 0.5
                if is_pid_running_exact_exec "${NEW_PID}" "${TARGET_HOST_EXEC}"; then
                    STARTED=true
                    break
                fi
            fi
        fi
        sleep 0.5
    done
fi

if [[ "${STARTED}" != true ]]; then
    echo "Error: ${APP_NAME} v${EXPECTED_VER} 启动就绪校验失败（8 秒内未收到本次启动的就绪确认）。" >&2
    if ! stop_launched_instance || ! stop_existing_dest_instances || ! hold_host_instance_lock; then
        if [[ "${INSTALL_MODE}" == "upgrade" && -n "${STAGE_DEST}" ]]; then
            echo "Error: 存在同路径宿主未退出或无法重新获取宿主交接锁，禁止回滚覆盖，已保留旧版备份于 ${STAGE_DEST}" >&2
        else
            echo "Error: 存在同路径宿主未退出或无法重新获取宿主交接锁，禁止自动清理，请手动检查 ${INSTALL_DEST}。" >&2
        fi
        exit 1
    fi
    stop_existing_ext_instances
    case "${INSTALL_MODE}" in
        upgrade)
            if [[ "${SWAPPED_BACKUP}" == true && -d "${STAGE_DEST}" ]]; then
                perform_locked_swap "${STAGE_DEST}" "${INSTALL_DEST}" >/dev/null 2>&1 || true
                RB_DEST_INO="$(stat -f '%d:%i' "${INSTALL_DEST}" 2>/dev/null || true)"
                RB_STAGE_INO="$(stat -f '%d:%i' "${STAGE_DEST}" 2>/dev/null || true)"
                RB_DEST_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${INSTALL_DEST}/Contents/Info.plist" 2>/dev/null || true)"
                if [[ "${RB_DEST_INO}" == "${PRE_DEST_INO}" && "${RB_STAGE_INO}" == "${PRE_STAGE_INO}" && "${RB_DEST_VER}" == "${PRE_OLD_VER}" && -d "${INSTALL_DEST}/Contents" ]]; then
                    if restore_old_service; then
                        rm -rf "${STAGE_PARENT}"
                        echo "==> 已自动原子回滚并核验旧版本宿主与扩展恢复运行。" >&2
                    else
                        echo "Error: 原有版本 v${PRE_OLD_VER} 已换回正式目录 ${INSTALL_DEST}，但宿主或扩展自动恢复校验未完整通过（暂存目录 ${STAGE_DEST} 内为本次未启用的新版副本，已保留现场），请手动启动 ${INSTALL_DEST}。" >&2
                    fi
                elif [[ "${RB_DEST_INO}" == "${PRE_STAGE_INO}" && "${RB_STAGE_INO}" == "${PRE_DEST_INO}" ]]; then
                    echo "Error: 回滚交换未发生，旧版唯一备份仍完整保留于 ${STAGE_DEST}（正式目录当前为新版），请人工检查。" >&2
                else
                    echo "Error: 回滚交换后目录身份不确定（dest=${RB_DEST_INO} stage=${RB_STAGE_INO}），已保留暂存目录 ${STAGE_DEST} 供核查。" >&2
                fi
            fi
            ;;
        inplace)
            if [[ -d "${INSTALL_DEST}/Contents" ]] && restore_old_service; then
                echo "==> 原地重装未通过本次启动就绪核验，已重新拉起当前应用并完成运行校验。" >&2
            else
                echo "Error: 原地重装未就绪且重新拉起失败，请手动检查 ${INSTALL_DEST}。" >&2
            fi
            ;;
        fresh)
            # 仅由仍持锁的助手核验、移走并删除首装包。助手异常时不从脚本补做清理。
            if perform_locked_helper_cmd "CLEANUP_FRESH:${INSTALLED_DEV_INO}" "${STAGE_DEST}" "${INSTALL_DEST}"; then
                echo "Error: 首次安装未通过启动就绪核验，已清理未就绪的新安装目录 ${INSTALL_DEST}（此前无旧版本可恢复）。" >&2
            else
                echo "Warning: 无法确认首装清理结果，请检查 ${INSTALL_DEST} 与 ${STAGE_PARENT}。" >&2
            fi
            ;;
    esac
    exit 1
fi

if [[ "${EXT_REGISTERED}" != true ]]; then
    if [[ "${INSTALL_MODE}" == "upgrade" && -n "${STAGE_DEST}" && -d "${STAGE_DEST}" ]]; then
        echo "Error: ${APP_NAME} v${EXPECTED_VER} 主程序已启动，但小组件扩展注册未通过校验，已保留旧版本备份于 ${STAGE_DEST}" >&2
    else
        [[ -n "${STAGE_PARENT}" && -d "${STAGE_PARENT}" ]] && rm -rf "${STAGE_PARENT}"
        echo "Error: ${APP_NAME} v${EXPECTED_VER} 主程序已启动，但小组件扩展注册未通过校验（模式：${INSTALL_MODE}）。" >&2
    fi
    exit 1
fi

if [[ -n "${STAGE_PARENT}" && -d "${STAGE_PARENT}" ]]; then
    rm -rf "${STAGE_PARENT}"
fi

echo "==> OpenClashWidget v${EXPECTED_VER} 已启动并完成就绪与扩展注册核验！"
echo "    1. 点击顶部菜单栏状态图标进入设置（如有 Secret 请填入）。"
echo "    2. 在桌面空白处右键 → 「编辑小组件」 → 搜索 OpenClash 添加原生桌面小组件。"
INSTEOF
chmod 700 "${LOCKED_RUNNER}"

INSTALL_LOCK_PATH="$(dirname "${INSTALL_DEST}")/.OpenClashWidget.install.lock"
set +e
"${SWAP_HELPER}" --with-flock "${INSTALL_LOCK_PATH}" 15 \
    /bin/bash "${LOCKED_RUNNER}" \
    "${VERIFIED_APP}" \
    "${SRC_REAL}" \
    "${DEST_REAL}" \
    "${SWAP_HELPER}" \
    "${APP_NAME}" \
    "${EXT_NAME}" \
    "${BUNDLE_ID}" \
    "${EXT_BUNDLE_ID}" \
    "${INSTALL_DEST}"
RC=$?
set -e
if [[ "${RC}" -eq 75 ]]; then
    echo "Error: 已有另一安装/更新任务正在运行（flock 忙），请稍后重试。" >&2
elif [[ "${RC}" -eq 77 ]]; then
    echo "Error: 当前用户无权访问安装锁文件 '${INSTALL_LOCK_PATH}' 或锁目标异常，请检查目标目录权限。" >&2
fi
exit "${RC}"
