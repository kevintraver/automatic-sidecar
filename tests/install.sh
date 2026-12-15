#!/bin/zsh
set -euo pipefail
cd "${0:A:h}/.."

sandbox=$(mktemp -d)
trap 'rm -rf "$sandbox"' EXIT
export HOME="$sandbox/Mac & iPad"
export PATH="$sandbox:/usr/bin:/bin"
cat > "$sandbox/launchctl" <<'EOF'
#!/bin/zsh -f
case "$1" in
    bootout)
        [[ "$2" == --wait && "$3" == "gui/$UID/com.kevintraver.auto-sidecar" ]] || exit 1
        rm "$HOME/loaded" ;;
    print) [[ -e "$HOME/loaded" ]] ;;
    bootstrap)
        [[ ! -e "$HOME/loaded" ]] || exit 1
        plutil -lint "$3" && touch "$HOME/loaded" ;;
    *) exit 2 ;;
esac
EOF
chmod +x "$sandbox/launchctl"
[[ "$(command -v launchctl)" == "$sandbox/launchctl" ]] || exit 1

plist="$HOME/Library/LaunchAgents/com.kevintraver.auto-sidecar.plist"
/bin/zsh -f ./install.sh > /dev/null
[[ -e "$HOME/loaded" ]]
device='Renée’s iPad <Pro> & "Mini" 🖊️'
plutil -insert EnvironmentVariables -dictionary "$plist"
plutil -insert EnvironmentVariables.AUTO_SIDECAR_DEVICE -string "$device" "$plist"
plutil -replace ProgramArguments.1 -string obsolete "$plist"

/bin/zsh -f ./install.sh > /dev/null
[[ -e "$HOME/loaded" ]]
[[ "$(plutil -extract EnvironmentVariables.AUTO_SIDECAR_DEVICE raw "$plist")" == "$device" ]]
[[ "$(plutil -extract ProgramArguments.0 raw "$plist")" == "$HOME/.local/bin/auto-sidecar" ]]
[[ "$(plutil -extract ProgramArguments.1 raw "$plist")" == watch ]]
