#!/usr/bin/env bash
set -euo pipefail
umask 022

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

for command_name in cargo dpkg dpkg-deb gh git python3; do
  if ! command -v "$command_name" >/dev/null 2>&1; then
    case "$command_name" in
      cargo) die "Install the Rust toolchain (rustc and Cargo) first" ;;
      dpkg|dpkg-deb) die "Install the Debian packaging tools first (dpkg and dpkg-deb)" ;;
      gh) die "Install GitHub CLI first, then authenticate with: gh auth login" ;;
      *) die "Required command not found: $command_name" ;;
    esac
  fi
done

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "Run this from an nzbtui Git checkout"
DIRTY_PATHS="$(git status --porcelain --untracked-files=all | awk 'substr($0, 4) != "scripts/publish-deb.sh" { print }')"
[[ -z "$DIRTY_PATHS" ]] || die "Commit or stash all changes before publishing"

BRANCH="$(git symbolic-ref --quiet --short HEAD)" || die "Checkout a branch before publishing"
UPSTREAM="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null)" \
  || die "Branch '$BRANCH' needs an upstream (for example: git push -u origin $BRANCH)"
[[ "$UPSTREAM" == "origin/$BRANCH" ]] || die "Expected origin/$BRANCH as the upstream, found $UPSTREAM"

gh auth status >/dev/null 2>&1 || die "Authenticate first with: gh auth login"
git fetch origin --tags
LOCAL_HEAD="$(git rev-parse HEAD)"
REMOTE_HEAD="$(git rev-parse "$UPSTREAM")"
[[ "$LOCAL_HEAD" == "$REMOTE_HEAD" ]] || die "Local branch must match $UPSTREAM before publishing; pull or push it first"

CURRENT_VERSION="$(sed -n 's/^version = "\([^"]*\)"/\1/p' Cargo.toml | head -n 1)"
[[ "$CURRENT_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] \
  || die "Expected a stable x.y.z version in Cargo.toml; found '$CURRENT_VERSION'"
MAJOR="${BASH_REMATCH[1]}"
MINOR="${BASH_REMATCH[2]}"
PATCH="${BASH_REMATCH[3]}"
VERSION="${RELEASE_VERSION:-${MAJOR}.${MINOR}.$((PATCH + 1))}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] \
  || die "RELEASE_VERSION must use stable x.y.z format; found '$VERSION'"
TAG="v$VERSION"

if git show-ref --verify --quiet "refs/tags/$TAG"; then
  die "Local tag $TAG already exists"
fi
if git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null 2>&1; then
  die "Remote tag $TAG already exists"
fi
if gh release view "$TAG" >/dev/null 2>&1; then
  die "GitHub release $TAG already exists"
fi

VERSION_COMMITTED=0
rollback_version_bump() {
  status=$?
  trap - ERR
  if [[ "$VERSION_COMMITTED" == 0 ]]; then
    git restore -- Cargo.toml Cargo.lock README.md debian/nzbtui.1 \
      packaging/aur/PKGBUILD packaging/alpine/APKBUILD packaging/rpm/nzbtui.spec
    printf 'Build or release preparation failed; reverted the temporary version bump.\n' >&2
  fi
  exit "$status"
}
trap rollback_version_bump ERR

python3 - "$CURRENT_VERSION" "$VERSION" <<'PY'
from pathlib import Path
import re
import sys

old, new = sys.argv[1:]
replacements = {
    "Cargo.toml": [(f'version = "{old}"', f'version = "{new}"')],
    "packaging/aur/PKGBUILD": [(f"pkgver={old}", f"pkgver={new}")],
    "packaging/alpine/APKBUILD": [(f"pkgver={old}", f"pkgver={new}")],
    "packaging/rpm/nzbtui.spec": [(f"Version:        {old}", f"Version:        {new}")],
    "debian/nzbtui.1": [(f"nzbtui {old}", f"nzbtui {new}")],
    "README.md": [(old, new)],
}

for filename, pairs in replacements.items():
    path = Path(filename)
    text = path.read_text()
    for before, after in pairs:
        if before not in text:
            raise SystemExit(f"Expected version string not found in {filename}: {before}")
        text = text.replace(before, after)
    path.write_text(text)

lock = Path("Cargo.lock")
text = lock.read_text()
pattern = re.compile(r'(\[\[package\]\]\nname = "nzbtui"\nversion = ")' + re.escape(old) + r'("\n)')
text, count = pattern.subn(r'\g<1>' + new + r'\g<2>', text, count=1)
if count != 1:
    raise SystemExit("Could not update nzbtui's package version in Cargo.lock")
lock.write_text(text)
PY

echo "Building nzbtui v$VERSION Debian package..."
DEB_VERSION="${VERSION}.1" ./scripts/build-deb.sh
ARCH="$(dpkg --print-architecture)"
DEB_PATH="target/debian/nzbtui_${VERSION}.1_${ARCH}.deb"
[[ -f "$DEB_PATH" ]] || die "Package was not created: $DEB_PATH"

git add Cargo.toml Cargo.lock README.md debian/nzbtui.1 \
  packaging/aur/PKGBUILD packaging/alpine/APKBUILD packaging/rpm/nzbtui.spec
git commit -m "Release $TAG"
VERSION_COMMITTED=1
git tag -a "$TAG" -m "nzbtui $TAG"
git push origin "HEAD:$BRANCH" "refs/tags/$TAG"

gh release create "$TAG" "$DEB_PATH" \
  --title "nzbtui $TAG" \
  --generate-notes

printf '\nPublished https://github.com/soltros/nzbtui/releases/tag/%s\n' "$TAG"
printf 'DEB asset: %s\n' "$DEB_PATH"
