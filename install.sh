#!/bin/zsh
# Build Lidless.app, install it to ~/Applications, and start it at login.
# Asks for your password once, to allow exactly two commands without one:
#   pmset -a disablesleep 0   and   pmset -a disablesleep 1
set -e
cd "$(dirname "$0")"
LABEL=com.kcpcts.lidless
RULE=/etc/sudoers.d/lidless
AGENT=~/Library/LaunchAgents/$LABEL.plist

# Built outside ~/Desktop: macOS tags files there in a way that can break signing.
APP=$(mktemp -d)/Lidless.app
mkdir -p $APP/Contents/MacOS
# The default SDK can be newer than the compiler; 15.5 matches Swift 6.1.
SDK=/Library/Developer/CommandLineTools/SDKs/MacOSX15.5.sdk
[[ -d $SDK ]] || SDK=$(xcrun --show-sdk-path)
swiftc -O -sdk $SDK -target $(uname -m)-apple-macosx14.0 main.swift -o $APP/Contents/MacOS/Lidless
cat > $APP/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleName</key><string>Lidless</string>
  <key>CFBundleExecutable</key><string>Lidless</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign "Apple Development" $APP 2>/dev/null || codesign --force --sign - $APP
$APP/Contents/MacOS/Lidless --check
[[ "$1" == "--build-only" ]] && { echo "Build OK, nothing installed."; exit 0; }

if [[ ! -e $RULE ]]; then
  TMP=$(mktemp)
  echo "$(id -un) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1" > $TMP
  visudo -cf $TMP >/dev/null
  sudo install -m 440 -o root -g wheel $TMP $RULE
fi

launchctl bootout gui/$(id -u)/$LABEL 2>/dev/null && sleep 2 || true
mkdir -p ~/Applications ~/Library/LaunchAgents
rm -rf ~/Applications/Lidless.app && cp -R $APP ~/Applications/
# Restarts after a crash (so sleep can't get stuck off), but not after Quit.
cat > $AGENT <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$HOME/Applications/Lidless.app/Contents/MacOS/Lidless</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
</dict></plist>
PLIST
launchctl bootstrap gui/$(id -u) $AGENT
echo "Installed. Look for the eye in the menu bar."
