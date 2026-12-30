#!/usr/bin/env bash
# Runs the Go tests of a pull request in a restricted, throwaway container.
#
#   test-pr.sh [option...] <pr-number> <reviewed-commit-sha> [package...]
#
# --deps-reviewed: you have also reviewed the changes of the dependencies in
# that commit. Without it, the script refuses such pull requests.
#
# --without-fix: test the code from before the pull request, with only the
# test files (*_test.go) of the pull request. Tests of a bug fix should fail
# then. A failed build or setup says nothing about them.
#
# Run it from a clone of the repository. On the host, the pull request's code
# is only fetched, unpacked and read. It's compiled and run in the container.
set -euo pipefail

die() { echo "$0: $*" >&2; exit 1; }

# Control characters in a contributor's text could manipulate the terminal.
plain_text() { LC_ALL=C tr -cd '\11\12\40-\176'; }

deps_reviewed= without_fix=
while [[ ${1-} == --* ]]; do
	case $1 in
	--deps-reviewed) deps_reviewed=yes ;;
	--without-fix) without_fix=yes ;;
	*) die "unknown option: $1" ;;
	esac
	shift
done
[ $# -ge 2 ] || die "usage: $0 [--deps-reviewed] [--without-fix] <pr-number> <reviewed-commit-sha> [package...]"
pr=$1 sha=$2
shift 2
[[ $pr =~ ^[0-9]+$ ]] || die "not a pull request number: $pr"
[[ $sha =~ ^[0-9a-f]{40}$ ]] || die "the full commit sha is needed (40 characters)"
[ $# -gt 0 ] || set -- ./test/e2e/app/...
for package; do
	[[ $package == ./* ]] || die "packages have to start with ./: $package"
done

cd "$(git rev-parse --show-toplevel)"

# Only the commit that was reviewed: the author can push another at any time.
head=$(git ls-remote origin "refs/pull/$pr/head" | cut -f1)
[ "$head" ] || die "no pull request $pr in $(git remote get-url origin), is this the right repository?"
[ "$head" = "$sha" ] || die "the pull request is now at $head, review that first"

# This creates no branch and changes nothing in the working directory.
git fetch --quiet --no-tags origin main "refs/pull/$pr/head"

# New dependencies are code to review, too.
base=$(git merge-base origin/main "$sha")
if ! git diff --quiet "$base" "$sha" -- go.mod go.sum go.work vendor; then
	[ "$deps_reviewed" ] ||
		die "the pull request changes the dependencies, review them first (then use --deps-reviewed)"

	echo "Changes of the dependencies, reviewed according to --deps-reviewed:" >&2
	{
		git diff --no-ext-diff --stat "$base" "$sha" -- go.mod go.sum go.work vendor
		git diff --no-ext-diff "$base" "$sha" -- go.mod go.work
	} | plain_text >&2

	# Refuse to replace a module with a local directory: "go mod vendor" below
	# would copy files from there. Such a replacement is one without a version.
	local_paths=$(git show "$sha:go.mod" | GOWORK=off GOTOOLCHAIN=local go mod edit -json /dev/stdin |
		jq -r '.Replace[]? | select(.New.Version == null) | .New.Path' | plain_text)
	[ -z "$local_paths" ] || die "go.mod replaces a module with a local directory: $local_paths"
fi

code=$sha
if [ "$without_fix" ]; then
	code=$base
	mapfile -d '' -t test_files < <(git diff --name-only -z --diff-filter=d "$base" "$sha" -- '*_test.go')
	[ ${#test_files[@]} -gt 0 ] || die "the pull request adds or changes no test files"
	echo "Testing the code from before the pull request, with its ${#test_files[@]} test file(s)" >&2
fi

go_version=$(git show "$code:go.mod" | awk '$1 == "go" { print $2 }')
[[ $go_version =~ ^[0-9]+(\.[0-9]+){1,2}(rc[0-9]+)?$ ]] || die "unexpected Go version in go.mod"
image=docker.io/library/golang:$go_version
podman image exists "$image" || die "image missing, get it with: podman pull $image"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
git archive "$code" | tar -x -C "$work"
if [ "$without_fix" ]; then
	git --literal-pathspecs archive "$sha" -- "${test_files[@]}" | tar -x -C "$work"
fi

# The container has no network, so it gets the dependencies with the source.
# This copies files, but runs none of them.
(cd "$work" && GOWORK=off GOTOOLCHAIN=local go mod vendor)

options=(
	--rm --interactive --pull never
	--network none
	--http-proxy=false              # don't pass on the host's proxy settings
	--user 65534:65534              # nobody, not even root inside the container
	--cap-drop all
	--security-opt no-new-privileges
	--read-only --read-only-tmpfs=false
	--tmpfs /work:rw,exec,nosuid,nodev,size=3g,mode=1777
	--memory 6g --memory-swap 6g    # includes what is in /work
	--cpus 4 --pids-limit 1024
	--timeout 600
	--env HOME=/work --env TMPDIR=/work
	--env GOCACHE=/work/.cache --env GOPATH=/work/.go
	--env GOFLAGS=-mod=vendor --env GOPROXY=off --env GOTOOLCHAIN=local
	--env GOWORK=off
)

# No directory of the host is mounted: the source goes in through stdin.
tar -c -C "$work" . |
	podman run "${options[@]}" "$image" sh -c '
		mkdir /work/src && cd /work/src && tar -x --no-same-permissions &&
		exec go test -race -count=5 -parallel 1 "$@" </dev/null
	' sh "$@" 2>&1 |
	plain_text
