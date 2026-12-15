#!/usr/bin/env bash
# Signs a draft release on the owner's computer. The update key never leaves it: GitHub only
# builds the files. Needs bash, OpenSSL 3 or newer and, for `sign`, git and the GitHub CLI
# (Windows: Git for Windows contains bash and OpenSSL).
#
#   sign-release.sh protect-key <hex-file>   encrypts an existing plain key with a passphrase
#   sign-release.sh new-key                  creates a new encrypted key
#   sign-release.sh sign <version>           checks and signs the draft release v<version>
#
# The encrypted key is ~/.cuneiedit-release/update-key.pem (or $CUNEIEDIT_KEY_FILE).
set -euo pipefail
umask 077

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
KEY_FILE=${CUNEIEDIT_KEY_FILE:-$HOME/.cuneiedit-release/update-key.pem}
REPOSITORY=$(sed -n 's/^pub const REPOSITORY: &str = "\(.*\)";$/\1/p' "$ROOT/crates/cuneiedit-update/src/lib.rs")
# Git Bash must not rewrite a passphrase that looks like a path.
export MSYS2_ENV_CONV_EXCL=CUNEIEDIT_PASSPHRASE
PASSPHRASE=

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

fail() {
  echo "sign-release: $*" >&2
  exit 1
}

to_hex() { od -An -v -tx1 | tr -d ' \r\n'; }

# Writes the bytes given as hex digits.
from_hex() {
  local escaped
  escaped=$(printf '%s' "$1" | sed 's/../\\x&/g')
  # shellcheck disable=SC2059 # the format consists of \x escapes only
  printf "$escaped"
}

# The passphrase reaches OpenSSL through the environment of that one process, so it is
# neither on a command line nor in a file.
with_passphrase() { CUNEIEDIT_PASSPHRASE=$PASSPHRASE "$@"; }

public_key() {
  with_passphrase openssl pkey -in "$1" -passin env:CUNEIEDIT_PASSPHRASE -pubout -outform DER \
    2> /dev/null | tail -c 32 | to_hex
}

# Whether the app accepts signatures of this public key.
is_accepted() {
  [[ $1 =~ ^[0-9a-f]{64}$ ]] &&
    sed -n '/^pub const PUBLIC_KEYS/,/;$/p' "$ROOT/crates/cuneiedit-update/src/lib.rs" | grep -qF "\"$1\""
}

new_passphrase() {
  local again
  read -rsp "New passphrase (at least 12 characters): " PASSPHRASE
  echo
  [[ ${#PASSPHRASE} -ge 12 ]] || fail "the passphrase is too short"
  # Other characters are encoded differently on other systems.
  [[ $PASSPHRASE != *[!\ -~]* ]] || fail "use only letters without accents, digits and ASCII symbols"
  read -rsp "Repeat the passphrase: " again
  echo
  [[ $PASSPHRASE == "$again" ]] || fail "the passphrases differ"
}

# Encrypts the private key (PKCS#8 DER) from standard input into KEY_FILE.
store_key() {
  mkdir -p "$(dirname "$KEY_FILE")"
  with_passphrase openssl pkcs8 -topk8 -inform DER -scrypt -v2 aes-256-cbc \
    -passout env:CUNEIEDIT_PASSPHRASE -out "$WORK/key.pem"
  grep -q 'BEGIN ENCRYPTED PRIVATE KEY' "$WORK/key.pem" || fail "the key was not encrypted"
  PUBLIC=$(public_key "$WORK/key.pem") || fail "the encrypted key cannot be read back"
}

protect_key() {
  local seed
  [[ ! -e $KEY_FILE ]] || fail "$KEY_FILE already exists"
  seed=$(tr -d ' \r\n' < "$1")
  [[ $seed =~ ^[0-9a-f]{64}$ ]] || fail "$1 is not a 32-byte hex key"
  new_passphrase
  # PKCS#8 header of an Ed25519 key, followed by the 32 key bytes.
  from_hex "302e020100300506032b657004220420$seed" | store_key_and_check
  echo "Encrypted key: $KEY_FILE"
  echo "Keep an offline backup of it and of the passphrase, then delete $1."
}

store_key_and_check() {
  store_key
  is_accepted "$PUBLIC" || fail "this key is not one of PUBLIC_KEYS; the app would reject it"
  mv "$WORK/key.pem" "$KEY_FILE"
}

new_key() {
  [[ ! -e $KEY_FILE ]] || fail "$KEY_FILE already exists"
  new_passphrase
  openssl genpkey -algorithm ed25519 -outform DER | {
    store_key
    mv "$WORK/key.pem" "$KEY_FILE"
    echo "Encrypted key: $KEY_FILE"
    echo "Public key for PUBLIC_KEYS: $PUBLIC"
  }
}

# Checks that update.txt describes exactly the downloaded files of this version.
check_manifest() {
  local dir=$1 version=$2 key value platform name size hash extra count=0
  [[ $(sed -n 's/^version=//p' "$dir/update.txt") == "$version" ]] ||
    fail "update.txt is not for version $version"
  while IFS='=' read -r key value; do
    [[ $key == asset ]] || continue
    read -r platform name size hash extra <<< "$value"
    case "$platform $name" in
      "macos-aarch64 CuneiEdit-$version-macos-arm64.zip") ;;
      "windows-x86_64 CuneiEdit-$version-windows-x64.exe") ;;
      *) fail "unexpected file in update.txt" ;;
    esac
    [[ -z $extra && -f $dir/$name ]] || fail "$name is missing"
    [[ $(wc -c < "$dir/$name" | tr -d ' ') == "$size" ]] || fail "$name has the wrong size"
    [[ $(sha256sum < "$dir/$name" | cut -d ' ' -f 1) == "$hash" ]] || fail "$name has the wrong hash"
    count=$((count + 1))
  done < "$dir/update.txt"
  [[ $count == 2 ]] || fail "update.txt must name 2 files, not $count"
}

sign() {
  local version=$1 tag=v$1 dir=$WORK/release public signature answer local_tag remote_tag
  [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "the version must be major.minor.patch"
  [[ -f $KEY_FILE ]] || fail "$KEY_FILE is missing; create it with protect-key"
  [[ $(gh release view "$tag" -R "$REPOSITORY" --json isDraft --jq .isDraft) == true ]] ||
    fail "$tag is not a draft release"

  # The release must be built from the tag made on this computer.
  local_tag=$(git -C "$ROOT" rev-parse --verify "refs/tags/$tag") || fail "no local tag $tag"
  remote_tag=$(gh api "repos/$REPOSITORY/git/ref/tags/$tag" --jq .object.sha)
  [[ $local_tag == "$remote_tag" ]] || fail "the tag $tag on GitHub differs from the local one"

  mkdir "$dir"
  gh release download "$tag" -R "$REPOSITORY" -D "$dir"
  (cd "$dir" && sha256sum --strict -c SHA256SUMS.txt) || fail "the checksums do not match"
  check_manifest "$dir" "$version"

  echo
  echo "update.txt of $tag (commit $(git -C "$ROOT" rev-parse --short "$tag^{commit}")):"
  tr -cd '\n -~' < "$dir/update.txt"
  echo
  read -rp "Sign this release? Type the version to confirm: " answer
  [[ $answer == "$version" ]] || fail "not signed"
  read -rsp "Passphrase of the update key: " PASSPHRASE
  echo
  public=$(public_key "$KEY_FILE") || fail "wrong passphrase or damaged key"
  is_accepted "$public" || fail "this key is not one of PUBLIC_KEYS; the app would reject it"
  with_passphrase openssl pkeyutl -sign -rawin -inkey "$KEY_FILE" \
    -passin env:CUNEIEDIT_PASSPHRASE -in "$dir/update.txt" -out "$WORK/signature"

  from_hex "302a300506032b6570032100$public" > "$WORK/public.der"
  openssl pkeyutl -verify -rawin -pubin -keyform DER -inkey "$WORK/public.der" \
    -in "$dir/update.txt" -sigfile "$WORK/signature" > /dev/null || fail "the signature is not valid"
  signature=$(to_hex < "$WORK/signature")
  [[ ${#signature} == 128 ]] || fail "the signature has the wrong length"
  printf '%s\n' "$signature" > "$WORK/update.txt.sig"
  gh release upload "$tag" "$WORK/update.txt.sig" -R "$REPOSITORY" --clobber
  echo "Signed. Publish the draft on https://github.com/$REPOSITORY/releases"
}

[[ $(openssl version) =~ ^OpenSSL\ ([0-9]+)\. && ${BASH_REMATCH[1]} -ge 3 ]] ||
  fail "OpenSSL 3 or newer is needed"
case "${1:-} $#" in
  "protect-key 2") protect_key "$2" ;;
  "new-key 1") new_key ;;
  "sign 2") sign "$2" ;;
  *) fail "usage: sign-release.sh protect-key <hex-file> | new-key | sign <version>" ;;
esac
