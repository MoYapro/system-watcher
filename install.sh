#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
install -Dm755 system-watcher ~/.local/bin/system-watcher
[[ -e ~/.config/system-watcher/config.json ]] || install -Dm644 config.json ~/.config/system-watcher/config.json
install -Dm644 systemd/system-watcher.service ~/.config/systemd/user/system-watcher.service
install -Dm644 systemd/system-watcher.timer ~/.config/systemd/user/system-watcher.timer
systemctl --user daemon-reload
systemctl --user enable --now system-watcher.timer
echo "installed; config: ~/.config/system-watcher/config.json"
