#!/usr/bin/env bash
# cloud-ide: a cloud IDE for React Native. One Linux sandbox with your checkout and Metro,
# an iOS simulator, an Android emulator, and code-server with both devices in a tab.
#
#   curl -fsSL https://raw.githubusercontent.com/v4dkou/bash-cloud-react-native-ide/main/cloud-ide.sh | bash
#   cloud-ide up      cloud-ide down      PROJECT_REPO=https://github.com/OWNER/REPO cloud-ide up
{ # Bash reads this whole block before running it, so the script survives arriving on a pipe.
set -euo pipefail; umask 077
home=v4dkou/bash-cloud-react-native-ide
repo=${PROJECT_REPO:-https://github.com/$home} ref=${PROJECT_REF:-HEAD} dir=${PROJECT_DIR-cloud-counter}
[[ -z ${PROJECT_REPO:-} || -n ${PROJECT_DIR+set} ]] || dir=.
bin=$HOME/.local/bin state=$HOME/.local/state/cloud-ide work=/tmp/repo/$dir
export PATH="$bin:$HOME/.run-cloud/bin:$PATH"

id()     { jq -r '.id // empty' "$state/$1.json" 2>/dev/null || true; }
guest()  { runcloud sandbox exec --timeout 600 "$(id sandbox)" "$1"; }
quiet()  { "$@" >/dev/null 2>&1 || true; }
create() { (trap '' INT; exec runcloud "${@:2}" --json) >"$state/$1.json"; } # outlives Ctrl-C, so the ID is always recorded

install() {
  mkdir -p "$bin"; curl -fsSL "https://raw.githubusercontent.com/$home/main/cloud-ide.sh" -o "$bin/cloud-ide"; chmod +x "$bin/cloud-ide"
  jq=jq-$(uname -s | sed 's/Darwin/macos/;s/Linux/linux/')-$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/')
  command -v jq >/dev/null || { curl -fsSL "https://github.com/jqlang/jq/releases/latest/download/$jq" -o "$bin/jq"; chmod +x "$bin/jq"; }
  command -v runcloud >/dev/null || curl -fsSL https://run.cloud/install | RUNCLOUD_NO_LOGIN=1 RUNCLOUD_INSTALL_DIR=$HOME/.run-cloud/bin sh
  echo "Installed $bin/cloud-ide. Add $bin to your PATH if it is not there."
  [[ -t 1 ]] || { echo 'Next: runcloud login, then cloud-ide up'; exit 0; }
  runcloud account --json >/dev/null 2>&1 || runcloud login </dev/tty
  read -rp 'Start the workspace now? [Y/n] ' answer </dev/tty
  [[ $answer == [Nn]* ]] || exec "$bin/cloud-ide" up </dev/tty
}

teardown() {
  trap - EXIT; trap '' INT TERM HUP
  quiet ssh -S "$state/ssh" -O exit sandbox
  out=$(<"$state/pwd")/cloud-edits-$(date +%H%M%S).tgz
  if quiet guest "tar --exclude=node_modules --exclude=.git --exclude=.expo --exclude='.env*' -czf /tmp/edits.tgz -C $(<"$state/work") ." &&
     runcloud sandbox cp "$(id sandbox)" :/tmp/edits.tgz "$out" >/dev/null 2>&1; then echo "Saved your edits to $out"; fi
  for device in ios android; do quiet runcloud "$device" delete "$(id "$device")"; quiet runcloud asset delete "$(id "asset-$device")"; done
  quiet runcloud sandbox rm "$(id sandbox)"
  rm -rf "$state"; echo 'Cloud IDE stopped.'
}

down() {
  pid=$(cat "$state/pid" 2>/dev/null) || { echo 'Nothing is running.'; exit 0; }
  if [[ $(ps -p "$pid" -o command= 2>/dev/null) == *cloud-ide* ]] && kill -TERM "$pid"; then
    while [[ -d $state ]]; do sleep 1; done # the running `up` tears itself down
  else teardown; fi
}

up() {
  runcloud account --json >/dev/null 2>&1 || { echo 'Run runcloud login first.'; exit 1; }
  mkdir -p "$HOME/.local/state"; mkdir "$state" 2>/dev/null || { echo 'Already running. Stop it with cloud-ide down.'; exit 1; }
  echo $$ >"$state/pid"; pwd >"$state/pwd"; echo "$work" >"$state/work"
  trap teardown EXIT; trap 'exit 130' INT TERM HUP
  name=ide-$RANDOM$RANDOM

  echo '1/5  Linux sandbox: checkout, npm ci, code-server'
  create sandbox sandbox create --image runcloud/agent-base --name "$name" --cpu 2 --memory 8192 --disk 12 \
    --idle-pause 0 --timeout 1200 --expose 8081 --no-secrets          # 8081 (Metro) is the only public port
  host=$(jq -r .box.hostname "$state/sandbox.json")
  guest "set -e; arch=\$(uname -m | sed 's/x86_64/amd64/;s/aarch64/arm64/'); kilo=linux-\$(echo \$arch | sed s/amd64/x64/)
    mkdir /tmp/repo /tmp/code-server
    curl -fsSL $repo/archive/$ref.tar.gz | tar -xz --strip-components=1 -C /tmp/repo
    cd /tmp/code-server
    curl -fsSL https://github.com/coder/code-server/releases/download/v4.117.0/code-server-4.117.0-linux-\$arch.tar.gz | tar -xz --strip-components=1
    curl -fsSL https://open-vsx.org/api/kilocode/kilo-code/\$kilo/7.8.40/file/kilocode.kilo-code-7.8.40@\$kilo.vsix -o kilo.vsix
    curl -fsSL https://raw.githubusercontent.com/$home/main/runcloud.simulator-previews-0.1.0.vsix -o simulators.vsix
    bin/code-server --install-extension kilo.vsix --install-extension simulators.vsix
    cd $work && npm ci --no-audit --no-fund" >"$state/sandbox.log" 2>&1 &
  sandbox_setup=$!

  echo '2/5  Expo Go for the Expo SDK your lockfile pins'
  sdk=$(curl -fsSL "${repo/github.com/raw.githubusercontent.com}/$ref/$dir/package-lock.json" | jq -r '.packages["node_modules/expo"].version | split(".")[0]')
  for device in ios android; do
    url=$(curl -fsSL https://api.expo.dev/v2/versions/latest | jq -er ".data.sdkVersions[\"$sdk.0.0\"].${device}ClientUrl") ||
      { echo "Expo publishes no Expo Go for SDK $sdk on $device."; exit 1; }
    app=$state/${url##*/}; curl -fsSL "$url" -o "$app"
    if [[ $device == ios ]]; then # Expo ships the contents of the .app; run.cloud wants the .app directory itself
      mkdir "$state/ExpoGo.app"; tar -xzf "$app" -C "$state/ExpoGo.app"; app=$state/ExpoGo.tgz; tar -czf "$app" -C "$state" ExpoGo.app
    fi
    create "asset-$device" asset push "$app" --name "$name-$device"
  done

  echo '3/5  Metro'
  wait "$sandbox_setup" || { tail -n 15 "$state/sandbox.log"; exit 1; }
  # Two things make remote Metro work. Unset CI, or Metro does not watch files. Set the proxy URL, or the
  # manifest tells each device to fetch its bundle from localhost.
  guest "cd $work && unset CI && EXPO_PACKAGER_PROXY_URL=https://$host nohup npx expo start --go --lan --port 8081 >/tmp/metro.log 2>&1 </dev/null &"
  curl -fs --retry 60 --retry-delay 1 --retry-all-errors "https://$host/status" >/dev/null

  echo '4/5  iOS simulator and Android emulator, each opening Metro in Expo Go'
  for device in ios android; do
    create "$device" "$device" create --install-asset "$(id "asset-$device")" --display-name "cloud-ide $device" \
      --inactivity-timeout none --hard-timeout 12m
    runcloud "$device" open-url "exps://$host" --id "$(id "$device")" >/dev/null
  done

  echo '5/5  code-server'
  jq -n --slurpfile ios "$state/ios.json" --slurpfile android "$state/android.json" '{ios: $ios[0].url, android: $android[0].url}' >"$state/simulators.json"
  runcloud sandbox cp "$(id sandbox)" "$state/simulators.json" :/tmp/simulators.json >/dev/null
  guest "cd $work && RUNCLOUD_SIMULATORS_FILE=/tmp/simulators.json nohup /tmp/code-server/bin/code-server --auth none \
    --bind-addr 127.0.0.1:8082 --disable-telemetry . >/tmp/code-server.log 2>&1 </dev/null &"
  # The editor is a shell on the box, so it listens on sandbox loopback only. SSH brings it to this machine.
  runcloud sandbox setup-ssh "$(id sandbox)" >/dev/null
  ssh -fNT -M -S "$state/ssh" -o BatchMode=yes -o LogLevel=ERROR -o ExitOnForwardFailure=yes -L 127.0.0.1:8082:127.0.0.1:8082 "runcloud-$name"
  curl -fs --retry 30 --retry-delay 1 --retry-all-errors http://127.0.0.1:8082/healthz >/dev/null

  echo "Open http://127.0.0.1:8082/?folder=$work and run \"run.cloud: Show Simulators\" from the Command Palette."
  echo 'On iOS tap Open when asked. Ctrl-C or cloud-ide down stops it and saves your edits. Devices last 12 minutes.'
  for ((second = 0; second < 690; second++)); do sleep 1; done
}

case ${1:-$([[ -f ${BASH_SOURCE[0]:-} ]] && echo up || echo install)} in
  up) up ;; down) down ;; install) install ;;
  *) echo 'Usage: cloud-ide up | down | install'; exit 2 ;;
esac
exit; }
