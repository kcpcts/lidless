#!/bin/zsh
# Remove Lidless and put normal sleep back.
launchctl bootout gui/$(id -u)/com.kcpcts.lidless 2>/dev/null
sudo pmset -a disablesleep 0
sudo rm -f /etc/sudoers.d/lidless
rm -rf ~/Applications/Lidless.app ~/Library/LaunchAgents/com.kcpcts.lidless.plist
echo "Removed."
