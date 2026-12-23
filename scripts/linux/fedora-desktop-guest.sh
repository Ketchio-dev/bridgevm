#!/bin/bash
# Appended to the second NoCloud script. Only this boot of the disposable
# clone gets a local auto-login. No password, SSH key or remote desktop.
set -eu
desktop_failure() {
    if [[ -f /run/bridgevm-gdm.conf ]]; then cat /run/bridgevm-gdm.conf >/etc/gdm/custom.conf; fi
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
as_fedora systemd-run --user --wait --pipe --quiet --collect --property=RuntimeMaxSec=150 \
    /bin/bash -s 2>&1 <<'SESSION' | cat >/dev/ttyAMA0
set -eu
[[ $(id -un) == fedora && -S $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY ]]
busctl --user get-property org.gnome.Shell /org/gnome/Shell org.gnome.Shell Mode | grep -Fx 's "user"'
echo 'Fedora GNOME Wayland user session OK'
cd /usr/local/share/bridgevm
GDK_BACKEND=wayland GSK_RENDERER=cairo python3 desktop.py --window
if [[ -f venus-scene.sh ]]; then
    output=$(mktemp)
    trap 'rm -f "$output"' EXIT
    set -o pipefail
    timeout -k 3 90 bash ./venus-scene.sh | tee "$output"
    grep -Fxq 'Venus: vkcube Wayland scene OK' "$output"
fi
SESSION
trap - ERR
