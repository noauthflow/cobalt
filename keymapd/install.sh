#!/bin/sh
# Builds keymapd, puts everything in place and turns it on.
# Run as yourself (not with sudo), from inside niri:  ./install.sh
# It asks for your password for the system parts. Safe to run again after
# changing anything: it rebuilds, re-links, recopies and restarts.
#
# Emergency off switch: hold Left Ctrl + Right Ctrl and press Esc.
set -eu
cd "$(dirname "$0")"
repo=$(pwd -P)

if [ "$(id -u)" = 0 ]; then
	echo "Run this as yourself, not with sudo. It will ask for sudo when it needs it." >&2
	exit 1
fi

echo "== 1. Building"
make

echo "== 2. Setting up /dev/uinput (needs sudo)"
# keymapd's virtual keyboard is made through /dev/uinput. By default only root
# may open it. This gives a 'uinput' group access; keymapd.service runs in that
# group (and in 'input', which Fedora already has, for reading keyboards).
# You yourself are NOT added to either group.
getent group uinput >/dev/null || sudo groupadd --system uinput
printf 'KERNEL=="uinput", MODE="0660", GROUP="uinput", OPTIONS+="static_node=uinput"\n' |
	sudo tee /etc/udev/rules.d/99-uinput.rules >/dev/null
printf 'uinput\n' | sudo tee /etc/modules-load.d/uinput.conf >/dev/null
sudo modprobe uinput
sudo udevadm control --reload
sudo udevadm trigger --sysname-match=uinput

echo "== 3. Copying the system service's files (needs sudo)"
# Root-owned copies, not links: see the comment in systemd/keymapd.service.
sudo install -Dm755 build/keymapd /usr/local/libexec/keymapd
sudo install -Dm644 systemd/keymapd.service /etc/systemd/system/keymapd.service
sudo systemctl daemon-reload

echo "== 4. Linking your files"
mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user"
ln -sfn "$repo/build/keymapd" "$HOME/.local/bin/keymapd"
ln -sfn "$repo/src/keymapd-watch" "$HOME/.local/bin/keymapd-watch"
ln -sfn "$repo/systemd/keymapd-watch.service" "$HOME/.config/systemd/user/keymapd-watch.service"
systemctl --user daemon-reload

echo "== 5. Checking your config"
# Stops here if the config has a mistake, before anything is turned on.
build/keymapd -t -c "$HOME/.config/keymapd/keymapd.conf"

echo "== 6. Turning on keymapd (starts at boot from now on)"
sudo systemctl enable keymapd
sudo systemctl restart keymapd
systemctl --user enable keymapd-watch
systemctl --user restart keymapd-watch

echo
echo "Done. Ctrl+Alt+H/J/K/L should be arrow keys now."
echo "Logs:  journalctl -u keymapd"
