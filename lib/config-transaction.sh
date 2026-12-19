#!/usr/bin/env bash
# Run each transaction in a standalone script or a subshell.

transaction_begin(){
    if ! exec {transaction_lock}>/run/lock/netkit-config.lock || ! flock -n "$transaction_lock"; then
        error "无法锁定 NetKit 配置，请检查是否有其他管理操作正在运行。"
        return 1
    fi
    transaction_dir=$(mktemp -d) || return 1
    transaction_paths=()
    transaction_units=()
    transaction_enabled=()
    transaction_active=()
    transaction_pending=0
    transaction_reload_units=0
    transaction_reload_ufw=0
    transaction_stop_unit=""
    transaction_runtime_restore=()
    trap 'transaction_finish "$?"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

transaction_save(){
    local path index target
    for path in "$@"; do
        [[ "$path" == /* && "$path" != / ]] || return 1
        index=${#transaction_paths[@]}
        if [[ -e "$path" || -L "$path" ]]; then
            cp -a -- "$path" "$transaction_dir/$index" || return 1
        fi
        transaction_paths+=("$path")
        if [[ -L "$path" ]]; then
            target=$(realpath -m -- "$path") || return 1
            [[ "$target" != "$path" ]] || return 1
            if [[ -f "$target" || ! -e "$target" ]]; then
                transaction_save "$target" || return 1
            fi
        fi
    done
}

transaction_save_service(){
    local unit="$1" enabled active=0
    enabled=$(systemctl is-enabled "$unit" 2>/dev/null) || true
    if systemctl is-active --quiet "$unit"; then active=1; fi
    transaction_units+=("$unit")
    transaction_enabled+=("$enabled")
    transaction_active+=("$active")
}

transaction_save_firewall(){
    command -v ufw >/dev/null 2>&1 || return 0
    local status
    status=$(LC_ALL=C ufw status) || return 1
    [[ "$status" == 'Status: active'* ]] && transaction_reload_ufw=1
    transaction_save /etc/ufw/user.rules /etc/ufw/user6.rules
}

transaction_restore(){
    local index path unit enabled current failed=0
    if [[ -n "$transaction_stop_unit" ]] && systemctl is-active --quiet "$transaction_stop_unit"; then
        systemctl stop "$transaction_stop_unit" || failed=1
    fi
    for index in "${!transaction_units[@]}"; do
        unit=${transaction_units[index]}
        enabled=${transaction_enabled[index]}
        current=$(systemctl is-enabled "$unit" 2>/dev/null) || true
        if [[ "$current" == enabled* && "$enabled" != "$current" ]]; then
            systemctl disable "$unit" || failed=1
        fi
    done
    for index in "${!transaction_paths[@]}"; do
        path=${transaction_paths[index]}
        # Directories in this list are dedicated NetKit configuration directories.
        if ! rm -rf -- "$path"; then
            failed=1
            continue
        fi
        if [[ -e "$transaction_dir/$index" || -L "$transaction_dir/$index" ]]; then
            mkdir -p -- "${path%/*}" && cp -a -- "$transaction_dir/$index" "$path" || failed=1
        fi
    done
    if (( transaction_reload_ufw )); then
        ufw reload >/dev/null || failed=1
    fi
    if (( ${#transaction_runtime_restore[@]} )); then
        "${transaction_runtime_restore[@]}" || failed=1
    fi
    if (( transaction_reload_units )); then
        systemctl daemon-reload || failed=1
    fi
    for index in "${!transaction_units[@]}"; do
        unit=${transaction_units[index]}
        enabled=${transaction_enabled[index]}
        current=$(systemctl is-enabled "$unit" 2>/dev/null) || true
        if [[ "$enabled" != "$current" ]]; then
            case "$enabled" in
                enabled) systemctl enable "$unit" || failed=1 ;;
                enabled-runtime) systemctl enable --runtime "$unit" || failed=1 ;;
            esac
        fi
        if (( transaction_active[index] )); then
            systemctl restart "$unit" && systemctl is-active --quiet "$unit" || failed=1
        fi
    done
    # A restored unit may have started another one as a dependency.
    for (( index=${#transaction_units[@]}-1; index>=0; index-- )); do
        unit=${transaction_units[index]}
        if (( ! transaction_active[index] )) && systemctl is-active --quiet "$unit"; then
            systemctl stop "$unit" || failed=1
        fi
    done
    return "$failed"
}

transaction_finish(){
    local status="$1"
    local index
    trap - EXIT
    trap '' INT TERM
    if (( transaction_pending )); then
        if ! transaction_restore; then
            error "自动回滚未完成，临时副本位于 ${transaction_dir}。"
            for index in "${!transaction_paths[@]}"; do
                printf '  %s -> %s\n' "$index" "${transaction_paths[index]}" >&2
            done
            exit 1
        fi
        warning "操作失败，已恢复原配置和服务状态。"
        (( status != 0 )) || status=1
    fi
    if ! rm -rf -- "$transaction_dir"; then
        warning "无法清理临时副本目录 ${transaction_dir}。"
    fi
    exit "$status"
}
