# Lidless

A Mac menu bar app that keeps the computer awake with the lid shut while Claude is working. On battery at 20% or less, or when the Mac gets too hot with the lid shut, it always lets the Mac sleep. Plugged in, the battery level is ignored.

Open eye: staying awake. Crossed-out eye: normal sleep.

## Modes

- **While Claude is working** (default): awake while any Claude Code session is busy, plus 5 minutes after.
- **While Claude is open**: awake while the desktop app or any Claude Code session exists, even if idle.
- **Always**
- **Off**

## Install

    ./install.sh

It asks for your password once. macOS only lets an administrator override lid sleep (`pmset disablesleep`), so the installer adds a rule in `/etc/sudoers.d/lidless` that allows just the on and off commands without a password.

`./uninstall.sh` removes everything.

## Notes

- Busy or idle comes from `~/.claude/sessions/*.json`, which is not a documented interface. If a Claude Code update changes it, use "While Claude is open".
- Regular chats in the Claude app don't write those files, so only Claude Code sessions count as working.
- Heat cutoff (lid shut only): battery at 45°C or macOS heat level "critical", for 30 seconds straight. It then sleeps until the lid opens. It is a backstop, so still avoid running it in a closed bag.
- The battery limit, heat limits and the 5 minutes are constants at the top of `main.swift`.
