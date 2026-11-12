#!/usr/bin/env bash
set -Eeuo pipefail

usage() {
  echo "usage: $0 [go-version] (defaults to latest stable)" >&2
  echo "example: $0 1.27.4" >&2
  exit 2
}

if [[ "$#" -gt 1 ]]; then
  usage
fi

requested_version="${1:-}"
if [[ -z "$requested_version" ]]; then
  requested_version="$(curl --fail --silent --show-error --location 'https://go.dev/dl/?mode=json' |
    python3 -c 'import json, sys; print(next(r["version"].removeprefix("go") for r in json.load(sys.stdin) if r["stable"]))')"
fi
if [[ ! "$requested_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "invalid Go version: $requested_version (expected major.minor[.patch])" >&2
  exit 2
fi

# This repository pins a patch release. Accepting a major/minor input keeps the
# common `scripts/update_golang_version.sh 1.27` workflow convenient while
# recording the corresponding initial patch release consistently everywhere.
if [[ "$requested_version" =~ ^[0-9]+\.[0-9]+$ ]]; then
  new_version="${requested_version}.0"
else
  new_version="$requested_version"
fi

repo_root="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "must be run from inside a Git repository" >&2
  exit 1
}
cd "$repo_root"

old_version="$(awk '$1 == "go" { print $2; exit }' go.mod)"
if [[ ! "$old_version" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  echo "could not determine the Go version from $repo_root/go.mod" >&2
  exit 1
fi

old_minor="${old_version%.*}"
new_minor="${new_version%.*}"
if [[ "$old_version" =~ ^[0-9]+\.[0-9]+$ ]]; then
  old_minor="$old_version"
fi

# Resolve the immutable builder image before editing any files. Reusing the old
# digest with a new tag would silently keep building with the old Go release.
registry_token="$(curl --fail --silent --show-error --location \
  'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/golang:pull' |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
builder_digest="$(curl --fail --silent --show-error --head \
  --header "Authorization: Bearer $registry_token" \
  --header 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://registry-1.docker.io/v2/library/golang/manifests/$new_version" |
  awk 'tolower($1) == "docker-content-digest:" { gsub("\r", "", $2); print $2 }')"
if [[ ! "$builder_digest" =~ ^sha256:[a-f0-9]{64}$ ]]; then
  echo "could not resolve the Docker builder digest for Go $new_version" >&2
  exit 1
fi

sed_in_place() {
  local expression="$1"
  shift

  if sed --version >/dev/null 2>&1; then
    sed -i -e "$expression" "$@"
  else
    sed -i '' -e "$expression" "$@"
  fi
}

replace_literal() {
  local file="$1"
  local from="$2"
  local to="$3"
  local escaped_from="${from//./\\.}"

  if grep -Fq -- "$from" "$file"; then
    sed_in_place "s/${escaped_from}/${to}/g" "$file"
    printf 'updated %s\n' "$file"
  fi
}

# Keep every Go module and the workspace directive on the same patch release.
while IFS= read -r -d '' file; do
  sed_in_place "s/^go [0-9][0-9.]*$/go $new_version/; s/^toolchain go[0-9][0-9.]*$/toolchain go$new_version/" "$file"
  printf 'updated %s\n' "$file"
done < <(git ls-files -z -- 'go.work' ':(glob)**/go.mod')

sed_in_place "s|^ARG GO_BUILDER_IMAGE=.*$|ARG GO_BUILDER_IMAGE=docker.io/library/golang:$new_version@$builder_digest|" Dockerfile
printf 'updated Dockerfile\n'

# These files intentionally accept any patch release of the selected Go minor.
replace_literal scripts/doctor.sh "go${old_minor}." "go${new_minor}."
replace_literal scripts/doctor.sh "Go ${old_minor}.x" "Go ${new_minor}.x"
replace_literal tools/toolchain/version.go "go${old_minor}." "go${new_minor}."
replace_literal tools/toolchain/version_test.go "go${old_version}" "go${new_version}"
replace_literal tools/toolchain/version_test.go "go${old_minor}." "go${new_minor}."
replace_literal tools/toolchain/version_test.go "Go ${old_minor} patch release" "Go ${new_minor} patch release"

# The local-development runbook documents the current required release. Do not
# search all documentation: benchmark records may correctly mention old Go
# versions as historical context.
replace_literal docs/runbooks/local-development.md "$old_version" "$new_version"

echo "Updated repository Go version from $old_version to $new_version"
