#!/bin/zsh
set -e

echo "Stopping SlimShot background agent..."
launchctl bootout "gui/$(id -u)/com.gabriel.slimshot" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/com.gabriel.slimshot.plist"

if [ -d "$HOME/Applications/SlimShot.app" ]; then
    rm -rf "$HOME/Applications/SlimShot.app"
    echo "Removed ~/Applications/SlimShot.app"
fi

if [ -d "/Applications/SlimShot.app" ] || [ -f "/usr/local/bin/slimshot" ]; then
    echo "Removing /Applications/SlimShot.app and /usr/local/bin/slimshot (administrator password may be requested)..."
    sudo rm -rf "/Applications/SlimShot.app" "/usr/local/bin/slimshot"
    sudo pkgutil --forget com.gabriel.slimshot.pkg 2>/dev/null || true
fi

rm -f "$HOME/.local/bin/slimshot" 2>/dev/null || true
defaults delete com.gabriel.slimshot 2>/dev/null || true
echo "SlimShot has been completely uninstalled."
