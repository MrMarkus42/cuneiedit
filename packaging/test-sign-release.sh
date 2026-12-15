#!/usr/bin/env bash
# Tests sign-release.sh with a throwaway key, a temporary repository and a stand-in for the
# GitHub CLI: nothing is sent anywhere and the real key is never touched.
set -euo pipefail

SOURCE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export CUNEIEDIT_KEY_FILE=$T/key.pem GH_DIR=$T/github
PASS='test /pass phrase 1'

mkdir -p "$T/bin" "$T/repo/packaging" "$T/repo/crates/cuneiedit-update/src" "$GH_DIR"
cp "$SOURCE/packaging/sign-release.sh" "$T/repo/packaging/"
LIB=$T/repo/crates/cuneiedit-update/src/lib.rs
cp "$SOURCE/crates/cuneiedit-update/src/lib.rs" "$LIB"
cat > "$T/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "release view") cat "$GH_DIR/draft" ;;
  "release download") while [[ $1 != -D ]]; do shift; done; cp "$GH_DIR"/files/* "$2/" ;;
  "release upload") cp "$4" "$GH_DIR/uploaded.sig" ;;
  api\ *) cat "$GH_DIR/tag" ;;
  *) exit 9 ;;
esac
GH
chmod +x "$T/bin/gh"
export PATH=$T/bin:$PATH

run() { bash "$T/repo/packaging/sign-release.sh" "$@" > "$T/out" 2>&1; }
problem() { echo "FAILED: $1"; cat "$T/out"; exit 1; }
refuses() { # <expected message> <input> <arguments…>
  local message=$1 input=$2
  shift 2
  rm -f "$GH_DIR/uploaded.sig"
  if printf "$input" | run "$@"; then problem "accepted, expected: $message"; fi
  grep -qF -- "$message" "$T/out" || problem "expected: $message"
  [[ ! -e $GH_DIR/uploaded.sig ]] || problem "uploaded although: $message"
  echo "ok: $message"
}

# Keys. The seed is the first test key of RFC 8032.
SEED=9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60
PUBLIC=d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a
printf '%s' "$SEED" > "$T/key.hex"
refuses "not one of PUBLIC_KEYS" "$PASS\n$PASS\n" protect-key "$T/key.hex"
sed -i.bak "s/&\[\"[0-9a-f]*\"/\&[\"$PUBLIC\"/" "$LIB"
refuses "too short" "short\nshort\n" protect-key "$T/key.hex"
refuses "passphrases differ" "$PASS\n$PASS.\n" protect-key "$T/key.hex"
[[ ! -e $CUNEIEDIT_KEY_FILE ]] || problem "a key was written"
printf '%s\n%s\n' "$PASS" "$PASS" | run protect-key "$T/key.hex" || problem "protect-key"
grep -q 'ENCRYPTED PRIVATE KEY' "$CUNEIEDIT_KEY_FILE" || problem "the key is not encrypted"
refuses "already exists" "$PASS\n$PASS\n" protect-key "$T/key.hex"

# A draft release.
git -C "$T/repo" init -q
git -C "$T/repo" -c user.name=test -c user.email=test@example.invalid commit -q --allow-empty -m test
git -C "$T/repo" -c user.name=test -c user.email=test@example.invalid tag -a v1.2.3 -m test
reset() {
  rm -rf "$GH_DIR/files"
  mkdir "$GH_DIR/files"
  echo true > "$GH_DIR/draft"
  git -C "$T/repo" rev-parse v1.2.3 > "$GH_DIR/tag"
  local mac=CuneiEdit-1.2.3-macos-arm64.zip win=CuneiEdit-1.2.3-windows-x64.exe
  (
    cd "$GH_DIR/files"
    echo mac > "$mac"
    echo windows > "$win"
    printf 'format=1\nversion=1.2.3\nnotes=Test\nasset=macos-aarch64 %s 4 %s\nasset=windows-x86_64 %s 8 %s\n' \
      "$mac" "$(sha256sum < "$mac" | cut -d ' ' -f 1)" \
      "$win" "$(sha256sum < "$win" | cut -d ' ' -f 1)" > update.txt
    sums
  )
}
sums() { rm -f SHA256SUMS.txt && sha256sum -- * > "$T/sums" && mv "$T/sums" SHA256SUMS.txt; }
change() { (cd "$GH_DIR/files" && eval "$1" && sums); }

reset
printf '1.2.3\n%s\n' "$PASS" | run sign 1.2.3 || problem "sign"
# Ed25519 signatures are deterministic: compare with one made from the plain key.
printf "$(printf '302e020100300506032b657004220420%s' "$SEED" | sed 's/../\\x&/g')" > "$T/plain.der"
openssl pkeyutl -sign -rawin -keyform DER -inkey "$T/plain.der" -in "$GH_DIR/files/update.txt" -out "$T/expected"
[[ $(cat "$GH_DIR/uploaded.sig") == "$(od -An -v -tx1 < "$T/expected" | tr -d ' \r\n')" ]] ||
  problem "unexpected signature"
echo "ok: signs"

refuses "wrong passphrase" "1.2.3\nwrong passphrase\n" sign 1.2.3
refuses "not signed" "no\n$PASS\n" sign 1.2.3
refuses "must be major.minor.patch" "" sign "1.2.3/../x"
echo false > "$GH_DIR/draft"; refuses "not a draft" "1.2.3\n$PASS\n" sign 1.2.3
reset; echo 0000 > "$GH_DIR/tag"; refuses "differs from the local one" "1.2.3\n$PASS\n" sign 1.2.3
reset; echo x >> "$GH_DIR/files/CuneiEdit-1.2.3-windows-x64.exe"
refuses "checksums do not match" "1.2.3\n$PASS\n" sign 1.2.3
reset; change 'echo evil!!! > CuneiEdit-1.2.3-windows-x64.exe'
refuses "wrong hash" "1.2.3\n$PASS\n" sign 1.2.3
reset; change 'sed -i.bak s/version=1.2.3/version=9.9.9/ update.txt; rm update.txt.bak'
refuses "not for version" "1.2.3\n$PASS\n" sign 1.2.3
reset; change 'echo "asset=windows-x86_64 ../evil.exe 1 00" >> update.txt'
refuses "unexpected file" "1.2.3\n$PASS\n" sign 1.2.3
reset; change 'sed -i.bak /macos/d update.txt; rm update.txt.bak'
refuses "must name 2 files" "1.2.3\n$PASS\n" sign 1.2.3

rm "$CUNEIEDIT_KEY_FILE"
printf '%s\n%s\n' "$PASS" "$PASS" | run new-key || problem "new-key"
grep -qE 'PUBLIC_KEYS: [0-9a-f]{64}$' "$T/out" || problem "new-key prints no public key"
reset; refuses "not one of PUBLIC_KEYS" "1.2.3\n$PASS\n" sign 1.2.3
echo "All signing tests passed."
