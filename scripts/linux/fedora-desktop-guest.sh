#!/bin/bash
# Appended to the second NoCloud script. Only this boot of the disposable
# clone gets a local auto-login. No password, SSH key or remote desktop.
set -eu
desktop_failure() {
    if [[ -f /run/bridgevm-gdm.conf ]]; then cat /run/bridgevm-gdm.conf >/etc/gdm/custom.conf; fi
    if [[ ${app_input:-0} == 1 ]]; then
        report 'Fedora devices FAILED: desktop session or observer failed'
        return
    fi
    report 'Fedora desktop failed; session and service diagnostics follow'
    {
        loginctl list-sessions
        journalctl -b --no-pager -o cat -u gdm.service -u accounts-daemon.service \
            --grep='login|session failed|denied|error|failed|authentication' -n 45
        journalctl -b --no-pager -o cat _COMM=gnome-shell + _COMM=gnome-session-b -n 25
        journalctl -b --no-pager -o cat --grep='avc:.*denied' -n 10
    } >/dev/ttyAMA0 2>&1 || :
}
trap desktop_failure ERR
# AccountsService reads /etc/gdm/custom.conf, not GDM's /run overrides.
# Keep the packaged inode/SELinux label; restore the file after login.
cp /etc/gdm/custom.conf /run/bridgevm-gdm.conf
cat >/etc/gdm/custom.conf <<'GDM'
[daemon]
InitialSetupEnable=false
AutomaticLoginEnable=true
AutomaticLogin=fedora
[debug]
Enable=true
GDM
systemctl start gdm.service
report 'Fedora GDM started; waiting for fedora on seat0'

# The greeter itself can run GNOME Shell on Wayland. Require the foreground
# user session, then launch clients through that user's service manager so
# they inherit the compositor's actual WAYLAND_DISPLAY and session bus.
as_fedora() {
    runuser -u fedora -- env XDG_RUNTIME_DIR="/run/user/$(id -u fedora)" "$@"
}
ready() {
    local session
    session=$(loginctl show-seat seat0 -p ActiveSession --value)
    [[ -n $session && $(loginctl show-session "$session" -p Name --value) == fedora &&
        $(loginctl show-session "$session" -p Type --value) == wayland ]] &&
        as_fedora systemctl --user is-active --quiet org.gnome.Shell@user.service
}
for ((i=0; i<120; i++)); do
    if ready; then break; fi
    sleep 1
done
ready
cat /run/bridgevm-gdm.conf >/etc/gdm/custom.conf
# Keep the serial console on the root side of the pipe.
set -o pipefail
# A running service can still be about to show the startup overview. Match
# the completion event to this boot's Fedora Shell, not the greeter.
shell_pid() {
    as_fedora timeout 2 systemctl --user show org.gnome.Shell@user.service -p MainPID --value
}
wait_for_shell() {
    local uid pid end=$((SECONDS + 30))
    uid=$(id -u fedora)
    while (( SECONDS < end )); do
        pid=$(shell_pid) || pid=
        if [[ $pid =~ ^[1-9][0-9]*$ ]] &&
            timeout 2 journalctl -b -q --no-pager -n 1 -o json "_UID=$uid" "_PID=$pid" \
                MESSAGE_ID=f3ea493c22934e26811cd62abe8e203a | grep -q '^{' &&
            [[ $(shell_pid) == "$pid" ]]; then
            echo "$pid"
            return 0
        fi
        sleep 0.5
    done
    return 1
}
confirmed=
if [[ ${app_input:-0} == 1 ]]; then
    confirmed=$(wait_for_shell) || { report 'Fedora devices FAILED: no Shell startup marker'; exit 1; }
    # Open USB events before presenting the target. Only this root unit reads evdev.
    : >/run/devices.log
    systemd-run --wait --pipe --quiet --collect --property=RuntimeMaxSec=120 \
        python3 /usr/local/share/bridgevm/devices.py --guest --app-input >/run/devices.log 2>&1 &
    observer=$!
    for ((i=0; i<100; i++)); do
        if grep -Fxq 'evdev open' /run/devices.log; then break; fi
        sleep 0.1
    done
    grep -Fxq 'evdev open' /run/devices.log
fi
as_fedora systemd-run --user --wait --pipe --quiet --collect --property=RuntimeMaxSec=150 \
    /bin/bash -s -- "$confirmed" 2>&1 <<'SESSION' | cat >/dev/ttyAMA0
set -eu
[[ $(id -un) == fedora && -S $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY ]]
busctl --user get-property org.gnome.Shell /org/gnome/Shell org.gnome.Shell Mode | grep -Fx 's "user"'
echo 'Fedora GNOME Wayland user session OK'
cd /usr/local/share/bridgevm
if [[ -n $1 ]]; then
    shell_check() {
        [[ $(timeout 2 systemctl --user show org.gnome.Shell@user.service -p MainPID --value) == "$1" &&
           $(busctl --user --timeout=2 call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus \
             GetConnectionUnixProcessID s org.gnome.Shell) == "u $1" ]]
    }
    overview=(org.gnome.Shell /org/gnome/Shell org.gnome.Shell OverviewActive)
    shell_check "$1"
    before=$(busctl --user --timeout=2 get-property "${overview[@]}")
    case $before in
        'b true') busctl --user --timeout=2 set-property "${overview[@]}" b false ;;
        'b false') ;;
        *) exit 1 ;;
    esac
    # Allow the startup animation to settle; the delay itself is not a readiness signal.
    sleep 9
    shell_check "$1"
    [[ $(busctl --user --timeout=2 get-property "${overview[@]}") == 'b false' ]]
    echo 'Fedora devices: Shell ready'
    GDK_BACKEND=wayland GSK_RENDERER=cairo python3 -u desktop.py --window --app-input
    shell_check "$1"
else
    GDK_BACKEND=wayland GSK_RENDERER=cairo python3 desktop.py --window
fi
if [[ -f venus-scene.sh ]]; then
    output=$(mktemp)
    trap 'rm -f "$output"' EXIT
    set -o pipefail
    timeout -k 3 90 bash ./venus-scene.sh | tee "$output"
    grep -Fxq 'Venus: vkcube Wayland scene OK' "$output"
fi
SESSION
if [[ -n $confirmed ]]; then wait "$observer"; fi
trap - ERR
