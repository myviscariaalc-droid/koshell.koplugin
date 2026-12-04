#!/bin/sh
# Install only the release's listed code files; preserve configuration and chats.
set -eu
mode=install
stage_dir=
backup_dir=
update_started=0

fail() { printf '%s\n' "$*" >&2; exit 1; }
script_dir=$(
    CDPATH= cd -P "$(dirname "$0")"
    pwd
)
if [ "${1:-}" = --restore ]; then
    [ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail "Usage: sh install-plugin-update.sh --restore BACKUP [KOREADER_DIR]"
    mode=restore
    restore_source=$2
    koreader_dir=${3:-/mnt/us/koreader}
else
    [ "$#" -le 1 ] || fail "Usage: sh install-plugin-update.sh [KOREADER_DIR]"
    koreader_dir=${1:-/mnt/us/koreader}
fi
[ -d "$koreader_dir" ] || fail "KOReader directory not found: $koreader_dir"
koreader_dir=$(
    CDPATH= cd -P "$koreader_dir"
    pwd
)
plugin_dir="$koreader_dir/plugins/koshell.koplugin"
[ -f "$plugin_dir/main.lua" ] || fail "Existing KOShell plugin not found: $plugin_dir"
checksum() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$@"
    else
        shasum -a 256 "$@"
    fi
}
command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 \
    || fail "sha256sum or shasum is required to verify this update."
[ -x "$koreader_dir/luajit" ] || fail "KOReader's LuaJIT was not found."
if command -v pidof >/dev/null 2>&1 && pidof luajit koreader >/dev/null 2>&1; then
    fail "Close KOReader before installing; its running modules must not be replaced."
fi

if [ "$mode" = restore ]; then
    [ -f "$restore_source/.koshell-plugin-backup-v2" ] || fail "This is not a KOShell plugin backup v2."
    [ -f "$restore_source/koreader-root" ] || fail "Backup is missing its KOReader path."
    [ "$(cat "$restore_source/koreader-root")" = "$koreader_dir" ] || fail "Backup belongs to a different KOReader directory."
    source_dir="$restore_source/original-plugin"
    file_list="$restore_source/update-files"
    [ -f "$file_list" ] && [ -f "$restore_source/absent-files" ] || fail "Backup is incomplete."
    (
        cd "$restore_source"
        checksum -c ORIGINAL-SHA256SUMS >/dev/null
    ) || fail "Backup checksum verification failed."
else
    source_dir="$script_dir/koshell.koplugin"
    file_list="$script_dir/PLUGIN-UPDATE-FILES"
    [ -f "$file_list" ] && [ -f "$script_dir/PLUGIN-UPDATE-SHA256SUMS" ] || fail "Update manifest is missing."
    (
        cd "$script_dir"
        checksum -c PLUGIN-UPDATE-SHA256SUMS >/dev/null
    ) || fail "Update checksum verification failed."
fi

was_absent() {
    wanted=$1
    while IFS= read -r absent; do
        [ "$wanted" != "$absent" ] || return 0
    done < "$restore_source/absent-files"
    return 1
}

# These obsolete code modules are intentionally absent from this release.
# Keeping their names in the file list makes deletion reversible in the backup.
removed_module() {
    [ "$mode" = install ] || return 1
    case "$1" in koshell/api/images.lua|koshell/api/image_response.lua|koshell/ui/attachments.lua) return 0 ;; esac
    return 1
}

count=0
while IFS= read -r relative || [ -n "$relative" ]; do
    case "$relative" in
        ''|/*|*..*|*[!a-zA-Z0-9_./-]*) fail "Invalid update path: $relative" ;;
    esac
    case "$relative" in
        _meta.lua|main.lua|koshell/core/chat_titles.lua|koshell/core/settings.lua|koshell/core/sessions.lua|koshell/core/util.lua|koshell/core/base64.lua|koshell/core/audit.lua|koshell/core/logger.lua|koshell/bridge/client.lua|koshell/device/exec.lua|koshell/device/web.lua|koshell/device/cover.lua|koshell/api/*.lua|koshell/agent/*.lua|koshell/ui/*.lua) ;;
        assets/fonts/SourceSerif4-Regular.ttf|assets/fonts/SourceSerif4-Semibold.ttf|assets/fonts/OFL-SourceSerif.txt) ;;
        *) fail "Update cannot replace data or configuration: $relative" ;;
    esac
    count=$((count + 1))
    if [ -f "$source_dir/$relative" ]; then
        case "$relative" in
            *.lua) KOSHELL_CHECK_FILE="$source_dir/$relative" "$koreader_dir/luajit" -e 'assert(loadfile(os.getenv("KOSHELL_CHECK_FILE")))' || fail "Lua syntax check failed: $relative" ;;
            *.ttf) KOSHELL_CHECK_FILE="$source_dir/$relative" "$koreader_dir/luajit" -e 'local f = assert(io.open(os.getenv("KOSHELL_CHECK_FILE"), "rb")); local magic = f:read(4); f:close(); assert(magic == "\0\1\0\0", "invalid TrueType font")' || fail "Invalid font file: $relative" ;;
        esac
    elif [ "$mode" = restore ] && was_absent "$relative"; then
        :
    elif removed_module "$relative"; then
        :
    else
        fail "Update is missing: $relative"
    fi
done < "$file_list"
[ "$count" -gt 0 ] || fail "Update file list is empty."

restore_snapshot() {
    while IFS= read -r relative || [ -n "$relative" ]; do
        target="$plugin_dir/$relative"
        if [ -f "$backup_dir/original-plugin/$relative" ]; then
            cp -p "$backup_dir/original-plugin/$relative" "$target" || return 1
        else
            rm -f "$target" || return 1
        fi
    done < "$backup_dir/update-files"
}

cleanup() {
    result=$?
    trap - 0 HUP INT TERM
    if [ "$result" -ne 0 ] && [ "$update_started" -eq 1 ]; then
        if restore_snapshot; then
            printf '%s\n' "Update interrupted; restored the previous plugin." >&2
        else
            printf '%s\n' "Restore failed. Original code is in: $backup_dir" >&2
        fi
    fi
    if [ -n "$stage_dir" ] && [ -d "$stage_dir" ]; then rm -rf "$stage_dir"; fi
    exit "$result"
}
trap cleanup 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

backup_root="$koreader_dir/settings/koshell-backups"
mkdir -p "$backup_root"
backup_dir="$backup_root/koshell-plugin-before-$(date '+%Y%m%d-%H%M%S')-$$"
mkdir "$backup_dir"
mkdir "$backup_dir/original-plugin"
cp "$file_list" "$backup_dir/update-files"
: > "$backup_dir/absent-files"
: > "$backup_dir/ORIGINAL-SHA256SUMS"
while IFS= read -r relative || [ -n "$relative" ]; do
    if [ -f "$plugin_dir/$relative" ]; then
        mkdir -p "$(dirname "$backup_dir/original-plugin/$relative")"
        cp -p "$plugin_dir/$relative" "$backup_dir/original-plugin/$relative"
        digest=$(checksum "$backup_dir/original-plugin/$relative")
        printf '%s  original-plugin/%s\n' "${digest%% *}" "$relative" >> "$backup_dir/ORIGINAL-SHA256SUMS"
    else
        printf '%s\n' "$relative" >> "$backup_dir/absent-files"
    fi
done < "$file_list"
printf '%s\n' "$koreader_dir" > "$backup_dir/koreader-root"
printf '%s\n' 'KOShell plugin backup v2' > "$backup_dir/.koshell-plugin-backup-v2"

stage_dir=$(mktemp -d "$plugin_dir/.koshell-update-stage-XXXXXX")
while IFS= read -r relative || [ -n "$relative" ]; do
    if [ -f "$source_dir/$relative" ]; then
        mkdir -p "$(dirname "$stage_dir/$relative")"
        cp "$source_dir/$relative" "$stage_dir/$relative"
        chmod 644 "$stage_dir/$relative"
    fi
done < "$file_list"

update_started=1
while IFS= read -r relative || [ -n "$relative" ]; do
    if [ -f "$stage_dir/$relative" ]; then
        mkdir -p "$(dirname "$plugin_dir/$relative")"
        mv -f "$stage_dir/$relative" "$plugin_dir/$relative"
    else
        rm -f "$plugin_dir/$relative"
    fi
done < "$file_list"

if [ "$mode" = install ]; then
    while IFS= read -r relative || [ -n "$relative" ]; do
        if [ -f "$source_dir/$relative" ]; then
            expected=$(checksum "$source_dir/$relative")
            installed=$(checksum "$plugin_dir/$relative")
            [ "${expected%% *}" = "${installed%% *}" ] || fail "Installed checksum differs: $relative"
        else
            [ ! -e "$plugin_dir/$relative" ] || fail "Obsolete module was not removed: $relative"
        fi
    done < "$file_list"
fi
update_started=0
printf '%s\n' "KOShell plugin $mode complete ($count paths)." "Backup: $backup_dir" "Open KOReader to load KOShell."
