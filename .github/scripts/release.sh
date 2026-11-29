#!/usr/bin/env bash
# Release checks used by .github/workflows/release.yml.
#
# Every check lives here, not inline in the workflow, so the exact code the
# workflow runs can be exercised locally. See docs/RELEASING.md.
#
# Usage: release.sh <command> [args...]
#
#   validate-tag   <tag>
#       Validates the tag format and prints version, base_version and
#       prerelease as key=value lines (also appended to $GITHUB_OUTPUT when set).
#   check-ancestry <tag> <prerelease:true|false>
#       Prerelease tags must point at a commit on origin/develop; stable tags at
#       a commit on origin/main (branch model D8).
#   check-version  <Directory.Build.props> <base_version>
#       The single <Version> in the props file must equal the tag's base version.
#   check-nuget    <version> <package-id>...
#       Fails if any package already has <version> on nuget.org. For a
#       prerelease, also fails if the stable base version already exists.
#   verify-packages <dir> <version>
#       Asserts the packed nupkgs: exactly the three expected IDs at <version>,
#       Background/CodeGen depend on Coordix <version> with compile assets, and
#       CodeGen ships its analyzer.
#   release-notes  <CHANGELOG.md> <base_version> <prerelease> <out-file> [git-ref]
#       Extracts the "## [<base_version>]" section. Required for a stable tag.
#       Relative links are rewritten to absolute URLs at [git-ref] (default
#       main), because a GitHub Release body cannot resolve them.
#
# Written for bash 3.2+ and both GNU and BSD userlands.

set -euo pipefail

readonly PACKAGE_IDS="Coordix Coordix.Background Coordix.CodeGen"
readonly NUGET_FLAT_CONTAINER="${NUGET_FLAT_CONTAINER:-https://api.nuget.org/v3-flatcontainer}"
readonly RELEASE_REMOTE="${RELEASE_REMOTE:-origin}"

fail() {
  # ::error:: is rendered as an annotation by GitHub Actions; harmless locally.
  echo "::error::$*" >&2
  exit 1
}

lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

emit() {
  echo "$1=$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "$1=$2" >>"$GITHUB_OUTPUT"
  fi
}

cmd_validate_tag() {
  [ $# -eq 1 ] || fail "usage: validate-tag <tag>"
  local tag="$1"
  # Same shape as ^v[0-9]+\.[0-9]+\.[0-9]+(-(alpha|beta|preview|rc)\.[0-9]+)?$ but without
  # leading zeros: NuGet normalizes 0.02.1 to 0.2.1, and SemVer forbids them in
  # numeric prerelease identifiers, so they would never match the pushed package.
  local num='(0|[1-9][0-9]*)'
  local re="^v${num}\\.${num}\\.${num}(-(alpha|beta|preview|rc)\\.${num})?\$"
  if ! [[ "$tag" =~ $re ]]; then
    fail "Tag '$tag' is not a release tag. Expected vX.Y.Z or vX.Y.Z-(alpha|beta|preview|rc).N, e.g. v0.2.1 or v0.2.1-rc.1."
  fi
  local version="${tag#v}"
  local base="${version%%-*}"
  local prerelease=false
  if [ "$version" != "$base" ]; then
    prerelease=true
  fi
  emit tag "$tag"
  emit version "$version"
  emit base_version "$base"
  emit prerelease "$prerelease"
}

cmd_check_ancestry() {
  [ $# -eq 2 ] || fail "usage: check-ancestry <tag> <prerelease>"
  local tag="$1" prerelease="$2" branch
  case "$prerelease" in
    true) branch=develop ;;
    false) branch=main ;;
    *) fail "prerelease must be true or false, got '$prerelease'" ;;
  esac
  local commit
  # ^{commit} peels an annotated tag to the commit it points at.
  commit="$(git rev-parse --verify --quiet "refs/tags/${tag}^{commit}")" ||
    fail "Tag '$tag' does not exist in this clone."
  local head
  head="$(git rev-parse --verify HEAD^{commit})"
  if [ "$head" != "$commit" ]; then
    fail "Checked-out commit $head is not the commit of tag '$tag' ($commit)."
  fi
  local ref="refs/remotes/${RELEASE_REMOTE}/${branch}"
  git rev-parse --verify --quiet "$ref" >/dev/null ||
    fail "Branch ${RELEASE_REMOTE}/${branch} is not available. The checkout needs fetch-depth: 0."
  if git merge-base --is-ancestor "$commit" "$ref"; then
    echo "OK: $tag ($commit) is on ${RELEASE_REMOTE}/${branch}."
  else
    if [ "$prerelease" = true ]; then
      fail "Prerelease tag '$tag' points at $commit, which is not on ${branch}. Prereleases are released from develop: delete the tag, then tag a commit on develop."
    else
      fail "Stable tag '$tag' points at $commit, which is not on ${branch}. Stable versions are released from main: merge develop into main through a PR, delete the tag, then tag the merge commit on main."
    fi
  fi
}

cmd_check_version() {
  [ $# -eq 2 ] || fail "usage: check-version <props-file> <base_version>"
  local props="$1" base="$2"
  [ -f "$props" ] || fail "$props not found."
  local count
  count="$(grep -c '<Version>' "$props" || true)"
  [ "$count" = 1 ] || fail "$props must contain exactly one <Version> line, found $count."
  local declared
  declared="$(sed -n 's:.*<Version>[[:space:]]*\([^<[:space:]]*\)[[:space:]]*</Version>.*:\1:p' "$props")"
  [ -n "$declared" ] || fail "Could not read <Version> from $props."
  if [ "$declared" != "$base" ]; then
    fail "Tag base version $base does not match <Version>$declared</Version> in $props. Bump the version through a PR first, or fix the tag."
  fi
  echo "OK: $props declares $declared."
}

# Prints the lowercase versions nuget.org knows for a package, one per line.
# A 404 means the package has no versions. Anything else that is not a 200 is
# an error: an outage must never look like "version is free".
nuget_versions() {
  local id lid url tmp code
  id="$1"
  lid="$(lower "$id")"
  url="${NUGET_FLAT_CONTAINER}/${lid}/index.json"
  tmp="$(mktemp)"
  code="$(curl -sS --retry 3 --retry-delay 2 -o "$tmp" -w '%{http_code}' "$url")" || code="000"
  case "$code" in
    200)
      jq -r '.versions[]' "$tmp" | tr '[:upper:]' '[:lower:]' || {
        rm -f "$tmp"
        fail "Could not parse $url"
      }
      ;;
    404) ;;
    *)
      rm -f "$tmp"
      fail "Unexpected HTTP $code from $url. Refusing to guess whether the version exists."
      ;;
  esac
  rm -f "$tmp"
}

cmd_check_nuget() {
  [ $# -ge 2 ] || fail "usage: check-nuget <version> <package-id>..."
  local version="$1"
  shift
  local lversion base lbase
  lversion="$(lower "$version")"
  base="${version%%-*}"
  lbase="$(lower "$base")"
  local id versions problems=0
  for id in "$@"; do
    versions="$(nuget_versions "$id")" || exit 1
    if printf '%s\n' "$versions" | grep -qxF "$lversion"; then
      echo "::error::$id $version already exists on nuget.org." >&2
      problems=$((problems + 1))
    elif [ "$lversion" != "$lbase" ] && printf '%s\n' "$versions" | grep -qxF "$lbase"; then
      echo "::error::$id $base (stable) already exists on nuget.org, so $version would sort below it and nobody would get it. Use a higher version." >&2
      problems=$((problems + 1))
    else
      echo "OK: $id $version is not on nuget.org."
    fi
  done
  if [ "$problems" -gt 0 ]; then
    fail "Nothing was published. Bump the version: nuget.org versions are immutable and a partial publish must not happen."
  fi
}

cmd_verify_packages() {
  [ $# -eq 2 ] || fail "usage: verify-packages <dir> <version>"
  local dir="$1" version="$2"
  [ -d "$dir" ] || fail "$dir not found."
  # -I: isolated mode, so nothing next to the packages can be imported.
  python3 -I - "$dir" "$version" <<'PY'
import os
import sys
import zipfile
import xml.etree.ElementTree as ET

pkg_dir, version = sys.argv[1], sys.argv[2]
expected = ["Coordix", "Coordix.Background", "Coordix.CodeGen"]
dependents = ["Coordix.Background", "Coordix.CodeGen"]
analyzer = "analyzers/dotnet/cs/Coordix.CodeGen.dll"
errors = []


def local(tag):
    return tag.rsplit("}", 1)[-1]


def child_text(elem, name):
    for c in elem:
        if local(c.tag) == name:
            return (c.text or "").strip()
    return None


files = sorted(f for f in os.listdir(pkg_dir) if f.endswith(".nupkg"))
if len(files) != 3:
    errors.append("expected exactly 3 .nupkg files, found %d: %s" % (len(files), files))

found = {}
for name in files:
    path = os.path.join(pkg_dir, name)
    try:
        z = zipfile.ZipFile(path)
    except zipfile.BadZipFile:
        errors.append("%s is not a valid zip" % name)
        continue
    with z:
        entries = z.namelist()
        nuspecs = [e for e in entries if "/" not in e and e.lower().endswith(".nuspec")]
        if len(nuspecs) != 1:
            errors.append("%s: expected one root .nuspec, found %s" % (name, nuspecs))
            continue
        root = ET.fromstring(z.read(nuspecs[0]))
    metadata = next((c for c in root if local(c.tag) == "metadata"), None)
    if metadata is None:
        errors.append("%s: nuspec has no <metadata>" % name)
        continue
    pid = child_text(metadata, "id")
    pver = child_text(metadata, "version")
    if pid not in expected:
        errors.append("%s: unexpected package id %r" % (name, pid))
        continue
    if pid in found:
        errors.append("%s: duplicate package id %r" % (name, pid))
    found[pid] = name
    if pver != version:
        errors.append("%s: nuspec version is %r, expected %r" % (pid, pver, version))

    deps = [d for d in metadata.iter() if local(d.tag) == "dependency" and d.get("id") == "Coordix"]
    if pid in dependents:
        if not deps:
            errors.append("%s: no dependency on Coordix" % pid)
        for d in deps:
            if d.get("version") != version:
                errors.append("%s: depends on Coordix version %r, expected exactly %r" % (pid, d.get("version"), version))
            if d.get("exclude") != "Build,Analyzers":
                errors.append("%s: Coordix dependency has exclude=%r, expected 'Build,Analyzers' (compile assets must flow)" % (pid, d.get("exclude")))
            if d.get("include") is not None:
                errors.append("%s: Coordix dependency has include=%r; it must not restrict assets" % (pid, d.get("include")))
    elif deps:
        errors.append("%s: must not depend on itself" % pid)

    if pid == "Coordix.CodeGen" and analyzer not in entries:
        errors.append("%s: missing %s" % (pid, analyzer))

for pid in expected:
    if pid not in found:
        errors.append("missing package %s" % pid)

if errors:
    for e in errors:
        print("::error::" + e, file=sys.stderr)
    sys.exit(1)
for pid in expected:
    print("OK: %s %s (%s)" % (pid, version, found[pid]))
PY
}

cmd_release_notes() {
  [ $# -eq 4 ] || [ $# -eq 5 ] || fail "usage: release-notes <changelog> <base_version> <prerelease> <out-file> [git-ref]"
  local changelog="$1" base="$2" prerelease="$3" out="$4" ref="${5:-main}"
  [ -f "$changelog" ] || fail "$changelog not found."
  local blob="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-gabriel-sisjr/Coordix}/blob/${ref}"
  # The section runs from "## [<base>]" to the next "## [" heading. Free-form
  # "## " headings inside a version section are kept. Link reference
  # definitions ("[x]: url") end the section too. Literal match, not a regex.
  awk -v heading="## [${base}]" '
    index($0, heading) == 1 { inside = 1; next }
    inside && index($0, "## [") == 1 { exit }
    inside && $0 ~ /^\[.*\]: / { exit }
    inside { print }
  ' "$changelog" |
    awk 'NF { started = 1 } started { lines[++n] = $0 } END { while (n > 0 && lines[n] ~ /^[ \t]*$/) n--; for (i = 1; i <= n; i++) print lines[i] }' |
    # ](#anchor) -> CHANGELOG.md#anchor; ](relative/path) -> blob URL. Links
    # with a scheme (anything containing ":") or starting with "/" are kept.
    sed -E \
      -e "s|\]\(#([^)]*)\)|](${blob}/CHANGELOG.md#\1)|g" \
      -e "s|\]\(([^):#/][^):]*)\)|](${blob}/\1)|g" >"$out"

  if [ -s "$out" ]; then
    echo "OK: release notes taken from the [${base}] section of $changelog."
    return
  fi
  if [ "$prerelease" = true ]; then
    local changelog_url="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-gabriel-sisjr/Coordix}/blob/develop/CHANGELOG.md"
    cat >"$out" <<EOF
Prerelease of Coordix ${base}: \`Coordix\`, \`Coordix.Background\` and \`Coordix.CodeGen\` at the same version.

The changelog does not have a \`[${base}]\` section yet. See [CHANGELOG.md](${changelog_url}) on \`develop\` for unreleased changes.
EOF
    echo "OK: no [${base}] section in $changelog; using the generic prerelease note."
  else
    fail "$changelog has no non-empty '## [${base}]' section. A stable release needs its changelog entry."
  fi
}

main() {
  [ $# -ge 1 ] || fail "usage: release.sh <command> [args...]"
  local cmd="$1"
  shift
  case "$cmd" in
    validate-tag) cmd_validate_tag "$@" ;;
    check-ancestry) cmd_check_ancestry "$@" ;;
    check-version) cmd_check_version "$@" ;;
    check-nuget) cmd_check_nuget "$@" ;;
    verify-packages) cmd_verify_packages "$@" ;;
    release-notes) cmd_release_notes "$@" ;;
    package-ids) echo "$PACKAGE_IDS" ;;
    *) fail "unknown command '$cmd'" ;;
  esac
}

main "$@"
