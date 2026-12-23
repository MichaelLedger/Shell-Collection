#!/bin/bash
# Preview is read-only.
# Removing or moving listed paths requires separate final confirmation.
set -o pipefail
export LC_ALL=C
unset CDPATH

stop() {
  printf '%s\n' "$*" >&2
  exit 1
}

usage() {
  printf '%s\n' \
    'storage-cleanup.command                 Preview the full reviewed plan' \
    'storage-cleanup.command --delete        Choose caches, DerivedData, older symbols and simulators for deletion. Cursor globalStorage and History are separate choices.' \
    'storage-cleanup.command --delete-caches Choose reviewed build, Xet, and AI IDE caches for permanent deletion' \
    'storage-cleanup.command --hold          Choose reviewed caches and older symbols to move to a holding folder' \
    'storage-cleanup.command --hold-caches   Choose reviewed build, Xet, and AI IDE caches to move' \
    'storage-cleanup.command --help          Show usage'
}

mode=${1:---preview}
operation=hold
caches_only=0
(( $# <= 1 )) || stop 'Pass one option. Use --help for the available modes.'
case "$mode" in
  --help|-h) usage; exit 0 ;;
  --preview) ;;
  --delete|--delete-caches|--hold|--hold-caches)
    [[ -t 0 && -t 1 ]] || stop 'File changes require an interactive terminal.'
    ;;
  *) usage >&2; exit 2 ;;
esac
case "$mode" in --delete|--delete-caches) operation=delete ;; esac
case "$mode" in --delete-caches|--hold-caches) caches_only=1 ;; esac

uid=$(/usr/bin/id -u) || stop 'Cannot identify the current user.'
username=$(/usr/bin/id -un) || stop 'Cannot identify the current user.'
[[ "$uid" != 0 && "$HOME" == /Users/* ]] || stop 'Run as your usual Mac account, without sudo.'

device_root="$HOME/Library/Developer/Xcode/iOS DeviceSupport"
old_devices=()
xet_root="$HOME/.cache/huggingface/xet"
xet_chunks="$xet_root/https___cas_serv-tGqkUaZf_CBPHQ6h/chunk-cache"
codex_cache="$HOME/Library/Caches/Codex"
cursor_support="$HOME/Library/Application Support/Cursor"
cursor_user="$cursor_support/User"
cursor_build_cache="$cursor_support/CachedData"
ai_ide_targets=()
developer_targets=()
temp_root='/private/tmp'
temp_build_roots=()
temp_children=(
  Build/Intermediates.noindex CompilationCache.noindex FocusedModuleCache Index.noindex ModuleCache.noindex
  SDKExplicitPrecompiledModules SDKStatCaches.noindex
)
derived_data_root="$HOME/Library/Developer/Xcode/DerivedData"
simulator_root="$HOME/Library/Developer/CoreSimulator/Devices"
holding_parent="$HOME/Library/Application Support"
holding_root="$holding_parent/Storage Cleanup Hold"

is_reviewed_target() {
  local item="$1" root child old_device cache
  case "$item" in
    "$HOME/Downloads"|"$HOME/Downloads/"*) return 1 ;;
    "$HOME/Library/Caches/org.swift.swiftpm"|"$HOME/Library/Caches/org.swift.swiftpm/"*) return 1 ;;
    /|"$temp_root"|/tmp|"$HOME"|"$xet_root"|"$device_root") return 1 ;;
  esac
  [[ "$item" == "$xet_chunks" ]] && return 0
  if [[ "$mode" == --delete || "$mode" == --preview ]]; then
    [[ "$item" == "$cursor_user/globalStorage" || "$item" == "$cursor_user/History" ]] && return 0
    for cache in "${developer_targets[@]}"; do
      [[ "$item" == "$cache" ]] && return 0
    done
    if [[ "$item" == "$derived_data_root" ]] || is_simulator_target "$item"; then
      return 0
    fi
  fi
  for cache in "${ai_ide_targets[@]}"; do
    [[ "$item" == "$cache" ]] && return 0
  done
  for old_device in "${old_devices[@]}"; do
    [[ "$item" == "$old_device" && "$caches_only" == 0 ]] && return 0
  done
  for root in "${temp_build_roots[@]}"; do
    for child in "${temp_children[@]}"; do
      [[ "$item" == "$root/$child" ]] && return 0
    done
  done
  return 1
}

identity() {
  local item="$1" parent="${1%/*}" physical metadata filesystem inode owner modified
  [[ -d "$item" && ! -L "$item" ]] || return 1
  physical=$(cd -P -- "$item" && pwd -P) || return 1
  [[ "$physical" == "$item" ]] || return 1
  metadata=$(/usr/bin/stat -f '%d %i %u %m' "$item") || return 1
  read -r filesystem inode owner modified <<< "$metadata"
  [[ "$owner" == "$uid" && "$filesystem" == "$(/usr/bin/stat -f '%d' "$parent")" ]] || return 1
  printf '%s:%s:%s:%s\n' "$filesystem" "$inode" "$owner" "$modified"
}

device_support_ready() {
  local item="$1" architecture
  identity "$item" >/dev/null || return 1
  for architecture in arm64e arm64; do
    if [[ -f "$item/$architecture/.finalized" && ! -L "$item/$architecture/.finalized" ]] &&
      identity "$item/$architecture/Symbols" >/dev/null; then
      return 0
    fi
  done
  [[ ! -e "$item/arm64e" && ! -L "$item/arm64e" && ! -e "$item/arm64" && ! -L "$item/arm64" &&
    -f "$item/Info.plist" && ! -L "$item/Info.plist" ]] &&
    /usr/bin/plutil -lint "$item/Info.plist" >/dev/null &&
    identity "$item/Symbols" >/dev/null
}

device_support_plan() {
  local item model version ready
  local name_pattern='^([[:alnum:]]+,[0-9]+) ([0-9]{1,5}(\.[0-9]{1,5}){0,3}) \([[:alnum:]]+\)$'
  for item in "$device_root"/*; do
    [[ -d "$item" || -L "$item" ]] || continue
    [[ "${item##*/}" =~ $name_pattern ]] || continue
    model=${BASH_REMATCH[1]}
    version=${BASH_REMATCH[2]}
    ready=0
    if device_support_ready "$item"; then
      ready=1
    fi
    printf '%s\t%s\t%s\t%s\n' "$model" "$version" "$ready" "$item"
  done | /usr/bin/awk -F '\t' '
    {
      split($2, parts, "[.]")
      version = sprintf("v%05d%05d%05d%05d", parts[1], parts[2], parts[3], parts[4])
      model[NR] = $1
      rank[NR] = version
      ready[NR] = $3
      path[NR] = $4
      if (version > latest[$1]) {
        latest[$1] = version
        latest_ready[$1] = $3
      } else if (version == latest[$1] && $3) {
        latest_ready[$1] = 1
      }
    }
    END {
      for (i = 1; i <= NR; i++) {
        action = "keep"
        if (!ready[i] || !latest_ready[model[i]]) action = "unverified"
        else if (rank[i] < latest[model[i]]) action = "offer"
        printf "%s\t%s\n", action, path[i]
      }
    }
  '
}

workspace_path() {
  local plist="$1/info.plist"
  [[ -f "$plist" && ! -L "$plist" ]] || return 1
  /usr/bin/plutil -extract WorkspacePath raw -o - "$plist" 2>/dev/null
}

is_xcode_build_root() {
  local root="$1" plist="$1/info.plist" log="$1/build.log" project
  [[ "$root" != *$'\n'* ]] && identity "$root" >/dev/null || return 1
  if [[ -e "$plist" || -L "$plist" ]]; then
    project=$(workspace_path "$root") || return 1
    case "$project" in
      "$HOME/"*.xcodeproj|"$HOME/"*.xcworkspace) identity "$project" >/dev/null ;;
      *) return 1 ;;
    esac
    return
  fi
  # Some Wrenda builds pass -derivedDataPath without writing info.plist.
  [[ -f "$log" && ! -L "$log" ]] || return 1
  XCODE_BUILD_ROOT="$root" /usr/bin/awk '
    index($0, "/xcodebuild -project PhotoBooks/Wrenda.xcodeproj ") &&
      (index($0, " -derivedDataPath " ENVIRON["XCODE_BUILD_ROOT"] " ") ||
       index($0, " -derivedDataPath \"" ENVIRON["XCODE_BUILD_ROOT"] "\" ")) { found = 1 }
    END { exit !found }
  ' "$log"
}

protected_entry() {
  # Whole DerivedData deletion explicitly includes package checkouts and build artifacts.
  [[ "$1" == "$derived_data_root" ]] && return 0
  local exclusions=() extra=()
  case "$1" in
    "$HOME/Documents/Codex/"*)
      extra=( -iname HEAD -o -iname checkouts -o -iname repositories -o -iname 'state.vscdb*' -o -iname 'thread_history*.sqlite*' -o )
      ;;
  esac
  if is_simulator_target "$1"; then
    # CoreSimulator creates these placeholders while managing installed apps.
    exclusions=( ! \( \
      -path "$1/data/Containers/Bundle/Application/*/SerializedPlaceholder.ipa" -o \
      -path "$1/data/Library/Caches/com.apple.containermanagerd/Dead/*/SerializedPlaceholder.ipa" \
    \) )
  fi
  /usr/bin/find -x "$1" -mindepth 1 \( \
    "${extra[@]}" -name .git -o -name .svn -o -name SourcePackages -o \
    -iname '*.xcarchive' -o -iname '*.ipa' -o -iname '*.dsym' -o \
    -iname '*.xcodeproj' -o -iname '*.xcworkspace' -o \
    -iname '*.patch' -o -iname '*.diff' -o -iname '*.ips' -o -iname '*.crash' -o \
    -iname '*.p12' -o -iname '*.mobileprovision' \
  \) "${exclusions[@]}" -print -quit
}

check_holding_volume() {
  local source_device holding_device
  source_device=$(/usr/bin/stat -f '%d' "$1") || stop "Could not verify the volume for $1"
  holding_device=$(/usr/bin/stat -f '%d' "$2") || stop 'Could not verify the holding folder’s volume.'
  [[ "$source_device" == "$holding_device" ]] || stop "Target and holding folder are on different volumes: $1"
}

check_nested_mounts() {
  local mounted
  mounted=$(/sbin/mount | /usr/bin/awk -v item="$1" '
    {
      separator = index($0, " on ")
      if (!separator) next
      location = substr($0, separator + 4)
      sub(/ \([^()]*\)$/, "", location)
      sub(/^\/System\/Volumes\/Data\//, "/", location)
      sub(/^\/tmp\//, "/private/tmp/", location)
      if (location == item || index(location, item "/") == 1) print location
    }
  ') || stop 'Could not verify mounted volumes.'
  [[ -z "$mounted" ]] || stop "Target contains a mounted volume: $mounted"
}

targets=()
identities=()
sizes_kib=()
activity_roots=()
group_roots=()
target_labels=()
total_kib=0

measure_kib() {
  local measurement kib
  measurement=$(/usr/bin/du -skx "$1") || return 1
  kib=${measurement%%$'\t'*}
  [[ "$kib" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$kib"
}

format_size() {
  /usr/bin/awk -v kib="$1" 'BEGIN {
    bytes = kib * 1024
    if (bytes >= 1000000000) printf "%.2f GB", bytes / 1000000000
    else if (bytes >= 1000000) printf "%.2f MB", bytes / 1000000
    else if (bytes >= 1000) printf "%.2f KB", bytes / 1000
    else printf "%.0f B", bytes
  }'
}

inspect_target() {
  local item="$1" before="$2" after kib protected
  [[ "$(identity "$item")" == "$before" ]] || stop "Directory changed before scanning: $item"
  protected=$(protected_entry "$item") || stop "Could not check contents: $item"
  if [[ -n "$protected" ]]; then
    printf '  Skipping %s because it contains %s\n' "$item" "$protected" >&2
    return 2
  fi
  kib=$(measure_kib "$item") || stop "Could not measure: $item"
  after=$(identity "$item") || stop "Directory changed while scanning: $item"
  [[ "$before" == "$after" ]] || stop "Directory changed while scanning: $item"
  printf '%s\n' "$kib"
}

add_target() {
  local item="$1" check_root="${2:-$1}" before kib=''
  local group_root="${3:-$check_root}"
  is_reviewed_target "$item" || stop "Path is outside the reviewed list: $item"
  if [[ ! -e "$item" && ! -L "$item" ]]; then
    return 0
  fi
  before=$(identity "$item") || stop "Unsafe or unexpected directory: $item"
  if [[ "$mode" == --preview || "${5-}" != deferred ]]; then
    kib=$(inspect_target "$item" "$before")
    case $? in
      0) ;;
      2) return 0 ;;
      *) exit 1 ;;
    esac
  fi
  targets+=("$item")
  identities+=("$before")
  sizes_kib+=("$kib")
  activity_roots+=("$check_root")
  group_roots+=("$group_root")
  target_labels+=("${4-}")
  total_kib=$((total_kib + kib))
}

# Output only fixed categories and tab-separated paths. Reports never enter targets.
developer_inventory() {
  /usr/bin/python3 -I - "$HOME" "${temp_children[@]}" <<'PY'
from pathlib import Path
import os
import plistlib
import re
import sys
from xml.parsers.expat import ExpatError

home = Path(sys.argv[1])
codex = home / "Documents/Codex"
swiftpm = home / "Library/Caches/org.swift.swiftpm"
cursor = home / "Library/Application Support/Cursor/User"
reports = {}
builds = {}

def local(path):
    return str(path).isprintable() and path.exists() and os.path.realpath(path) == str(path)

def report(label, path):
    if local(path):
        reports[path] = label

def cache(root, path):
    try:
        if path.is_dir() and local(path) and any(path.iterdir()):
            builds[path] = root
    except OSError as error:
        print(f"Skipping unreadable cache: {error}", file=sys.stderr)

def xcode(root, activity):
    info = root / "info.plist"
    if not local(info) or not info.is_file():
        return
    try:
        with info.open("rb") as stream:
            project = Path(plistlib.load(stream)["WorkspacePath"])
        if home not in project.parents or not project.is_dir() or not local(project):
            return
    except (OSError, ValueError, KeyError, TypeError, ExpatError, plistlib.InvalidFileException):
        return
    for child in sys.argv[2:]:
        cache(activity, root / child)
    report("Package sources", root / "SourcePackages")

def project_build(root):
    if not local(root) or not root.is_dir():
        return
    # A .build directory can also contain maintained source or deployment scripts.
    for build in (root, root / "index-build"):
        if not any(local(f) and f.is_file() for f in (build / "workspace-state.json", build / "build.db")):
            continue
        for name in ("artifacts", "ModuleCache.noindex", "memory-image-cache"):
            cache(root, build / name)
        for triple in build.glob("*-apple-*"):
            if re.fullmatch(r"(arm64e?|x86_64)-apple-[a-z0-9-]+", triple.name):
                for name in ("debug", "release"):
                    cache(root, triple / name)
        for name in ("repositories", "checkouts"):
            report("Package sources", build / name)
    for info in root.glob("*/info.plist"):
        if info.parent.name not in ("checkouts", "repositories", "artifacts"):
            xcode(info.parent, root)
    out = root / "out"
    if (out / "Intermediates.noindex").is_dir() and (out / "Products").is_dir():
        for child in sys.argv[2:]:
            cache(root, out / Path(child).name)

for work in sorted(codex.glob("*/*/work")):
    if not local(work):
        continue
    for parent, dirs, files in os.walk(work):
        root = Path(parent)
        if ".git" in dirs or ".git" in files:
            report("Codex checkout", root)
        if ".build" in dirs:
            project_build(root / ".build")
        if "info.plist" in files:
            xcode(root, root)
        dirs[:] = [d for d in dirs if d not in (".git", ".build", "SourcePackages", "node_modules", "Build",
                                                 "checkouts", "repositories", "worktrees")
                   and not d.endswith(".noindex") and not os.path.ismount(root / d)]
for name in ("artifacts", "manifests"):
    report("SwiftPM cache", swiftpm / name)
report("Package repositories", swiftpm / "repositories")
for path, root in sorted(builds.items()):
    print("cache", root, path, sep="\t")

for app in (home / ".codex", home / ".cursor"):
    for path in sorted(app.glob("worktrees/*/*")):
        if path.is_dir():
            report("Worktree", path)
for path in (home / ".codex/sessions", home / ".codex/archived_sessions", home / ".cursor/chats",
             home / ".cursor/projects", cursor / "workspaceStorage",
             *(home / ".codex").glob("thread_history*.sqlite*")):
    report("History and state", path)
report("Update staging", home / "Library/Caches/com.openai.codex/org.sparkle-project.Sparkle/Installation")
for path in (home / ".cache/codex-runtimes", home / ".local/share/cursor-agent/versions",
             home / ".codex/.tmp", home / ".codex/cache", home / ".cursor/extensions"):
    report("App-managed files", path)
for path in (cursor / "globalStorage").glob("state.vscdb*"):
    report("Cursor database", path)
for path in (cursor / "globalStorage/anysphere.cursor-agent-worker/agent-cli").glob("cursor-agent-*.tar.gz"):
    report("Agent installer", path)
for path, label in reports.items():
    print("report", label, path, sep="\t")
PY
}

collect_developer_targets() {
  local plan kind root item kib cursor_details=0
  plan=$(developer_inventory) || stop 'Could not scan developer storage.'
  printf '\nReport only (excluded from cleanup totals)\n'
  while IFS=$'\t' read -r kind root item; do
    case "$kind" in
      report)
        kib=$(measure_kib "$item") || continue
        if [[ "$item" == "$cursor_user/globalStorage/"* && "$cursor_details" == 0 ]]; then
          printf '\nFiles included if you delete Cursor globalStorage (already counted in the folder size)\n'
          cursor_details=1
        fi
        [[ "$root" == 'Package sources' && "$kib" == 0 ]] && continue
        printf '%12s   %s | %s\n' "$(format_size "$kib")" "$root" "$item"
        ;;
      cache)
        identity "$item" >/dev/null || continue
        developer_targets+=("$item")
        add_target "$item" "$root" "$root"
        ;;
    esac
  done <<< "$plan"
}

installed_cursor_commits() {
  local app commit found=0
  for app in /Applications/Cursor.app "$HOME/Applications/Cursor.app"; do
    [[ -e "$app" || -L "$app" ]] || continue
    commit=$(/usr/bin/plutil -extract commit raw -o - "$app/Contents/Resources/app/product.json" 2>/dev/null) ||
      return 1
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 1
    printf '%s\n' "$commit"
    found=1
  done
  (( found ))
}

collect_ai_ide_targets() {
  local profile build commits newest=''
  local builds=()
  for profile in "$codex_cache/Default" "$codex_cache/codex-browser-app" "$codex_cache/Default/Partitions"/* \
    "$cursor_support" "$cursor_support/Partitions"/*; do
    [[ -d "$profile" ]] || continue
    ai_ide_targets+=("$profile/Cache" "$profile/Code Cache")
  done

  for build in "$cursor_build_cache"/*; do
    [[ "${build##*/}" =~ ^[0-9a-f]{40}$ ]] && identity "$build" >/dev/null || continue
    builds+=("$build")
    if [[ -z "$newest" || "$build" -nt "$newest" ]]; then
      newest="$build"
    fi
  done
  (( ${#builds[@]} > 0 )) || return 0
  if ! commits=$(installed_cursor_commits); then
    printf '  Skipping Cursor build caches because the installed build could not be verified.\n'
    return 0
  fi
  for build in "${builds[@]}"; do
    if [[ "$build" != "$newest" && $'\n'"$commits"$'\n' != *$'\n'"${build##*/}"$'\n'* ]]; then
      ai_ide_targets+=("$build")
    fi
  done
}

is_simulator_target() {
  local item="$1" uuid="${1##*/}"
  [[ "$item" == "$simulator_root/$uuid" &&
    "$uuid" =~ ^[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}$ ]]
}

simulators_missing_runtimes() {
  /usr/bin/xcrun simctl --set "$simulator_root" list -j |
    SIMULATOR_ROOT="$simulator_root" /usr/bin/perl -MJSON::PP -0777 -ne '
      my $inventory = decode_json($_);
      my $runtimes = $inventory->{runtimes};
      my $devices = $inventory->{devices};
      die "Missing simulator runtime inventory\n" unless ref($runtimes) eq "ARRAY" && ref($devices) eq "HASH";
      my %installed = map { $_->{identifier} => 1 } @$runtimes;
      for my $runtime (sort keys %$devices) {
        next if $installed{$runtime};
        next unless $runtime =~ /\Acom\.apple\.CoreSimulator\.SimRuntime\.iOS-([0-9]+(?:-[0-9]+){0,2})(?:-[A-Za-z0-9-]+)?\z/;
        (my $version = $1) =~ tr/-/./;
        for my $device (@{$devices->{$runtime}}) {
          my $uuid = $device->{udid} // "";
          next unless $uuid =~ /\A[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}\z/;
          next unless ($device->{state} // "") eq "Shutdown"
            && exists($device->{isAvailable}) && !$device->{isAvailable}
            && ($device->{dataPath} // "") eq "$ENV{SIMULATOR_ROOT}/$uuid/data";
          print "$uuid\tiOS $version\n";
        }
      }
    '
}

add_simulator_targets() {
  local devices uuid label item
  [[ -d "$simulator_root" ]] || return 0
  printf '\nChecking which iOS simulator runtimes are missing.\n'
  if devices=$(simulators_missing_runtimes); then
    if [[ "$mode" == --preview && -n "$devices" ]]; then
      printf 'Measuring simulators with missing iOS runtimes for preview. This can take a while.\n'
    fi
    while IFS=$'\t' read -r uuid label; do
      item="$simulator_root/$uuid"
      is_simulator_target "$item" && identity "$item" >/dev/null || continue
      add_target "$item" "$item" "$item" "$label" deferred
    done <<< "$devices"
  else
    printf '  Skipping simulator devices because Xcode could not verify the runtime inventory.\n'
  fi
}

display_target_size() {
  local kib="${sizes_kib[$1]}"
  if [[ -n "$kib" ]]; then
    format_size "$kib"
  else
    printf 'size pending'
  fi
}

is_target_group() {
  local index="$1" root
  root=${group_roots[$index]}
  [[ "$root" != "$xet_root" && "${targets[$index]}" == "$root/"* ]]
}

print_targets() {
  local index root label previous_root=''
  for index in "$@"; do
    root=${group_roots[$index]}
    label=${targets[$index]}
    if is_target_group "$index"; then
      if [[ "$root" != "$previous_root" ]]; then
        printf '\n%s/\n' "$root"
      fi
      label=${label#"$root/"}
    fi
    if [[ -n "${target_labels[$index]}" ]]; then
      label="${target_labels[$index]} | $label"
    fi
    printf '%12s   %s\n' "$(display_target_size "$index")" "$label"
    previous_root=$root
  done
}

select_targets() {
  local index
  for index in "$@"; do
    selected+=("$index")
    selected_roots+=("${activity_roots[$index]}")
    selected_kib=$((selected_kib + sizes_kib[index]))
  done
}

choose_path() {
  local index="$1" label="$2" answer
  while :; do
    printf '%s %s (%s)%s? [y/N] ' "$choose_verb" "$label" "$(display_target_size "$index")" "$choose_destination"
    IFS= read -r answer || stop 'Cancelled.'
    case "$answer" in
      y|Y) select_targets "$index"; return 0 ;;
      n|N|'') return 0 ;;
      *) printf 'Enter y or n.\n' ;;
    esac
  done
}

inspect_selected_targets() {
  local index item kib
  local pending=("${selected[@]}")
  selected=()
  selected_roots=()
  selected_kib=0
  for index in "${pending[@]}"; do
    if [[ -z "${sizes_kib[$index]}" ]]; then
      item=${targets[$index]}
      printf 'Measuring selected path: %s\n' "$item"
      kib=$(inspect_target "$item" "${identities[$index]}")
      case $? in
        0) sizes_kib[$index]=$kib ;;
        2) continue ;;
        *) exit 1 ;;
      esac
    fi
    select_targets "$index"
  done
}

choose_target_group() {
  local root="$1" index total=0 answer
  shift
  print_targets "$@"
  for index in "$@"; do
    total=$((total + sizes_kib[index]))
  done
  while :; do
    printf '%s these %d listed paths (%s)%s? [y/N/s] ' "$choose_verb" "$#" "$(format_size "$total")" "$choose_destination"
    IFS= read -r answer || stop 'Cancelled.'
    case "$answer" in
      y|Y) select_targets "$@"; return 0 ;;
      n|N|'') return 0 ;;
      s|S)
        for index in "$@"; do
          choose_path "$index" "${targets[$index]#"$root/"}"
        done
        return 0
        ;;
      *) printf 'Enter y for all listed paths, n to skip, or s to choose individually.\n' ;;
    esac
  done
}

choose_simulator_groups() {
  local index="$1" runtime answer
  local group=()
  (( index < ${#targets[@]} )) || return 0
  printf '\nChoose simulator groups with missing iOS runtimes.\n'
  printf 'Deleting a simulator also deletes its installed apps and data.\n'
  while (( index < ${#targets[@]} )); do
    runtime=${target_labels[$index]}
    group=()
    while (( index < ${#targets[@]} )) && [[ "${target_labels[$index]}" == "$runtime" ]]; do
      group+=("$index")
      (( index += 1 ))
    done
    while :; do
      printf 'Permanently delete %d simulator device(s) for missing runtime %s? [y/N] ' "${#group[@]}" "$runtime"
      IFS= read -r answer || stop 'Cancelled.'
      case "$answer" in
        y|Y) select_targets "${group[@]}"; break ;;
        n|N|'') break ;;
        *) printf 'Enter y or n.\n' ;;
      esac
    done
  done
}

find_busy_roots() {
  local paths report=roots
  if [[ "$1" == --pids || "$1" == --quit-pids || "$1" == --cursor-pids ]]; then
    report=${1#--}
    shift
  fi
  paths=$(printf '%s\n' "$@")
  /usr/sbin/lsof -nP -a -u "$username" -Fpcfatn |
    CLEANUP_SCAN_PATHS="$paths" CLEANUP_DERIVED_DATA="$derived_data_root" CLEANUP_CURSOR_USER="$cursor_user" \
    /usr/bin/awk -v report="$report" '
      BEGIN {
        n = split(ENVIRON["CLEANUP_SCAN_PATHS"], paths, "\n")
        for (i = 1; i <= n; i++) {
          if (known[paths[i]]++) continue
          roots[++count] = paths[i]
        }
      }
      /^p/ {pid = substr($0, 2); processes++; next}
      /^c/ {command = substr($0, 2); next}
      /^f/ {descriptor = substr($0, 2); access = ""; type = ""; next}
      /^a/ {access = substr($0, 2); next}
      /^t/ {type = substr($0, 2); next}
      /^n\// {
        name = substr($0, 2)
        sub(/^\/System\/Volumes\/Data\//, "/", name)
        sub(/^\/tmp\//, "/private/tmp/", name)
        # Include idle Cursor helpers that could reopen the profile.
        if (report == "cursor-pids" && descriptor == "txt" &&
            name ~ /\/Cursor\.app\/Contents\/(MacOS\/Cursor|Frameworks\/Cursor Helper[^\/]*\.app\/Contents\/MacOS\/Cursor Helper[^\/]*)$/) {
          if (!holder[pid]++) print pid
          next
        }
        # These services can reopen DerivedData through child processes.
        if (report == "quit-pids" && descriptor == "txt" &&
            (name ~ /\/Xcode Service\.app\/Contents\/MacOS\/Xcode Service$/ ||
             name ~ /\/GitHub Copilot for Xcode Extension\.app\/Contents\/MacOS\/GitHub Copilot for Xcode Extension$/)) {
          if (!holder[pid]++) print pid
          next
        }
        if (descriptor == "txt" &&
            name == "/System/Library/PrivateFrameworks/StorageManagement.framework/PlugIns/DeveloperStorageExtension.appex/Contents/MacOS/DeveloperStorageExtension") {
          storage_reader[pid] = 1
        }
        for (i = 1; i <= count; i++) {
          if (roots[i] != "" && (name == roots[i] || index(name, roots[i] "/") == 1)) {
            if (roots[i] == ENVIRON["CLEANUP_CURSOR_USER"] && descriptor == "cwd" && command == "zsh") continue
            if (roots[i] == ENVIRON["CLEANUP_DERIVED_DATA"] &&
                ((descriptor == "cwd" && command ~ /^(zsh|bash|sh|fish|dash|ksh|tcsh|csh)$/) ||
                 (storage_reader[pid] && access == "r" && type == "DIR"))) continue
            if (report != "roots") {
              if (!holder[pid]++) print pid
              next
            }
            key = pid SUBSEP roots[i]
            if (!seen[key]++) {
              if (!reported++) print "\nOpen files were detected:" > "/dev/stderr"
              print command, "(PID " pid ")", roots[i] > "/dev/stderr"
            }
            if (!busy[roots[i]]++) print roots[i]
          }
        }
      }
      END {if (!processes) exit 1}
    '
}

check_open_files() {
  local busy
  busy=$(find_busy_roots "$@") || {
    printf 'Could not verify open files.\n' >&2
    return 2
  }
  [[ -z "$busy" ]]
}

skip_busy_selections() {
  local index busy root
  local roots=()
  local pending=("${selected[@]}")
  for root in "${selected_roots[@]}"; do
    [[ "$root" == "$derived_data_root" || "$root" == "$cursor_user" ]] || roots+=("$root")
  done
  (( ${#roots[@]} > 0 )) || return 0
  busy=$(find_busy_roots "${roots[@]}") || stop 'Could not verify open files for the selected paths.'
  [[ -n "$busy" ]] || return 0
  selected=()
  selected_roots=()
  selected_kib=0
  for index in "${pending[@]}"; do
    if [[ $'\n'"$busy"$'\n' == *$'\n'"${activity_roots[$index]}"$'\n'* ]]; then
      printf '  Skipping %s because it is in use.\n' "${targets[$index]}"
    else
      select_targets "$index"
    fi
  done
}

derived_data_holder_app() {
  local pid="$1" process owner executable expected bundle_id
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  process=$(/bin/ps -ww -p "$pid" -o uid= -o comm=) || return 1
  read -r owner executable <<< "$process"
  [[ "$owner" == "$uid" ]] || return 1
  case "$executable" in
    /*/Contents/MacOS/Xcode) expected=com.apple.dt.Xcode ;;
    /*.app/Contents/Developer/Library/Xcode/Agents/Xcode\ Service.app/Contents/MacOS/Xcode\ Service)
      expected=com.apple.dt.mcp-server ;;
    /*.app/Contents/SharedFrameworks/SourceKit.framework/Versions/*/XPCServices/com.apple.dt.SKAgent.xpc/Contents/MacOS/com.apple.dt.SKAgent)
      expected=com.apple.dt.SKAgent ;;
    /*.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/*/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService)
      expected=com.apple.dt.SWBBuildService ;;
    /*/Contents/MacOS/GitHub\ Copilot\ for\ Xcode\ Extension) expected=com.github.CopilotForXcode.ExtensionService ;;
    *) return 1 ;;
  esac
  bundle_id=$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - \
    "${executable%/MacOS/*}/Info.plist" 2>/dev/null) || return 1
  [[ "$bundle_id" == "$expected" ]] || return 1
  printf '%s\n' "$executable"
}

force_quit_derived_data_holders() {
  local busy pid executable index attempt
  local pids=() executables=()
  busy=$(find_busy_roots --quit-pids "$derived_data_root") || return 2
  [[ -n "$busy" ]] || return 0
  while IFS= read -r pid; do
    if ! executable=$(derived_data_holder_app "$pid"); then
      printf '  Leaving unverified DerivedData holder (PID %s) running.\n' "$pid"
      return 1
    fi
    pids+=("$pid")
    executables+=("$executable")
  done <<< "$busy"
  for index in "${!pids[@]}"; do
    pid=${pids[$index]}
    # A helper may have exited with its parent. The rescan still checks all holders.
    executable=$(derived_data_holder_app "$pid") || continue
    [[ "$executable" == "${executables[$index]}" ]] || return 1
    printf 'Force-quitting %s (PID %s) to release DerivedData.\n' "${executable##*/}" "$pid"
    kill -KILL "$pid" || return 1
  done
  for attempt in 1 2 3 4 5; do
    busy=$(find_busy_roots --pids "$derived_data_root") || return 2
    [[ -n "$busy" ]] || return 0
    /bin/sleep 1
  done
  return 1
}

force_quit_cursor_holders() {
  local busy attempt
  busy=$(find_busy_roots --cursor-pids "$cursor_user") || return 2
  [[ -n "$busy" ]] || return 0
  /usr/bin/python3 -I - "$cursor_user" "$busy" <<'PY' || return 1
import ctypes
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys

# ps may show the cursor-agent launcher even when the running binary is Node.
libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
versions = Path(sys.argv[1]) / "globalStorage/anysphere.cursor-agent-worker/agent-cli/.local/share/cursor-agent/versions"
apps = (Path("/Applications/Cursor.app"), Path.home() / "Applications/Cursor.app")
helpers = ("Cursor Helper", "Cursor Helper (GPU)", "Cursor Helper (Plugin)", "Cursor Helper (Renderer)")

def identity(pid):
    info = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "uid=", "-o", "lstart="],
                          stdout=subprocess.PIPE, text=True)
    if info.returncode or not info.stdout.strip():
        return None
    owner, started = info.stdout.split(maxsplit=1)
    path = ctypes.create_string_buffer(4096)
    if int(owner) != os.getuid() or libproc.proc_pidpath(pid, path, len(path)) <= 0:
        return None
    exe = Path(os.fsdecode(path.value))
    if exe.name == "node" and exe.parent.parent == versions:
        return exe, started
    for app in apps:
        main = app / "Contents/MacOS/Cursor"
        if exe != main and not (exe.name in helpers and
                exe == app / "Contents/Frameworks" / (exe.name + ".app") / "Contents/MacOS" / exe.name):
            continue
        with (app / "Contents/Info.plist").open("rb") as f:
            if plistlib.load(f).get("CFBundleIdentifier") == "com.todesktop.230313mzl4w4u92":
                return exe, started
    return None

# Verify the entire set before signaling anyone. Recheck for PID reuse.
targets = {}
for line in sys.argv[2].splitlines():
    pid = int(line)
    target = identity(pid) if pid > 1 else None
    if not target:
        raise SystemExit(f"Leaving unverified Cursor profile holder (PID {pid}) running.")
    targets[pid] = target
# Stop the main app first so it cannot restart helpers.
for pid in sorted(targets, key=lambda pid: targets[pid][0].name != "Cursor"):
    target = targets[pid]
    if identity(pid) != target:
        continue
    print(f"Force-quitting {target[0].name} (PID {pid}) to release Cursor user data.", flush=True)
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
PY
  for attempt in 1 2 3 4 5; do
    busy=$(find_busy_roots --cursor-pids "$cursor_user") || return 2
    [[ -n "$busy" ]] || return 0
    /bin/sleep 1
  done
  return 1
}

print_action_summary() {
  printf '\n%s summary\n' "$summary_title"
  print_targets "${completed[@]}"
  printf 'Paths %s: %d. Total size: %s (measured before the operation).\n' \
    "$completed_verb" "${#completed[@]}" "$(format_size "$completed_kib")"
  if [[ "$operation" == hold ]] && (( ${#completed[@]} > 0 )); then
    printf 'Holding batch: %s\n' "$holding_batch"
    printf 'Each item retains its original directory structure inside the batch.\n'
    printf 'The holding folder is on this disk. Moving into it does not free disk space.\n'
  fi
}

update_simulator_device_set() {
  /usr/bin/python3 - "$simulator_root" "${deleted_simulator_ids[@]}" <<'PY'
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile

root = Path(sys.argv[1])
deleted = {uuid.upper() for uuid in sys.argv[2:]}
path = root / "device_set.plist"
uuid_pattern = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", re.IGNORECASE)


def refers_to_deleted(value):
    if isinstance(value, str):
        return value.upper() in deleted
    if isinstance(value, dict):
        return any(refers_to_deleted(key) or refers_to_deleted(item) for key, item in value.items())
    if isinstance(value, list):
        return any(refers_to_deleted(item) for item in value)
    return False


def fingerprint(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


def is_stale_device(value, present):
    return (isinstance(value, str) and uuid_pattern.fullmatch(value)
            and value.upper() not in present)

# Lock the current file and verify its identity before atomically replacing it.
for attempt in range(3):
    with os.fdopen(os.open(path, os.O_RDWR | os.O_NOFOLLOW), "rb") as original:
        fcntl.flock(original, fcntl.LOCK_EX)
        before = os.fstat(original.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_uid != os.getuid():
            raise SystemExit(f"Unexpected device-set file: {path}")
        content = original.read()
        if fingerprint(path.lstat()) != fingerprint(before):
            continue
        inventory = json.loads(subprocess.check_output([
            "/usr/bin/xcrun", "simctl", "--set", str(root), "list", "devices", "-j",
        ]))["devices"]
        registered = {device["udid"].upper() for group in inventory.values() for device in group}
        present = registered | {entry.name.upper() for entry in root.iterdir()}
        if deleted & present:
            raise SystemExit("A deleted simulator is still registered or has a data folder. Device-set metadata was left untouched.")
        metadata = plistlib.loads(content)
        defaults = metadata.get("DefaultDevices", {})
        pairs = metadata.get("DevicePairs", {})
        removed = 0
        for devices in defaults.values():
            if isinstance(devices, dict):
                for kind, uuid in list(devices.items()):
                    if is_stale_device(uuid, present):
                        del devices[kind]
                        removed += 1
        for pair_id, pair in list(pairs.items()):
            missing_member = isinstance(pair, dict) and any(
                is_stale_device(pair.get(key), present) for key in ("companion", "gizmo")
            )
            if missing_member or refers_to_deleted(pair_id) or refers_to_deleted(pair):
                del pairs[pair_id]
                removed += 1
        if not removed:
            print(f"Simulator device-set metadata is current: {path}")
            break
        fmt = plistlib.FMT_BINARY if content.startswith(b"bplist00") else plistlib.FMT_XML
        with tempfile.NamedTemporaryFile(dir=root, prefix=".device-set-cleanup.", delete=False) as updated:
            temp_path = Path(updated.name)
            try:
                plistlib.dump(metadata, updated, fmt=fmt, sort_keys=False)
                os.fchmod(updated.fileno(), stat.S_IMODE(before.st_mode))
                if os.fstat(updated.fileno()).st_gid != before.st_gid:
                    os.fchown(updated.fileno(), -1, before.st_gid)
                updated.flush()
                os.fsync(updated.fileno())
                if fingerprint(path.lstat()) != fingerprint(before):
                    continue
                os.replace(temp_path, path)
            finally:
                if temp_path.exists():
                    temp_path.unlink()
        print(f"Removed {removed} stale references from {path}.")
        break
else:
    raise SystemExit(f"Device-set metadata changed during cleanup: {path}")
PY
}

finish_cleanup() {
  local status=$?
  trap - EXIT
  if (( update_device_set_on_exit )); then
    if ! update_simulator_device_set; then
      printf 'Could not update simulator device-set metadata. Review device_set.plist.\n' >&2
      (( status != 0 )) || status=1
    fi
  fi
  print_action_summary
  exit "$status"
}

prepare_holding_folder() {
  if [[ ! -e "$holding_root" && ! -L "$holding_root" ]]; then
    /bin/mkdir -m 700 "$holding_root" || stop 'Could not create the holding folder.'
  fi
  identity "$holding_root" >/dev/null || stop 'Could not verify the holding folder.'
  holding_batch=$(/usr/bin/mktemp -d "$holding_root/cleanup.XXXXXXXX") || stop 'Could not create the batch folder.'
  identity "$holding_batch" >/dev/null || stop 'Could not verify the batch folder.'
}

move_to_holding() {
  local item="$1" destination="$holding_batch$1"
  check_holding_volume "$item" "$holding_batch"
  /bin/mkdir -p "${destination%/*}" || stop "Could not create the destination for $item"
  identity "${destination%/*}" >/dev/null || stop "Could not verify the destination for $item"
  # A same-volume rename fails rather than falling back to copy and remove.
  /usr/bin/perl -e '
    my ($source, $destination) = @ARGV;
    die "Destination already exists: $destination\n" if -e $destination || -l $destination;
    rename($source, $destination) or die "Could not move $source: $!\n";
  ' "$item" "$destination" || stop "Could not move this path: $item"
}

printf 'Checking reviewed cleanup paths.\n'
if [[ "$mode" == --preview || "$mode" == --delete ]]; then
  collect_developer_targets
fi
for build_root in "$temp_root"/* "$temp_root"/*/DerivedData; do
  is_xcode_build_root "$build_root" || continue
  temp_build_roots+=("$build_root")
  activity_root="$build_root"
  if [[ "$build_root" == "$temp_root"/*/DerivedData ]]; then
    activity_root=${build_root%/DerivedData}
  fi
  for child in "${temp_children[@]}"; do
    add_target "$build_root/$child" "$activity_root"
  done
done

printf '  Temporary build products, build logs, and metadata are preserved.\n'

add_target "$xet_chunks" "$xet_root"
printf '  Upload staging and the Hugging Face Hub cache are preserved.\n'

collect_ai_ide_targets
for item in "${ai_ide_targets[@]}"; do
  [[ -e "$item" || -L "$item" ]] || continue
  if ! check_open_files "$item"; then
    printf '  Skipping %s. Quit its app to retry.\n' "$item"
    continue
  fi
  case "$item" in
    "$codex_cache/"*) add_target "$item" "$item" "$codex_cache" ;;
    "$cursor_support/"*) add_target "$item" "$item" "$cursor_support" ;;
  esac
done

# Keep both choices separate from cache groups. Release the profile only after confirmation.
if [[ "$mode" == --delete || "$mode" == --preview ]] && [[ -d "$cursor_user" ]]; then
  add_target "$cursor_user/globalStorage" "$cursor_user" "$cursor_user/globalStorage" 'Cursor chat data, database backups and extension state (may sign you out)'
  add_target "$cursor_user/History" "$cursor_user" "$cursor_user/History" 'Cursor local file edit history'
fi

if (( ! caches_only )); then
  support_plan=$(device_support_plan) || stop 'Could not review iOS DeviceSupport versions.'
  while IFS=$'\t' read -r action item; do
    case "$action" in
      keep) printf '  Keeping %s\n' "$item" ;;
      unverified) printf '  Keeping %s because its symbols or the newest cache could not be verified.\n' "$item" ;;
      offer)
        old_devices+=("$item")
        add_target "$item"
        ;;
    esac
  done <<< "$support_plan"
  if (( ${#old_devices[@]} > 0 )); then
    printf '  Older crash reports may require symbols for their exact OS build.\n'
  fi
fi

if [[ "$mode" == --delete || "$mode" == --preview ]]; then
  if [[ "$mode" == --preview && -d "$derived_data_root" ]]; then
    printf 'Measuring Xcode DerivedData for preview. This can take a while.\n'
  fi
  add_target "$derived_data_root" "$derived_data_root" "$derived_data_root" 'Entire Xcode DerivedData' deferred
fi

if [[ "$mode" == --preview ]]; then
  add_simulator_targets
  printf '\n%d eligible paths, approximately %s before APFS sharing.\n' \
    "${#targets[@]}" "$(format_size "$total_kib")"
  print_targets "${!targets[@]}"
  if (( ${#targets[@]} > 0 )) && ! check_open_files "${activity_roots[@]}"; then
    printf 'Close the listed processes before changing these paths.\n'
  fi
  printf 'Preview only. Use --help for the interactive move and delete modes.\n'
  exit 0
fi

completed=()
completed_kib=0
deleted_simulator_ids=()
update_device_set_on_exit=0
reconcile_device_set=0
if [[ "$mode" == --delete && -f "$simulator_root/device_set.plist" ]]; then
  reconcile_device_set=1
fi
if [[ "$operation" == delete ]]; then
  choose_verb='Permanently delete'
  choose_destination=''
  selection_title='Paths selected for permanent deletion'
  summary_title='Deletion'
  completed_verb='deleted'
else
  choose_verb='Move'
  choose_destination=' to the holding folder'
  selection_title='Paths selected for the holding folder'
  summary_title='Move'
  completed_verb='moved'
fi
trap finish_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
selected=()
selected_roots=()
selected_kib=0
printf '\nChoose a group or path. Press Enter for no. For a group, s lets you choose individual paths.\n'
printf 'Finish active builds and transfers, and quit Xcode before removing device symbols.\n'
if [[ "$mode" == --delete ]]; then
  printf 'DerivedData and simulator sizes are measured only after selection.\n'
fi
if (( reconcile_device_set )); then
  printf 'Stale simulator references are reconciled even if you skip every folder.\n'
fi
index=0
while (( index < ${#targets[@]} )); do
  if [[ "${targets[$index]}" == "$derived_data_root" ]]; then
    choose_path "$index" "$derived_data_root (entire directory, including local package edits and archives; force-quit Xcode Service and GitHub Copilot for Xcode Extension, plus Xcode and helpers if needed)"
    (( index += 1 ))
  elif is_target_group "$index"; then
    group_root=${group_roots[$index]}
    group_indices=()
    while (( index < ${#targets[@]} )) && [[ "${group_roots[$index]}" == "$group_root" ]]; do
      group_indices+=("$index")
      (( index += 1 ))
    done
    choose_target_group "$group_root" "${group_indices[@]}"
  else
    if [[ "${activity_roots[$index]}" == "$cursor_user" ]]; then
      printf '\n%s. Final confirmation will force-quit Cursor, Cursor Helper and Cursor agent Node processes. Save your work first.\n' "${target_labels[$index]}"
    fi
    choose_path "$index" "${targets[$index]}"
    (( index += 1 ))
  fi
done
if [[ "$mode" == --delete ]]; then
  add_simulator_targets
  choose_simulator_groups "$index"
fi
if (( ${#selected[@]} > 0 )); then
  skip_busy_selections
  inspect_selected_targets
fi
if (( ${#selected[@]} == 0 )); then
  printf 'No paths selected.\n'
  update_device_set_on_exit=$reconcile_device_set
  exit 0
fi
printf '\n%s\n' "$selection_title"
print_targets "${selected[@]}"
printf '%d paths, approximately %s.\n' "${#selected[@]}" "$(format_size "$selected_kib")"
if (( reconcile_device_set )); then
  printf 'Also reconcile stale simulator references in %s/device_set.plist.\n' "$simulator_root"
fi
cursor_quit_status=pending
for index in "${selected[@]}"; do
  if [[ "${activity_roots[$index]}" == "$cursor_user" && "$cursor_quit_status" == pending ]]; then
    printf 'Confirming will force-quit Cursor, Cursor Helper and Cursor agent Node processes. Unsaved work may be lost. Run this outside Cursor.\n'
    cursor_quit_status=selected
  fi
  if [[ "${targets[$index]}" == "$derived_data_root" ]]; then
    printf '%s\n' \
      'Confirming DerivedData deletion will force-quit Xcode Service and GitHub Copilot for Xcode Extension if running.' \
      'It may also force-quit Xcode and its helpers if they are using DerivedData. Save your work first.'
  fi
done
if [[ "$operation" == hold ]]; then
  printf 'Holding folder: %s\n' "$holding_root"
fi

# Discard type-ahead so the final approval is entered after the summary.
/usr/bin/perl -MPOSIX=tcflush,TCIFLUSH -e '
  my $result = tcflush(fileno(STDIN), TCIFLUSH);
  exit(defined($result) && $result == 0 ? 0 : 1);
' || stop 'Could not clear pending terminal input. No selected paths were changed.'
printf 'Final confirmation. Proceed with the listed operations? [y/N] '
IFS= read -r answer || stop 'Cancelled. No selected paths were changed.'
[[ "$answer" == y ]] || stop 'Cancelled. No selected paths were changed.'
update_device_set_on_exit=$reconcile_device_set

skip_busy_selections
(( ${#selected[@]} > 0 )) || exit 0
if [[ "$operation" == hold ]]; then
  identity "$holding_parent" >/dev/null || stop 'Could not verify the holding folder’s parent.'
fi
for index in "${selected[@]}"; do
  item=${targets[$index]}
  is_reviewed_target "$item" || stop "Path is outside the reviewed list: $item"
  [[ "$(identity "$item")" == "${identities[$index]}" ]] || stop "Path changed after preview: $item"
  check_nested_mounts "$item"
  if [[ "$operation" == hold ]]; then
    check_holding_volume "$item" "$holding_parent"
  fi
done

if [[ "$operation" == hold ]]; then
  prepare_holding_folder
fi

for index in "${selected[@]}"; do
  item=${targets[$index]}
  is_reviewed_target "$item" || stop "Path is outside the reviewed list: $item"
  [[ "$(identity "$item")" == "${identities[$index]}" ]] || stop "Path changed after preview: $item"
  if [[ "$item" == "$derived_data_root" ]] || is_simulator_target "$item"; then
    printf 'Rechecking selected path: %s\n' "$item"
  fi
  protected=$(protected_entry "$item") || stop "Could not check contents: $item"
  [[ -z "$protected" ]] || stop "Protected entry found: $protected"
  if [[ "${activity_roots[$index]}" == "$cursor_user" ]]; then
    if [[ "$cursor_quit_status" == selected ]]; then
      force_quit_cursor_holders
      cursor_quit_status=$?
    fi
    case "$cursor_quit_status" in
      0) ;;
      1) printf '  Skipping %s because Cursor user data could not be released.\n' "$item"; continue ;;
      *) stop "Could not verify open files for $item" ;;
    esac
  elif [[ "$item" == "$derived_data_root" ]]; then
    force_quit_derived_data_holders
    case $? in
      0) ;;
      1) printf '  Skipping %s because its open files could not be released.\n' "$item"; continue ;;
      *) stop "Could not verify open files for $item" ;;
    esac
  fi
  kib=$(measure_kib "$item") || stop "Could not remeasure: $item"
  [[ "$kib" == "${sizes_kib[$index]}" ]] || stop "Size changed after preview: $item. Run the preview again."
  check_nested_mounts "$item"
  if [[ "$item" == "$device_root/"* ]]; then
    device_support_plan | /usr/bin/grep -Fx -- $'offer\t'"$item" >/dev/null ||
      stop "Could no longer verify that this is an older DeviceSupport cache: $item"
  fi
  if [[ "$item" == "$cursor_build_cache/"* ]]; then
    commits=$(installed_cursor_commits) || stop 'Could not recheck the installed Cursor build.'
    [[ $'\n'"$commits"$'\n' != *$'\n'"${item##*/}"$'\n'* ]] ||
      stop "Cursor now uses this build cache: $item"
  fi
  check_open_files "${activity_roots[$index]}"
  case $? in
    0) ;;
    1) printf '  Skipping %s because it is in use.\n' "$item"; continue ;;
    *) stop "Could not verify open files for $item" ;;
  esac
  [[ "$(identity "$item")" == "${identities[$index]}" ]] || stop "Path changed after preview: $item"
  if is_simulator_target "$item"; then
    devices=$(simulators_missing_runtimes) || stop 'Could not recheck simulator devices and runtimes.'
    [[ $'\n'"$devices" == *$'\n'"${item##*/}"$'\t'* ]] ||
      stop "The simulator is no longer eligible for missing-runtime cleanup: $item"
    /usr/bin/xcrun simctl --set "$simulator_root" delete "${item##*/}" || stop "Could not delete simulator: $item"
    [[ ! -e "$item" && ! -L "$item" ]] || stop "Simulator data remains: $item"
    deleted_simulator_ids+=("${item##*/}")
  elif [[ "$operation" == delete ]]; then
    /bin/rm -rfx -- "$item" || stop "Deletion failed or was incomplete: $item"
    [[ ! -e "$item" && ! -L "$item" ]] || stop "Deletion was incomplete: $item"
    if [[ "$item" == "$cursor_support/"* ]]; then
      printf 'Cursor disk usage for %s: %s -> 0 B\n' "${item#"$cursor_support/"}" "$(format_size "$kib")"
    fi
  else
    move_to_holding "$item"
  fi
  completed+=("$index")
  completed_kib=$((completed_kib + kib))
done
