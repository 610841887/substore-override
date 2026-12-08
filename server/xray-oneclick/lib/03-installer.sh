#!/usr/bin/env bash
# Installer self-deployment: ike shortcut and lib/ sync.

render_installer_shortcut() {
    cat <<EOF
#!/bin/bash
if [[ ! -f "$INSTALLER_PATH" ]]; then
    echo "未找到安装器脚本 $INSTALLER_PATH，请重新上传 install.sh 并执行安装。" >&2
    exit 1
fi
exec bash "$INSTALLER_PATH" "\$@"
EOF
}

installer_owns_shortcut() {
    [[ -f "$1" && ! -L "$1" ]] && render_installer_shortcut | cmp -s - "$1"
}

install_shortcut() {
    local script_source="${IKE_SCRIPT_PATH:-${IKE_INSTALLER_DIR}/install.sh}"
    local source_lib destination_lib tmp_installer tmp_shortcut tmp_lib old_lib module
    local existing legacy_shortcut="${SHORTCUT_PATH%/*}/ike-relay"

    existing="$SHORTCUT_PATH"
    if [[ ! -e "$existing" && ! -L "$existing" ]]; then
        existing="$(command -v "${SHORTCUT_PATH##*/}" || true)"
    fi
    if [[ -n "$existing" ]] && ! installer_owns_shortcut "$existing"; then
        err "[脚本] 快捷命令已被占用: $existing"
        return 1
    fi

    script_source="$(readlink -f "$script_source" 2>/dev/null || printf '%s' "$script_source")"

    mkdir -p "$(dirname "$SHORTCUT_PATH")" "$INSTALLER_DIR" || return 1

    if [[ -d "${IKE_INSTALLER_DIR}/lib" ]]; then
        mkdir -p "${INSTALLER_DIR}/lib" || return 1
        source_lib="$(readlink -f "${IKE_INSTALLER_DIR}/lib" 2>/dev/null || printf '%s' "${IKE_INSTALLER_DIR}/lib")"
        destination_lib="$(readlink -f "${INSTALLER_DIR}/lib" 2>/dev/null || printf '%s' "${INSTALLER_DIR}/lib")"
        if [[ "$source_lib" != "$destination_lib" ]] && ! diff -qr "$source_lib" "$destination_lib" >/dev/null; then
            tmp_lib="$(mktemp -d "${INSTALLER_DIR}/lib.new.XXXXXX")" || return 1
            if ! cp -a "${source_lib}/." "$tmp_lib/"; then
                remove_managed_tree "$tmp_lib" >/dev/null 2>&1 || true
                return 1
            fi
            for module in "$tmp_lib"/*.sh; do
                [[ -f "$module" ]] || continue
                if ! bash -n "$module"; then
                    remove_managed_tree "$tmp_lib" >/dev/null 2>&1 || true
                    return 1
                fi
            done
            old_lib="$(mktemp -d "${INSTALLER_DIR}/lib.old.XXXXXX")" || {
                remove_managed_tree "$tmp_lib" >/dev/null 2>&1 || true
                return 1
            }
            if ! rmdir "$old_lib"; then
                remove_managed_tree "$tmp_lib" >/dev/null 2>&1 || true
                remove_managed_tree "$old_lib" >/dev/null 2>&1 || true
                return 1
            fi
            if ! mv "$destination_lib" "$old_lib"; then
                remove_managed_tree "$tmp_lib" >/dev/null 2>&1 || true
                return 1
            fi
            if ! mv "$tmp_lib" "$destination_lib"; then
                mv "$old_lib" "$destination_lib" >/dev/null 2>&1 || true
                remove_managed_tree "$tmp_lib" >/dev/null 2>&1 || true
                return 1
            fi
            remove_managed_tree "$old_lib" >/dev/null 2>&1 || true
        fi
    fi

    if [[ -f "$script_source" && -r "$script_source" ]]; then
        if [[ "$script_source" != "$INSTALLER_PATH" ]] && ! cmp -s "$script_source" "$INSTALLER_PATH"; then
            tmp_installer="$(mktemp "${INSTALLER_PATH}.tmp.XXXXXX")" || return 1
            cp "$script_source" "$tmp_installer" || {
                rm -f "$tmp_installer"
                return 1
            }
            chmod 755 "$tmp_installer" || {
                rm -f "$tmp_installer"
                return 1
            }
            mv "$tmp_installer" "$INSTALLER_PATH" || {
                rm -f "$tmp_installer"
                return 1
            }
        fi
        chmod +x "$INSTALLER_PATH" || return 1
    else
        tmp_installer="$(mktemp "${INSTALLER_PATH}.tmp.XXXXXX")" || return 1
        if ! download_one_url "$RAW_SCRIPT_URL" "$tmp_installer" ||
            [[ ! -s "$tmp_installer" ]] || ! bash -n "$tmp_installer" ||
            ! chmod 755 "$tmp_installer" || ! mv "$tmp_installer" "$INSTALLER_PATH"; then
            rm -f "$tmp_installer"
            err "[系统] 无法保存当前 ref 的安装器文件。"
            return 1
        fi
    fi

    if installer_owns_shortcut "$SHORTCUT_PATH"; then
        [[ -x "$SHORTCUT_PATH" ]] || chmod 755 "$SHORTCUT_PATH" || return 1
    else
        tmp_shortcut="$(mktemp "${SHORTCUT_PATH}.tmp.XXXXXX")" || return 1
        if ! render_installer_shortcut >"$tmp_shortcut" || ! chmod 755 "$tmp_shortcut" ||
            ! ln -T -- "$tmp_shortcut" "$SHORTCUT_PATH"; then
            rm -f "$tmp_shortcut"
            return 1
        fi
        rm -f "$tmp_shortcut"
    fi
    if [[ "$legacy_shortcut" != "$SHORTCUT_PATH" ]] && installer_owns_shortcut "$legacy_shortcut"; then
        rm -f -- "$legacy_shortcut" || info "[脚本] 旧快捷命令清理失败: $legacy_shortcut"
    fi
}

update_installer_scripts() (
    local stage archive members archive_root candidate status module
    local IKE_INSTALLER_DIR="$INSTALLER_DIR" IKE_SCRIPT_PATH="$INSTALLER_PATH"
    local source_url="https://codeload.github.com/${IKE_REPOSITORY}/tar.gz/${IKE_REF}"

    [[ ! -L "$INSTALLER_DIR" ]] || {
        err "[更新脚本] 安装目录是符号链接，无法安全更新。"
        return 1
    }
    mkdir -p "$(dirname "$INSTALLER_DIR")" || return 1
    stage="$(mktemp -d "${INSTALLER_DIR}.update.XXXXXX")" || return 1
    trap '
        status=$?
        trap - EXIT
        if ((status != 0)) && [[ -d "$stage/previous" ]]; then
            if ! { { [[ ! -e "$INSTALLER_DIR" ]] || mv -- "$INSTALLER_DIR" "$stage/failed"; } &&
                   mv -- "$stage/previous" "$INSTALLER_DIR"; }; then
                err "[更新脚本] 回滚失败，旧版本保存在 $stage/previous"
                exit "$status"
            fi
        fi
        remove_managed_tree "$stage" >/dev/null 2>&1 || true
        exit "$status"
    ' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    archive="$stage/repository.tar.gz"
    info "[更新脚本] 正在从 ${IKE_REPOSITORY} 下载 ${IKE_REF}..."
    if ! download_one_url "$source_url" "$archive" || ! members="$(tar -tzf "$archive")"; then
        err "[更新脚本] 下载失败或压缩包损坏。"
        return 1
    fi
    archive_root="${members%%/*}"
    [[ "$archive_root" =~ ^[A-Za-z0-9_.-]+$ && "$archive_root" != "." && "$archive_root" != ".." ]] || return 1
    candidate="$archive_root${IKE_SUBDIR:+/$IKE_SUBDIR}"
    if ! tar -xzf "$archive" -C "$stage" "$candidate/install.sh" "$candidate/lib"; then
        err "[更新脚本] 仓库缺少安装器或模块。"
        return 1
    fi
    candidate="$stage/$candidate"
    for module in "$candidate/install.sh" "$candidate"/lib/*.sh; do
        [[ -s "$module" ]] && bash -n "$module" || return 1
    done
    # Require a complete archive before publishing and let the new installer check its own module list.
    if ! IKE_LIB_BOOTSTRAPPED= IKE_LIB_RAW_BASE=file:///dev/null bash "$candidate/install.sh" --help >/dev/null; then
        err "[更新脚本] 新版本未通过启动检查。"
        return 1
    fi

    if cmp -s "$candidate/install.sh" "$INSTALLER_PATH" && diff -qr "$candidate/lib" "$INSTALLER_DIR/lib" >/dev/null; then
        install_shortcut || return 1
        ok "[更新脚本] 已经是当前版本。"
        return 0
    fi
    mkdir -p "$INSTALLER_DIR" &&
        mv -- "$INSTALLER_DIR" "$stage/previous" &&
        mv -- "$candidate" "$INSTALLER_DIR" &&
        install_shortcut || return 1
    ok "[更新脚本] 管理脚本更新完成。"
)
