#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

usage() {
  cat <<'HELP'
Usage: cloud-ide install [--artifact-base URL]
       cloud-ide up [both|ios|android] [--editor]
       cloud-ide down

Start one Expo Metro workspace and the selected run.cloud devices from macOS,
Linux or WSL.
The default starts both. Edit cloud-counter/App.js locally in the demo,
or choose --editor for the browser editor and its live simulator panel.

To use a public, npm-locked Expo SDK 54+ checkout instead of the SDK 58 demo:
  PROJECT_REPO=https://github.com/OWNER/REPO.git cloud-ide up --editor
The chosen SDK needs an official Expo Go release for each selected device.
Set PROJECT_REF to select a branch, tag, or commit. Edit in the sandbox shell
or with --editor. Use cloud-ide down or Ctrl-C to stop.
HELP
}

fail() { printf '%s\n' "$*" >&2; exit 1; }

target=both
editor=false
action=up
production_base=https://run.cloud/examples
github_base=https://raw.githubusercontent.com/v4dkou/bash-cloud-react-native-ide/main
artifact_base=$production_base
case ${1:-} in
  install|up|down) action=$1; shift ;;
esac
if [[ $action == install && ${1:-} == --artifact-base ]]; then
  [[ -n ${2:-} ]] || fail 'Supply the examples URL after --artifact-base.'
  artifact_base=${2%/}
  [[ $artifact_base == "$production_base" || $artifact_base == "$github_base" ||
    $artifact_base =~ ^https://pr-[0-9]+\.run-cloud-site\.pages\.dev/examples$ ]] ||
    fail 'Use the cloud-ide GitHub URL, the run.cloud examples URL or its Pages preview URL.'
  shift 2
fi
if [[ ${1:-} == both || ${1:-} == ios || ${1:-} == android ]]; then
  [[ $action == up ]] || fail 'Choose a device with cloud-ide up.'
  target=$1
  shift
fi
if [[ ${1:-} == --editor ]]; then
  [[ $action == up ]] || fail 'Choose the editor with cloud-ide up.'
  editor=true
  shift
fi
if [[ ${1:-} == --help || ${1:-} == -h ]]; then usage; exit 0; fi
if (( $# )); then usage >&2; exit 2; fi
platforms=(ios android)
if [[ $target != both ]]; then platforms=("$target"); fi

bin_dir=${XDG_BIN_HOME:-$HOME/.local/bin}
runcloud_home=${RUN_CLOUD_HOME:-$HOME/.run-cloud}
export PATH="$bin_dir:$runcloud_home/bin:$PATH"
script_source=${BASH_SOURCE[0]:-}
fixture_name=react-native-cloud-project.tgz
fixture_sha=7f201f74c79257a2d4683a84cafcdec328782f00b4dd49d94198e7885fe5c27a
fixture_cache="$bin_dir/react-native-cloud-project-$fixture_sha.tgz"
state_root="${XDG_STATE_HOME:-$HOME/.local/state}/runcloud-cloud-ide"
host_os=$(uname -s)
case $action in
  install) dependencies=(curl tar) ;;
  up) dependencies=(runcloud curl jq tar) ;;
  down) dependencies=(runcloud jq) ;;
esac
case $host_os in
  Darwin)
    if [[ $action != install ]]; then dependencies+=(/usr/bin/perl); fi
    if [[ $action != down ]]; then dependencies+=(/usr/bin/shasum); fi
    ;;
  Linux)
    if [[ $action != install ]]; then dependencies+=(flock); fi
    if [[ $action != down ]]; then dependencies+=(sha256sum); fi
    ;;
  *) fail 'Run cloud-ide from macOS, Linux or WSL.' ;;
esac
if $editor; then dependencies+=(ssh ssh-keygen); fi
for command in "${dependencies[@]}"; do
  command -v "$command" >/dev/null || fail "Install $command before running the workspace."
done

repo=${PROJECT_REPO:-}
ref=${PROJECT_REF:-}
if [[ $action == up && -n $repo && ! $repo =~ ^https://github\.com/[A-Za-z0-9_-]+/[A-Za-z0-9._-]+$ ]]; then
  fail 'Set PROJECT_REPO to a public HTTPS GitHub repository URL.'
fi
if [[ $action == up && -n $ref && ( -z $repo || ! $ref =~ ^[A-Za-z0-9][A-Za-z0-9/_.-]*$ ) ]]; then
  fail 'Set PROJECT_REF to a branch, tag, or commit from PROJECT_REPO.'
fi

workspace=/tmp/cloud-counter
sandbox_name="expo-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
sandbox_id=
pending_pid=
scratch=
fixture_archive=

receipt() { jq -er '.id | strings | select(length > 0)' "$scratch/$1.json" 2>/dev/null || true; }
guest() {
  local seconds=$1
  shift
  runcloud sandbox exec --timeout "$seconds" "$sandbox_id" "$@"
}

log_failure() {
  local file=$1
  shift
  if [[ -s $file ]]; then
    tail -n 10 "$file" | sed -E \
      -e 's#(https?|exps?|wss?)://[^[:space:]]+#[URL hidden]#g' \
      -e 's#[a-z0-9-]+-box\.run\.cloud#[hostname hidden]#g' \
      -e 's#rc_live_[[:alnum:]_-]+#[API key hidden]#g' >&2
  fi
  printf '%s\n' "$*" >&2
}

export_workspace() {
  local archive="$export_dir/cloud-edits-${sandbox_name#expo-}.tgz"
  local _
  for _ in 1 2; do
    if guest 25 "tar --exclude=node_modules --exclude=.expo --exclude=.git --exclude='.env*' \
      -czf /tmp/cloud-counter-edits.tgz -C '$workspace' ." >"$scratch/export.log" 2>&1 &&
      runcloud sandbox cp "$sandbox_id" :/tmp/cloud-counter-edits.tgz "$scratch/workspace.tgz" >>"$scratch/export.log" 2>&1 &&
      mv -- "$scratch/workspace.tgz" "$archive"; then
      printf 'Saved the remote workspace to %s\n' "$archive"
      return 0
    fi
  done
  log_failure "$scratch/export.log" "Could not export the workspace. Kept sandbox $sandbox_id for recovery."
  printf 'Open runcloud sandbox shell %s to recover your files. When finished, run runcloud sandbox rm %s.\n' "$sandbox_id" "$sandbox_id" >&2
  return 1
}

open_state() {
  mkdir -p -- "$state_root"
  [[ -O $state_root && ! -L $state_root ]] || fail 'Cloud IDE state must be a directory owned by this user.'
  chmod 700 "$state_root"
  exec 9>>"$state_root/workspace.lock"
}

lock_state() {
  local timeout=$1
  if [[ $host_os == Darwin ]]; then
    # BSD flock attaches to the open file inherited from Bash on fd 9.
    # The parent keeps it until teardown releases fd 9.
    /usr/bin/perl -MFcntl=LOCK_EX,LOCK_NB -e '
      open my $lock, "<&=9" or die "Cannot open the workspace lock: $!\n";
      my $timeout = shift;
      local $SIG{ALRM} = sub { exit 1 };
      alarm $timeout;
      exit(flock($lock, LOCK_EX | ($timeout ? 0 : LOCK_NB)) ? 0 : 1);
    ' "$timeout"
  elif (( timeout == 0 )); then
    flock -n 9
  else
    flock -w "$timeout" 9
  fi
}

active_workspace() {
  local name
  if [[ -s $state_root/active ]]; then
    name=$(<"$state_root/active")
    if [[ $name =~ ^workspace\.[A-Za-z0-9]+$ && -d $state_root/$name && ! -L $state_root/$name ]]; then
      printf '%s\n' "$state_root/$name"
    fi
  fi
}

use_workspace() {
  scratch=$1
  sandbox_name=$(<"$scratch/name")
  export_dir=$(<"$scratch/export-dir")
  editor_ssh_host="runcloud-$sandbox_name"
}

checkpoint() {
  if [[ -e $scratch/stop ]]; then exit 0; fi
}

wait_for_metro() {
  local _ response
  for _ in {1..25}; do
    checkpoint
    if response=$(curl -fsS --max-time 3 "https://$metro_host/status" 2>"$scratch/metro-status.error") &&
      [[ $response == packager-status:running ]]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

release_receipt() {
  local resource=$1 id
  shift
  id=$(receipt "$resource")
  if [[ -z $id ]]; then return 0; fi
  if runcloud "$@" "$id" >"$scratch/release.log" 2>&1 ||
    grep -Eiq 'HTTP 404|status.?404|[[:space:]]404[: ]|already released|session is no longer active' "$scratch/release.log"; then
    rm -f -- "$scratch/$resource.json"
    return 0
  fi
  log_failure "$scratch/release.log" "Could not release $resource $id. Retry cloud-ide down."
  return 1
}

cleanup() {
  local status=${1:-$?} platform keep=false
  trap - EXIT
  trap '' HUP INT TERM
  if [[ -n $pending_pid ]]; then
    printf 'Waiting for the current request so its resource can be released.\n' >&2
    wait "$pending_pid" 2>/dev/null || true
  fi
  stop_editor || status=1
  for platform in ios android; do
    if ! release_receipt "$platform" "$platform" delete; then keep=true; fi
  done
  sandbox_id=$(receipt sandbox)
  if [[ -n $sandbox_id ]]; then
    if [[ -e $scratch/ready && -e $scratch/remote-edit && ! -e $scratch/exported ]]; then
      if export_workspace; then
        touch "$scratch/exported"
      else
        keep=true
        sandbox_id=
      fi
    fi
    if [[ -n $sandbox_id ]] && ! release_receipt sandbox sandbox rm; then keep=true; fi
  fi
  for platform in ios android; do
    if ! release_receipt "asset-$platform" asset delete; then keep=true; fi
  done
  if $keep; then exit 1; fi
  if [[ $(active_workspace) == "$scratch" ]]; then rm -f -- "$state_root/active"; fi
  rm -rf -- "$scratch"
  printf 'Cloud IDE stopped.\n'
  exit "$status"
}

stop_workspace() {
  local active _
  open_state
  if lock_state 0; then
    active=$(active_workspace)
  else
    for _ in {1..20}; do
      active=$(active_workspace)
      if [[ -n $active ]]; then break; fi
      sleep 0.1
    done
    if [[ -n $active && -d $active ]]; then
      touch "$active/stop" 2>/dev/null || true
      printf 'Stop requested. Waiting for the workspace to release its resources.\n'
    fi
    if ! lock_state 60; then
      printf 'Workspace is still stopping. Run cloud-ide down again to wait.\n'
      return 0
    fi
  fi
  if [[ -z $active || ! -d $active ]]; then
    printf 'No active Cloud IDE workspace.\n'
    return 0
  fi
  use_workspace "$active"
  cleanup 0
}

# Preserve an in-flight create response when the terminal interrupts wait.
provision() {
  local resource=$1
  shift
  (
    trap '' HUP INT TERM
    exec runcloud "$@" --json
  ) >"$scratch/$resource.json" 2>"$scratch/$resource.error" &
  pending_pid=$!
  local status=0
  wait "$pending_pid" || status=$?
  pending_pid=
  if (( status )); then
    log_failure "$scratch/$resource.error" "runcloud could not create $resource (CLI exit $status)."
    exit "$status"
  fi
  if [[ -z $(receipt "$resource") ]]; then fail "runcloud did not return an ID for $resource."; fi
  checkpoint
}

stage_previews() {
  local platform
  editor_runtime=$(guest 20 'umask 077; mktemp -d /tmp/runcloud-previews.XXXXXXXX')
  [[ $editor_runtime =~ ^/tmp/runcloud-previews\.[A-Za-z0-9]+$ ]] || fail 'Could not create a private editor runtime directory.'

  # Only per-session viewer URLs leave this terminal; CLI credentials stay here.
  printf '{}\n' >"$scratch/simulators.json"
  for platform in "${platforms[@]}"; do
    jq --arg platform "$platform" --slurpfile session "$scratch/$platform.json" \
      '.[$platform] = ($session[0].url | if type == "string" and length > 0 then . else null end)' \
      "$scratch/simulators.json" >"$scratch/simulators-next.json"
    mv -- "$scratch/simulators-next.json" "$scratch/simulators.json"
  done
  runcloud sandbox cp "$sandbox_id" "$scratch/simulators.json" ":$editor_runtime/simulators.json" >/dev/null
  guest 20 "chmod 600 '$editor_runtime/simulators.json'" >/dev/null
}

prepare_editor() {
  local editor_setup extension=runcloud.simulator-previews-0.1.0.vsix
  tar -xzf "$fixture_archive" -C "$scratch" "$extension"
  editor_install_dir=$(guest 20 'umask 077; mktemp -d /tmp/runcloud-code-server.XXXXXXXX')
  [[ $editor_install_dir =~ ^/tmp/runcloud-code-server\.[A-Za-z0-9]+$ ]] || fail 'Could not create an editor installation directory.'
  runcloud sandbox cp "$sandbox_id" "$scratch/$extension" ":$editor_install_dir/$extension" >/dev/null
  IFS= read -r -d '' editor_setup <<'GUEST' || true
set -eu
version=4.117.0
kilo_version=7.8.40
case $(uname -m) in
  x86_64)
    arch=amd64
    sha=5616650cc65a82046eb7ab24b794da6632a3292d07df06908800d75544962391
    kilo_arch=linux-x64
    kilo_sha=6dc1fd7c0bd7cc7eac35d00df05533a7654bb9e8a338f86be30d6e806e907325
    ;;
  aarch64)
    arch=arm64
    sha=70d376cd554403f45311de207f828f58ddd91f23df73afaf0eaa7e50987936a6
    kilo_arch=linux-arm64
    kilo_sha=38b6b15cf2c650772a25a6978dbe298d6dba2e054da4a973a49e7ddd92206b62
    ;;
  *) printf 'Unsupported code-server architecture\n' >&2; exit 1 ;;
esac

asset="code-server-$version-linux-$arch.tar.gz"
curl -fsSL "https://github.com/coder/code-server/releases/download/v$version/$asset" -o "$install_dir/$asset"
printf '%s  %s\n' "$sha" "$install_dir/$asset" | sha256sum --check --status
tar -xzf "$install_dir/$asset" --strip-components=1 -C "$install_dir"
rm "$install_dir/$asset"
kilo_asset="kilocode.kilo-code-$kilo_version@$kilo_arch.vsix"
curl -fsSL "https://open-vsx.org/api/kilocode/kilo-code/$kilo_arch/$kilo_version/file/$kilo_asset" -o "$install_dir/$kilo_asset"
printf '%s  %s\n' "$kilo_sha" "$install_dir/$kilo_asset" | sha256sum --check --status
"$install_dir/bin/code-server" --install-extension "$install_dir/$kilo_asset"
rm "$install_dir/$kilo_asset"
"$install_dir/bin/code-server" --install-extension "$install_dir/$preview_extension" --force
rm "$install_dir/$preview_extension"
GUEST
  if ! guest 260 "install_dir='$editor_install_dir'; preview_extension='$extension'; $editor_setup" >"$scratch/editor-install.log" 2>&1; then
    log_failure "$scratch/editor-install.log" 'Could not install code-server, Kilo Code, and the simulator extension.'
    exit 1
  fi
}

start_editor() {
  local editor_start
  stage_previews
  IFS= read -r -d '' editor_start <<'GUEST' || true
nohup "$install_dir/bin/code-server" --bind-addr 127.0.0.1:8082 --auth none \
  --disable-telemetry --disable-proxy -- "$PWD" >"$install_dir/editor.log" 2>&1 </dev/null &
curl --retry 30 --retry-connrefused --retry-delay 1 --max-time 2 -fs \
  http://127.0.0.1:8082/healthz >/dev/null || {
    printf 'code-server failed its loopback health check\n' >&2
    exit 1
  }
GUEST
  guest 45 "cd '$workspace' && install_dir='$editor_install_dir' && export RUNCLOUD_SIMULATORS_FILE='$editor_runtime/simulators.json' && $editor_start" || return
  # Metro's existing exposure enables the managed SSH transport. Only SSH can
  # reach the editor port, which is bound to guest loopback.
  runcloud sandbox setup-ssh "$sandbox_id" >/dev/null || return
  # Keep the SSH control path below the Unix socket length limit on macOS.
  editor_socket_dir=$(mktemp -d /tmp/cloud-ide-ssh.XXXXXXXX) || return
  printf '%s\n' "$editor_socket_dir" >"$scratch/ssh-dir"
  ssh -fNT -M -S "$editor_socket_dir/control" -o BatchMode=yes -o ExitOnForwardFailure=yes \
    -o ConnectTimeout=15 -o LogLevel=ERROR -L 127.0.0.1:8082:127.0.0.1:8082 "$editor_ssh_host" 9>&- || return
  curl --max-time 15 -fsS http://127.0.0.1:8082/healthz >/dev/null || return
  printf 'Editor: http://127.0.0.1:8082/?folder=%s\n' "$workspace"
  printf 'Run “run.cloud: Show Simulators” from the editor Command Palette.\n'
}

stop_editor() {
  local directory
  if [[ -s $scratch/ssh-dir ]]; then
    directory=$(<"$scratch/ssh-dir")
    if [[ -d $directory && -O $directory && ! -L $directory ]]; then
      ssh -S "$directory/control" -O exit "$editor_ssh_host" >/dev/null 2>&1 || true
      rm -f -- "$directory/control"
      rmdir -- "$directory" || return 1
    fi
    rm -f -- "$scratch/ssh-dir"
  fi
  return 0
}

verify_sha256() {
  local file=$1 expected=$2 actual
  if [[ $host_os == Darwin ]]; then
    actual=$(/usr/bin/shasum -a 256 < "$file") || return 1
  else
    actual=$(sha256sum < "$file") || return 1
  fi
  [[ ${actual%% *} == "$expected" ]]
}

fetch_verified() {
  local url=$1 output=$2 checksum=$3
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --retry 2 "$url" --output "$output"
  verify_sha256 "$output" "$checksum" || fail "Checksum mismatch for ${output##*/}."
}

install_launcher() {
  local jq_target checksum
  install_tmp=$(mktemp -d "${TMPDIR:-/tmp}/cloud-ide.XXXXXXXX")
  install_target=
  trap 'rm -rf -- "$install_tmp"; if [[ -n $install_target ]]; then rm -f -- "$install_target"; fi' EXIT
  mkdir -p -- "$bin_dir"
  if [[ -f $script_source ]]; then
    cp -- "$script_source" "$install_tmp/cloud-ide"
  else
    curl -fsSL "$artifact_base/react-native-cloud-ide.sh" -o "$install_tmp/cloud-ide"
  fi
  bash -n "$install_tmp/cloud-ide"
  fetch_verified "$artifact_base/$fixture_name" "$install_tmp/$fixture_name" "$fixture_sha"

  if ! command -v jq >/dev/null; then
    case "$host_os:$(uname -m)" in
      Darwin:x86_64) jq_target=macos-amd64; checksum=e80dbe0d2a2597e3c11c404f03337b981d74b4a8504b70586c354b7697a7c27f ;;
      Darwin:arm64) jq_target=macos-arm64; checksum=a9fe3ea2f86dfc72f6728417521ec9067b343277152b114f4e98d8cb0e263603 ;;
      Linux:x86_64) jq_target=linux-amd64; checksum=020468de7539ce70ef1bceaf7cde2e8c4f2ca6c3afb84642aabc5c97d9fc2a0d ;;
      Linux:aarch64|Linux:arm64) jq_target=linux-arm64; checksum=6bc62f25981328edd3cfcfe6fe51b073f2d7e7710d7ef7fcdac28d4e384fc3d4 ;;
      *) fail 'Install jq for this architecture before continuing.' ;;
    esac
    fetch_verified "https://github.com/jqlang/jq/releases/download/jq-1.8.1/jq-$jq_target" "$install_tmp/jq" "$checksum"
    install -m 755 -- "$install_tmp/jq" "$bin_dir/jq"
  fi

  local version
  version=$(runcloud --version 2>/dev/null || true)
  if [[ -z $version || $version == 0.1.* || ( $version =~ ^0\.2\.([0-9]+)$ && ${BASH_REMATCH[1]} -lt 247 ) ]]; then
    curl -fsSL https://run.cloud/install -o "$install_tmp/runcloud-install.sh"
    RUNCLOUD_NO_LOGIN=1 RUNCLOUD_INSTALL_DIR="$runcloud_home/bin" sh "$install_tmp/runcloud-install.sh"
  fi
  install_target=$(mktemp "$bin_dir/.cloud-ide.XXXXXXXX")
  install -m 600 -- "$install_tmp/$fixture_name" "$install_target"
  mv -f -- "$install_target" "$fixture_cache"
  install_target=$(mktemp "$bin_dir/.cloud-ide.XXXXXXXX")
  install -m 755 -- "$install_tmp/cloud-ide" "$install_target"
  mv -f -- "$install_target" "$bin_dir/cloud-ide"
  install_target=
  local interactive=false signed_in=true answer
  if ( : </dev/tty ) 2>/dev/null; then interactive=true; fi
  if ! runcloud account --json >/dev/null 2>&1; then
    signed_in=false
    if $interactive; then
      runcloud login </dev/tty >/dev/tty 2>/dev/tty
      runcloud account --json >/dev/null
      signed_in=true
    else
      printf 'Run runcloud login from an interactive terminal before starting the workspace.\n'
    fi
  fi
  printf 'Installed cloud-ide in %s.\n' "$bin_dir"
  if $interactive && $signed_in; then
    # The installer usually arrives on a pipe, so the answer is read from the terminal.
    printf 'Start the workspace now with iOS, Android and the editor? [Y/n] ' >/dev/tty
    read -r answer </dev/tty || answer=n
    case $answer in
      ''|[Yy]*)
        rm -rf -- "$install_tmp"
        trap - EXIT
        exec "$bin_dir/cloud-ide" up both --editor </dev/tty
        ;;
    esac
  fi
  printf 'Run these commands in your terminal:\n'
  printf "  export PATH=%q:\"\$PATH\"\n" "$bin_dir"
  printf '%s\n' '  cloud-ide up both --editor' '  cloud-ide down  # in a second terminal'
}

pack_ios() {
  local archive=$1 unpacked="$scratch/ios-unpacked" bundle='' candidate
  mkdir "$unpacked"
  tar -xzf "$archive" -C "$unpacked"
  if [[ -f $unpacked/Info.plist ]]; then
    # Expo can distribute the contents of the .app without its outer directory.
    bundle=$unpacked
  else
    for candidate in "$unpacked"/*.app "$unpacked"/*/*.app; do
      [[ -d $candidate && ${candidate%/*} != *.app ]] || continue
      [[ -z $bundle ]] || fail 'The iOS release must contain one simulator app bundle.'
      bundle=$candidate
    done
    [[ -n $bundle ]] || fail 'The iOS release must contain one simulator app bundle.'
    [[ -f $bundle/Info.plist ]] || fail 'The iOS simulator app is missing Info.plist.'
  fi
  mv -- "$bundle" "$scratch/ExpoGo.app"
  tar -czf "$scratch/Expo-Go-ios.tar.gz" -C "$scratch" ExpoGo.app
}

prepare_clients() {
  local lockfile=$1 expo sdk sdk_key platform suffix version url tag filename checksum
  expo=$(jq -er '.packages["node_modules/expo"].version | strings | select(test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))' "$lockfile") ||
    fail 'The root package-lock.json must resolve a stable Expo SDK version.'
  sdk=${expo%%.*}
  (( sdk >= 54 )) || fail "The checkout locks Expo $expo. Use Expo SDK 54 or newer."
  sdk_key="$sdk.0.0"
  printf 'Using Expo SDK %s (locked Expo %s)\n' "$sdk" "$expo"
  curl -fsSL --retry 2 https://api.expo.dev/v2/versions/latest -o "$scratch/expo-versions.json" ||
    fail 'Could not read the official Expo SDK metadata.'

  for platform in "${platforms[@]}"; do
    checkpoint
    if [[ $platform == ios ]]; then suffix=tar.gz; else suffix=apk; fi
    version=$(jq -er --arg sdk "$sdk_key" --arg platform "$platform" \
      '.data.sdkVersions[$sdk][$platform + "ClientVersion"] | strings' "$scratch/expo-versions.json") ||
      fail "Expo does not publish an Expo Go version for SDK $sdk on $platform."
    url=$(jq -er --arg sdk "$sdk_key" --arg platform "$platform" \
      '.data.sdkVersions[$sdk][$platform + "ClientUrl"] | strings' "$scratch/expo-versions.json") ||
      fail "Expo does not publish an Expo Go download for SDK $sdk on $platform."
    [[ $version =~ ^${sdk}\.[0-9]+\.[0-9]+$ ]] || fail "Expo Go on $platform does not match SDK $sdk."
    tag="Expo-Go-$version"
    filename="$tag.$suffix"
    [[ $url == "https://github.com/expo/expo-go-releases/releases/download/$tag/$filename" ]] ||
      fail "Expo Go $version on $platform has no verified download in the official release repository."
    curl -fsSL --retry 2 "https://api.github.com/repos/expo/expo-go-releases/releases/tags/$tag" -o "$scratch/expo-release.json" ||
      fail "Could not read the Expo Go $version release metadata from GitHub."
    checksum=$(jq -er --arg filename "$filename" --arg url "$url" \
      '.assets[] | select(.state == "uploaded" and .name == $filename and .browser_download_url == $url) |
       .digest | strings | select(test("^sha256:[a-f0-9]{64}$")) | sub("^sha256:"; "")' "$scratch/expo-release.json") ||
      fail "The official Expo Go $version release has no SHA-256 for $platform."

    printf 'Preparing Expo Go %s for %s\n' "$version" "$platform"
    fetch_verified "$url" "$scratch/$filename" "$checksum"
    local artifact="$scratch/$filename"
    if [[ $platform == ios ]]; then
      pack_ios "$artifact"
      artifact="$scratch/Expo-Go-ios.tar.gz"
    fi
    provision "asset-$platform" asset push "$artifact" --name "$sandbox_name-$platform"
  done
}

is_demo() {
  [[ -f "$1/App.js" && -f "$1/app.json" && -f "$1/package-lock.json" ]] &&
    jq -e '.name == "react-native-cloud-dev-example"' "$1/package.json" >/dev/null 2>&1
}

load_fixture() {
  if [[ -n $fixture_archive ]]; then return; fi
  local beside_script script_dir
  script_dir=$(cd -- "$(dirname -- "${script_source:-.}")" && pwd)
  beside_script="$script_dir/$fixture_name"
  if [[ -f $fixture_cache ]]; then
    fixture_archive=$fixture_cache
  elif [[ ${script_source##*/} == cloud-ide && $script_dir == "$bin_dir" ]]; then
    fail 'Reinstall cloud-ide to restore the workspace archive for this version.'
  elif [[ -f $beside_script ]]; then
    fixture_archive=$beside_script
  else
    fetch_verified "$production_base/$fixture_name" "$scratch/$fixture_name" "$fixture_sha"
    fixture_archive="$scratch/$fixture_name"
  fi
  verify_sha256 "$fixture_archive" "$fixture_sha" || fail 'Workspace archive checksum mismatch.'
}

prepare_demo() {
  project=$PWD
  if is_demo "$project"; then return; fi
  project="$PWD/cloud-counter"
  if is_demo "$project"; then return; fi
  [[ ! -e $project ]] || fail "Move or rename the existing $project before starting."
  load_fixture
  mkdir "$project"
  tar -xzf "$fixture_archive" -C "$project" App.js app.json package.json package-lock.json
}

case $action in
  install) install_launcher; exit 0 ;;
  down) stop_workspace; exit 0 ;;
esac
open_state
lock_state 0 || fail 'A Cloud IDE workspace is already running. Use cloud-ide down first.'
[[ -z $(active_workspace) ]] || fail 'A previous workspace still has state. Run cloud-ide down to recover it.'
scratch=$(mktemp -d "$state_root/workspace.XXXXXXXX")
printf '%s\n' "$sandbox_name" >"$scratch/name"
printf '%s\n' "$PWD" >"$scratch/export-dir"
use_workspace "$scratch"
if $editor || [[ -n $repo ]]; then touch "$scratch/remote-edit"; fi
printf '%s\n' "${scratch##*/}" >"$state_root/active"
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

if ! runcloud account --json >"$scratch/account.json" 2>"$scratch/account.error"; then
  log_failure "$scratch/account.error" 'Run runcloud login and check runcloud account.'
  exit 1
fi
if [[ -z $repo ]]; then
  prepare_demo
  prepare_clients "$project/package-lock.json"
fi
if $editor; then load_fixture; fi
checkpoint

printf 'Starting the Linux workspace\n'
sandbox_started=$SECONDS
memory=4096
if $editor; then memory=8192; fi
provision sandbox sandbox create --image runcloud/agent-base --name "$sandbox_name" \
  --cpu 2 --memory "$memory" --disk 12 --idle-pause 0 --timeout 1200 --expose 8081 --no-secrets
sandbox_id=$(receipt sandbox)
metro_host=$(jq -er '.box.hostname' "$scratch/sandbox.json") || fail 'The sandbox response did not include a Metro hostname.'
[[ $metro_host == "$sandbox_name-box.run.cloud" ]] || fail 'Unexpected Metro hostname in the sandbox response.'
printf 'Sandbox %s\n' "$sandbox_id"
deadline=$((sandbox_started + 1200))

if [[ -n $repo ]]; then
  if [[ -n $ref ]]; then
    guest 120 "git init -q '$workspace' && cd '$workspace' && git remote add origin '$repo' && git fetch --depth 1 origin '$ref' && git checkout --detach FETCH_HEAD" >"$scratch/git.log" 2>&1 || fail 'Could not fetch the requested public Git revision.'
  else
    guest 120 "git clone --depth 1 '$repo' '$workspace'" >"$scratch/git.log" 2>&1 || fail 'Could not clone the public Git repository.'
  fi
  runcloud sandbox cp "$sandbox_id" ":$workspace/package-lock.json" "$scratch/checkout-lock.json" >/dev/null 2>&1 || fail 'The checkout must contain package-lock.json.'
  prepare_clients "$scratch/checkout-lock.json"
else
  guest 20 "mkdir -p '$workspace'" >/dev/null
  for file in app.json package.json package-lock.json; do
    runcloud sandbox cp "$sandbox_id" "$project/$file" ":$workspace/$file" >/dev/null
  done
  cp "$project/App.js" "$scratch/synced.js"
  runcloud sandbox cp "$sandbox_id" "$scratch/synced.js" ":$workspace/App.js" >/dev/null
fi

printf 'Installing workspace dependencies\n'
if ! guest 360 "cd '$workspace' && npm ci --no-audit --no-fund" >"$scratch/npm.log" 2>&1; then
  log_failure "$scratch/npm.log" 'npm ci failed inside the sandbox.'
  exit 1
fi
checkpoint
# Metro needs its file watcher. CI mode disables watching.
guest 20 "cd '$workspace' && unset CI && EXPO_PACKAGER_PROXY_URL='https://$metro_host' nohup ./node_modules/.bin/expo start --go --lan --port 8081 >/tmp/cloud-counter-metro.log 2>&1 </dev/null &" >"$scratch/metro-start.log" 2>&1 || fail 'Could not start Metro.'
if ! wait_for_metro; then
  guest 10 'tail -n 10 /tmp/cloud-counter-metro.log' >"$scratch/metro.log" 2>&1 || true
  log_failure "$scratch/metro.log" 'Metro did not report ready at the workspace hostname.'
  exit 1
fi
checkpoint

if $editor; then
  printf 'Installing code-server and its extensions\n'
  prepare_editor
fi
checkpoint

for platform in "${platforms[@]}"; do
  printf 'Starting the %s device\n' "$platform"
  device_started=$SECONDS
  provision "$platform" "$platform" create --install-asset "$(receipt "asset-$platform")" \
    --display-name "Cloud Counter · $platform" --inactivity-timeout none --hard-timeout 12m
  session_id=$(receipt "$platform")
  runcloud "$platform" open-url "exps://$metro_host" --id "$session_id" --json >"$scratch/open-$platform.json" 2>"$scratch/open-$platform.error" || fail "Expo Go could not open Metro on $platform."
  printf 'Open Cloud Counter · %s in the run.cloud dashboard (%s)\n' "$platform" "$session_id"
  if (( device_started + 720 < deadline )); then deadline=$((device_started + 720)); fi
done

touch "$scratch/ready"
if $editor; then
  start_editor
elif [[ -n $repo ]]; then
  printf 'Edit in %s using runcloud sandbox shell %s\n' "$workspace" "$sandbox_id"
else
  printf 'Save %s/App.js to sync it to the workspace.\n' "$project"
fi
printf 'Press Ctrl-C to stop, or run cloud-ide down from another terminal.\n'

while (( SECONDS < deadline )); do
  sleep 1
  checkpoint
  if [[ -e $scratch/remote-edit ]]; then continue; fi
  if [[ ! -f $project/App.js ]] || cmp -s "$project/App.js" "$scratch/synced.js"; then continue; fi
  cp "$project/App.js" "$scratch/app-next.js"
  runcloud sandbox cp "$sandbox_id" "$scratch/app-next.js" ":$workspace/.App.js.next" >/dev/null
  guest 20 "mv -f '$workspace/.App.js.next' '$workspace/App.js'" >/dev/null
  mv "$scratch/app-next.js" "$scratch/synced.js"
  printf 'Synced App.js\n'
done
