#!/bin/sh
# First Plasma boot on lapis. SDDM has autologged root so this dialog can
# create the real account. Root is locked again before the reboot.
# Cancelling closes this session instead of leaving the root desktop open.
# If the session cannot be closed, root is locked and autologin is removed,
# the same way a finished setup locks the account.
set -eu

TITLE="EndeavourOS Lapis Setup"
STATE_DIR=/var/lib/lapis-firstboot
SENTINEL="$STATE_DIR/needs-setup"
LOCK_FILE="$STATE_DIR/lock"
AUTOSTART_FILE=/root/.config/autostart/lapis-firstboot-setup.desktop
SDDM_FIRSTBOOT=/etc/sddm.conf.d/99-firstboot-autologin.conf
DEFAULT_HOSTNAME="lapis"
DEFAULT_SHELL="/bin/bash"

[ -f "$SENTINEL" ] || exit 0

mkdir -p "$STATE_DIR"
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

valid_username() {
    printf '%s' "$1" | grep -Eq '^[a-z_][a-z0-9_-]*[$]?$'
}

valid_hostname() {
    printf '%s' "$1" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'
}

abort_setup() {
    session="${XDG_SESSION_ID:-}"
    if command -v loginctl >/dev/null 2>&1; then
        if [ -n "$session" ]; then
            loginctl lock-session "$session" || true
            if loginctl terminate-session "$session"; then
                exit 1
            fi
        else
            loginctl lock-session || true
        fi
    fi
    passwd -l root
    rm -f "$SDDM_FIRSTBOOT" "$AUTOSTART_FILE" "$SENTINEL"
    systemctl reboot
    exit 1
}

prompt_info "Welcome to EndeavourOS for the Lenovo Yoga Tab Plus.

This first boot creates your user account, then reboots to the login screen. Root is locked again afterward, and your user can use sudo." || abort_setup

while :; do
    fullname="$(prompt_optional_text "Full name (optional):" "")" || abort_setup
    username="$(prompt_required_text "Username:" "")" || abort_setup
    username="$(printf '%s' "$username" | tr '[:upper:]' '[:lower:]')"
    if ! valid_username "$username"; then
        prompt_error "Invalid username."
        continue
    fi
    if id "$username" >/dev/null 2>&1; then
        prompt_error "User '$username' already exists."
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

if [ -n "$fullname" ]; then
    useradd -m -G wheel -s "$DEFAULT_SHELL" -c "$fullname" "$username"
else
    useradd -m -G wheel -s "$DEFAULT_SHELL" "$username"
fi

printf '%s:%s\n' "$username" "$password" | chpasswd
printf '%s\n' "$hostname" > /etc/hostname
cat > /etc/hosts <<HOSTS
127.0.0.1 localhost
::1 localhost
127.0.1.1 $hostname.localdomain $hostname
HOSTS

passwd -l root
rm -f "$SDDM_FIRSTBOOT" "$AUTOSTART_FILE" "$SENTINEL"

prompt_info "Setup complete.

User '$username' was created, the hostname is '$hostname', and the system will now reboot to the login screen." || true
systemctl reboot
