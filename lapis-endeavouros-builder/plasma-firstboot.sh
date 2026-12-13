#!/bin/sh
# First Plasma boot on lapis. SDDM autologins the unprivileged lapis-setup
# account so this dialog can create the real account via the scoped root
# helper (/usr/local/libexec/lapis-firstboot-apply). Root stays locked.
set -eu

TITLE="EndeavourOS Lapis Setup"
STATE_DIR=/var/lib/lapis-firstboot
SENTINEL="$STATE_DIR/needs-setup"
LOCK_FILE="${XDG_RUNTIME_DIR:-/tmp}/lapis-firstboot.lock"
DEFAULT_HOSTNAME="lapis"

[ -f "$SENTINEL" ] || exit 0

exec 9>"$LOCK_FILE"
flock -n 9 || exit 0

command -v kdialog >/dev/null 2>&1 || {
    echo "lapis-firstboot-setup: kdialog is required." >&2
    exit 1
}

prompt_info() {
    kdialog --title "$TITLE" --msgbox "$1" >/dev/null 2>&1 || return 1
}

prompt_error() {
    kdialog --title "$TITLE" --error "$1" >/dev/null 2>&1 || true
}

trim_whitespace() {
    printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

prompt_required_text() {
    prompt="$1"
    default_value="${2:-}"
    while :; do
        answer="$(kdialog --title "$TITLE" --inputbox "$prompt" "$default_value" 2>/dev/null)" || return 1
        answer="$(trim_whitespace "$answer")"
        if [ -n "$answer" ]; then
            printf '%s\n' "$answer"
            return 0
        fi
        prompt_error "This field cannot be empty."
    done
}

prompt_optional_text() {
    prompt="$1"
    default_value="${2:-}"
    answer="$(kdialog --title "$TITLE" --inputbox "$prompt" "$default_value" 2>/dev/null)" || return 1
    trim_whitespace "$answer"
}

prompt_password() {
    prompt="$1"
    while :; do
        password="$(kdialog --title "$TITLE" --password "$prompt" 2>/dev/null)" || return 1
        if [ -z "$password" ]; then
            prompt_error "Password cannot be empty."
            continue
        fi
        confirmation="$(kdialog --title "$TITLE" --password "Confirm the password." 2>/dev/null)" || return 1
        if [ "$password" != "$confirmation" ]; then
            prompt_error "Passwords do not match. Please try again."
            continue
        fi
        printf '%s\n' "$password"
        return 0
    done
}

valid_fullname() {
    if printf '%s' "$1" | LC_ALL=C grep -q '[[:cntrl:]:]'; then
        return 1
    fi
    return 0
}

valid_username() {
    printf '%s' "$1" | grep -Eq '^[a-z_][a-z0-9_-]*[$]?$'
}

valid_hostname() {
    printf '%s' "$1" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
}

abort_setup() {
    sudo -n /usr/local/libexec/lapis-firstboot-apply --abort || true
    exit 1
}

prompt_info "Welcome to EndeavourOS for the Lenovo Yoga Tab Plus.

This first boot creates your user account, then reboots to the login screen. Root stays locked, and your user can use sudo." || abort_setup

while :; do
    fullname="$(prompt_optional_text "Full name (optional):" "")" || abort_setup
    if [ -n "$fullname" ] && ! valid_fullname "$fullname"; then
        prompt_error "Full name cannot contain ':' or control characters."
        continue
    fi
    username="$(prompt_required_text "Username:" "")" || abort_setup
    username="$(printf '%s' "$username" | tr '[:upper:]' '[:lower:]')"
    if ! valid_username "$username"; then
        prompt_error "Invalid username."
        continue
    fi
    if [ "$username" = "root" ] || [ "$username" = "lapis-setup" ] || id "$username" >/dev/null 2>&1; then
        prompt_error "User '$username' is reserved or already exists."
        continue
    fi
    hostname="$(prompt_required_text "Hostname:" "$DEFAULT_HOSTNAME")" || abort_setup
    hostname="$(printf '%s' "$hostname" | tr '[:upper:]' '[:lower:]')"
    if ! valid_hostname "$hostname"; then
        prompt_error "Invalid hostname."
        continue
    fi
    password="$(prompt_password "Password for $username:")" || abort_setup
    break
done

prompt_info "Setup complete.

User '$username' will be created, the hostname set to '$hostname', and the system will now reboot to the login screen." || true

printf '%s\n%s\n%s\n%s\n' "$username" "$fullname" "$hostname" "$password" | \
    sudo -n /usr/local/libexec/lapis-firstboot-apply
