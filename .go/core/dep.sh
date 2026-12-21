#!/usr/bin/env bash

# Vendored: repos that use dot-slash-go copy this file in with `./go core vendor` and
# overwrite it on every `./go core update`. Change it in Bestowinc/dot-slash-go, then
# run `./go core update` in the consuming repo; an edit made to a vendored copy is lost.

ROOT_DIR="${ROOT_DIR:-$(git rev-parse --show-toplevel)}"
DEP_FILE=${DEP_FILE:-"$ROOT_DIR/.go/.dep"}
BIN_DIR=${BIN_DIR:-"$ROOT_DIR/.go/.bin"}
PATH=$BIN_DIR:$PATH
ARCH=$(uname -m)

# Network options for every download. curl's default connect timeout, which covers the
# TLS handshake, is 300s, so one stalled handshake hung an install for five minutes.
# --retry retries timeouts and transient HTTP errors (408, 429, 5xx).
CURL_CONNECT_TIMEOUT=${CURL_CONNECT_TIMEOUT:-20}
CURL_RETRIES=${CURL_RETRIES:-3}
CURL_NET_OPTS=(--connect-timeout "$CURL_CONNECT_TIMEOUT" --retry "$CURL_RETRIES")

# shellcheck source=.go/core/utils.sh
source "$(dirname "${BASH_SOURCE[0]}")/utils.sh"

# dep updates/installs binaries to $BIN_DIR or checks the existence of a CLI tool in $PATH
dep() {
  # .dep manifest arguments
  ############################################################################
  local name="$1" # name of the command line tool
  local varg      # argument to call returning version number
  local v_ref     # minimum expected version
  local os_ref    # pattern used to curl the correct tar file
  local url       # envsubst pattern used to seed the download link
  local tar_path  # if file is not in root directory, provide location of file
  ############################################################################
  {
    read -r varg
    read -r v_ref
    read -r os_ref
    read -r url
    read -r tar_path
    read -r found
  } <<<"$(read_manifest "$name" "$DEP_FILE")"

  if [[ "$found" == 0 ]]; then
    # shellcheck disable=SC2046
    return $(verify_path "$name")
  fi

  if [ ! -d "$BIN_DIR" ]; then
    mkdir "$BIN_DIR"
  fi

  if [ ! -s "$BIN_DIR/$name" ] && [ ! -x "$(command -v "$name")" ]; then
    # attempt to install the tool if supported
    warn "installing ${name} v${v_ref}..."
    get_dep "$name" "$url" "$tar_path"
  fi

  # call/eval cli tool with version
  local eval_version
  eval_version="$(version "$name" "$varg")"

  # check if local version is out of date for supported tools,  warn if out of date
  if [ -n "$eval_version" ]; then
    local latest_return=0
    is_latest "$name" "$v_ref" "$eval_version" || latest_return=$?
    if [[ "$latest_return" == 3 ]]; then
      warn "$name v${eval_version} is outdated"
      warn "installing ${name} v${v_ref}..."
      get_dep "$name" "$url" "$tar_path"
    fi
  else
    warn "\"$name $varg\" does not produce a version number, attempting install anyway."
    warn "installing ${name} v${v_ref}..."
    get_dep "$name" "$url" "$tar_path"
  fi
}

# read_manifest reads through and returns .dep manifest arguments for a given tool
read_manifest() {
  local name="$1"
  local dep_file="$2"
  local found=0
  local varg
  local v_ref
  local darwin_ref
  local linux_ref
  local url
  local tar_path
  # shellcheck disable=SC2034
  local arch_ref=$ARCH

  while read -r key val; do {
    case "$key" in
    "{") {
      if [[ "$found" == 1 ]]; then
        break
      fi
    } ;;
    name:) {
      if [[ "$val" == "$name" ]]; then
        found=1
      fi
    } ;;
    varg:) varg="$val" ;;
    v_ref:) v_ref="$val" ;;
    darwin_ref:) darwin_ref="$val" ;;
    linux_ref:) linux_ref="$val" ;;
    url:) url="$val" ;;
    tar_path:) tar_path="$val" ;;
    "}")
      {
        if [[ "$found" == 0 ]]; then
          unset varg v_ref darwin_ref linux_ref url tar_path
          continue # keep iterating if name match not found
        fi

        # return the *_ref for relevant OS
        local os_ref
        case "$OSTYPE" in
        "linux-gnu"*) os_ref=$linux_ref ;;
        "darwin"*) os_ref=$darwin_ref ;;
        *) fail "UNKNOWN OS: $OSTYPE" ;;
        esac
        url="$(eval echo "$url")"
        tar_path="$(eval echo "${tar_path:-}")"

      }
      ;;
    esac
  } done <"$dep_file"
  # return defs
  echo "${varg:-}"
  echo "${v_ref:-}"
  echo "${os_ref:-}"
  echo "${url:-}"
  echo "${tar_path:-}"
  echo "${found:-}"
}

# redact_url drops userinfo and the query string, either of which can hold a
# credential once read_manifest has expanded the url, so a url is safe to log.
redact_url() {
  local url="${1%%[?#]*}"
  if [[ $url =~ ^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@(.*)$ ]]; then
    url="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
  fi
  echo "$url"
}

# download_dep fetches a url to a file, reporting the HTTP status and response
# body when the server returns an error.
#
# Downloading to a file rather than piping curl straight into tar is what makes
# a failed download legible. Plain `curl` exits 0 on a 4xx/5xx and writes the
# error body to stdout, and in a pipeline it is tar's status that survives — so
# an HTTP error reached tar as if it were an archive and surfaced as
# "gzip: stdin: not in gzip format", with the status and the server's message
# both discarded. `--fail` alone does not fix that: it suppresses the body, and
# without pipefail tar's status still wins.
#
# Writing to a file is also what makes --retry safe: curl truncates the -o file
# before each retry, but it cannot take back what it already wrote to stdout.
#
# Extra arguments after $dest are passed to curl, for headers. TLS is verified
# unless the caller passes -k; never pass it alongside a credential.
download_dep() {
  local url="$1"
  local dest="$2"
  shift 2
  local status shown_url
  shown_url="$(redact_url "$url")"

  # Body to $dest, final status to stdout. -s is deliberately omitted so the
  # progress meter still reaches the log as before.
  if ! status="$(curl -SL "${CURL_NET_OPTS[@]}" -w '%{http_code}' -o "$dest" "$@" "$url")"; then
    error "download failed for ${shown_url} (curl exited non-zero)"
    return 1
  fi

  if [[ "$status" -ge 400 ]]; then
    error "download failed for ${shown_url} (HTTP ${status})"
    error "first 500 bytes of the response body:"
    head -c 500 "$dest" >&2
    echo >&2
    return 1
  fi
}

# get_det curls a tar.gz url and untars the result to $BIN_DIR
get_dep() {
  local name="$1"
  local url="$2"
  local tar_path="${3:-$1}"
  local dir_nesting="${tar_path//[^\/]/}"
  # count the number of directories to strip by amount of forward slashes
  local strip_count=${#dir_nesting}
  local archive rc=0

  # Each command that can fail is guarded with `|| rc=$?`, so the temp file is
  # removed even when the caller runs under `set -e`.
  archive="$(mktemp)"
  if [[ $url =~ ^github://.+$ ]]; then
    download_github "$url" "$archive" || rc=$?
  else
    # -k keeps the existing behavior for plain urls, which send no token.
    download_dep "$url" "$archive" -k || rc=$?
  fi
  if [[ $rc -ne 0 ]]; then
    rm -f "$archive"
    return $rc
  fi

  if [[ ! "${url}" =~ "tar" ]]; then
    # Some GitHub release files are not wrapped by an archive, like SOPS.
    # mktemp creates files 0600, so set the mode outright.
    { mv "$archive" "$BIN_DIR/$name" && chmod 0755 "$BIN_DIR/$name"; } || rc=$?
    rm -f "$archive"
    return $rc
  fi

  tar xvz --strip-components "$strip_count" -C "$BIN_DIR" "$tar_path" <"$archive" || rc=$?
  rm -f "$archive"
  return $rc
}

# version invites a tool's '--version' subcommand to return a string's stdout and stderr output to look
# for a semantic version
version() {
  local name="$1"
  local varg="$2"
  local eval_version
  # pull a valid semver value from the output, this should include
  # multiline --version calls such as "gh --version"
  if ! eval_version=$($name "$varg" 2>&1 | grep -Eo "([0-9]+\.){1,}[0-9]*(-\w+)?" | head -1); then
    return
  fi
  echo "$eval_version"
}

# is_latest returns an exit code of three if a tool's semantic version is less than the one listed in the dep file
is_latest() {
  local name="$1"
  local expected_version="$2"
  local eval_version="$3"
  # expected: $1 actual $2
  # sed -E 's/^-e //' is to remove the "-e " from the first line because echo -e is not a valid option in sh
  # sort -V means sort by semantic version and return latest version
  latest_version=$(echo -e "$expected_version\n$eval_version" |
    sed -E 's/^-e //' |
    sed -E "s/([0-9]+\.[0-9]+\.[0-9]+$)/\1\.99999/" |
    sort -V -r | sed s/\.99999$// |
    head -n 1)

  if [[ "$latest_version" != "$eval_version" ]]; then
    return 3
  fi
  return 0
}

verify_path() {
  local which_err_code=0
  command -v "$1" 1>/dev/null || which_err_code=$?

  if [[ "${which_err_code}" == 1 ]]; then
    # call the error function
    fail "\ndep: $1 not found in \$PATH, should it be added to \"$BIN_DIR\"?"
  fi
}

# github_token prefers GITHUB_OAUTH_TOKEN and falls back to GITHUB_TOKEN, the name
# CI and most shell setups (`export GITHUB_TOKEN=$(gh auth token)`) already use.
function github_token() {
  echo "${GITHUB_OAUTH_TOKEN:-${GITHUB_TOKEN:-}}"
}

# download_github fetches the asset a github://owner/repo/tag/file url names to
# $dest. Both requests go through download_dep, so a retried 5xx cannot leave an
# error body ahead of the JSON or the archive.
function download_github() {
  local url="$1"
  local dest="$2"
  local regex="github:\/\/([^\/]+\/[^\/]+)\/([^\/]+)\/([^\/]+)"
  local repo tag file release asset_id rc=0
  local auth=(-H "Authorization: token $(github_token)")

  if [[ $url =~ $regex ]]; then
    repo="${BASH_REMATCH[1]}"
    tag="${BASH_REMATCH[2]}"
    file="${BASH_REMATCH[3]}"
  else
    error "$url is not a github repo url"
    return 1
  fi

  # Look the release up by tag: the /releases list is paginated (30 per page), so
  # scanning it misses any pinned version older than the 30 most recent releases.
  release="$(mktemp)"
  download_dep "https://api.github.com/repos/$repo/releases/tags/$tag" "$release" -s "${auth[@]}" \
    -H "Accept: application/vnd.github+json" || rc=$?
  if [[ $rc -eq 0 ]]; then
    asset_id=$(jq -r --arg file "$file" '(.assets // []) | map(select(.name == $file))[0].id // empty' <"$release") || rc=$?
  fi
  rm -f "$release"
  if [[ $rc -ne 0 ]]; then
    return $rc
  fi
  if [ -z "$asset_id" ]; then
    error "$file not found in $repo release $tag"
    return 1
  fi

  download_dep "https://api.github.com/repos/$repo/releases/assets/$asset_id" "$dest" "${auth[@]}" \
    -H 'Accept: application/octet-stream'
}
