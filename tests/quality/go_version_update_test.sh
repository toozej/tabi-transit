#!/usr/bin/env bash
set -Eeuo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
temporary="$(mktemp -d)"
trap 'rm -rf "$temporary"' EXIT
mkdir -p "$temporary/bin" "$temporary/repo"

# Exercise version and digest updates without contacting release services or
# modifying this checkout. The fixture includes a module with a divergent pin.
cat >"$temporary/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$*" in
  *go.dev/dl*) printf '%s\n' '[{"version":"go1.29rc1","stable":false},{"version":"go1.28.0","stable":true}]' ;;
  *auth.docker.io*) printf '%s\n' '{"token":"fixture-token"}' ;;
  *registry-1.docker.io*)
    if [[ "${UPDATE_TEST_REGISTRY_FAIL:-0}" == 1 ]]; then
      exit 22
    fi
    printf 'Docker-Content-Digest: sha256:%064d\r\n' 0
    ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$temporary/bin/curl"
export PATH="$temporary/bin:$PATH"
cd "$temporary/repo"
git -c init.templateDir= init -q
mkdir -p nested scripts tools/toolchain docs/runbooks
printf 'module example.com/root\n\ngo 1.27.3\n\nrequire example.com/dependency v1.27.3\n' >go.mod
printf 'module example.com/nested\n\ngo 1.26.0\ntoolchain go1.27.3\n' >nested/go.mod
printf 'go 1.27.3\n\nuse .\n' >go.work
printf 'ARG GO_BUILDER_IMAGE=golang:1.27.3@sha256:old\n' >Dockerfile
printf 'go1.27.*\nGo 1.27.x\n' >scripts/doctor.sh
printf 'go1.27.\n' >tools/toolchain/version.go
printf 'go1.27.3\nGo 1.27 patch release\n' >tools/toolchain/version_test.go
printf 'Go 1.27.3\n' >docs/runbooks/local-development.md
printf 'Benchmark measured with Go 1.27.3\n' >docs/benchmark.md
git add .

updater="$repo_root/scripts/update_golang_version.sh"
if "$updater" '1.27.4;bad' >"$temporary/output" 2>&1; then
  echo 'invalid versions must be rejected' >&2
  exit 1
fi
if UPDATE_TEST_REGISTRY_FAIL=1 "$updater" 1.27.4 >"$temporary/output" 2>&1; then
  echo 'registry failures must be rejected before updating files' >&2
  exit 1
fi
git diff --exit-code

assert_line() {
  if ! grep -Fqx -- "$2" "$1"; then
    printf 'missing expected line in %s: %s\n' "$1" "$2" >&2
    exit 1
  fi
}

"$updater" 1.27.4 >"$temporary/output"
assert_line go.mod 'go 1.27.4'
assert_line go.mod 'require example.com/dependency v1.27.3'
assert_line nested/go.mod 'go 1.27.4'
assert_line nested/go.mod 'toolchain go1.27.4'
assert_line go.work 'go 1.27.4'
assert_line Dockerfile "ARG GO_BUILDER_IMAGE=docker.io/library/golang:1.27.4@sha256:$(printf '%064d' 0)"
assert_line docs/runbooks/local-development.md 'Go 1.27.4'
assert_line docs/benchmark.md 'Benchmark measured with Go 1.27.3'
assert_line tools/toolchain/version_test.go 'go1.27.4'

# A rerun repairs other files even when the root module is already current.
printf 'go 1.26.0\n' >nested/go.mod
"$updater" 1.27.4 >"$temporary/output"
assert_line nested/go.mod 'go 1.27.4'

"$updater" >"$temporary/output"
assert_line go.mod 'go 1.28.0'
assert_line scripts/doctor.sh 'go1.28.*'
assert_line tools/toolchain/version.go 'go1.28.'
assert_line tools/toolchain/version_test.go 'go1.28.0'
assert_line Dockerfile "ARG GO_BUILDER_IMAGE=docker.io/library/golang:1.28.0@sha256:$(printf '%064d' 0)"
printf 'Go version updater checks passed\n'
