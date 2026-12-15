#!/usr/bin/env bash
set -euo pipefail

app="${1:?Usage: sign-macos.sh <path-to-App.app>}"
: "${APPLE_CERTIFICATE_P12:?APPLE_CERTIFICATE_P12 is required}"
: "${APPLE_CERTIFICATE_PASSWORD:?APPLE_CERTIFICATE_PASSWORD is required}"
if [[ ${APPLE_SIGNING_IDENTITY:-} != "Developer ID Application: "?* ]]; then
    echo "APPLE_SIGNING_IDENTITY must name a Developer ID Application certificate." >&2
    exit 1
fi

# The security CLI can print certificate metadata, including the signing identity.
keychain_command() {
    if ! security "$@" >/dev/null 2>&1; then
        echo "security $1 failed." >&2
        return 1
    fi
}

umask 077
work_dir="$(mktemp -d)"
keychain="$work_dir/signing.keychain-db"
cleanup() {
    local status=$?
    if [[ -f "$keychain" ]]; then
        keychain_command delete-keychain "$keychain" || status=1
    fi
    rm -rf "$work_dir"
    exit "$status"
}
trap cleanup EXIT

password="$(openssl rand -hex 32)"
printf '%s' "$APPLE_CERTIFICATE_P12" | base64 --decode > "$work_dir/certificate.p12"
unset APPLE_CERTIFICATE_P12
keychain_command create-keychain -p "$password" "$keychain"
keychain_command unlock-keychain -p "$password" "$keychain"
keychain_command set-keychain-settings -lut 3600 "$keychain"
keychain_command import "$work_dir/certificate.p12" -k "$keychain" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign
unset APPLE_CERTIFICATE_PASSWORD
rm "$work_dir/certificate.p12"
keychain_command set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain"
unset password

# Puts the keychain on the user search list so codesign can resolve the identity by name.
# Deleting the keychain at exit removes it from the list again.
search_list=()
while IFS= read -r entry; do
    entry="${entry#"${entry%%[![:space:]]*}"}"
    entry="${entry%\"}"
    entry="${entry#\"}"
    [[ -n $entry ]] && search_list+=("$entry")
done < <(security list-keychains -d user 2>/dev/null)
keychain_command list-keychains -d user -s "$keychain" ${search_list[@]+"${search_list[@]}"}

# Describes how the configured identity relates to each identity in the keychain without printing names.
describe_identities() {
    local line name count=0 trimmed
    trimmed="$(printf '%s' "$APPLE_SIGNING_IDENTITY" | tr -d '[:space:]')"
    while IFS= read -r line; do
        [[ $line =~ ^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-F]+[[:space:]]+\"(.*)\" ]] || continue
        name="${BASH_REMATCH[1]}"
        count=$((count + 1))
        local relation=different
        if [[ $name == "$APPLE_SIGNING_IDENTITY" ]]; then
            relation=identical
        elif [[ "$(printf '%s' "$name" | tr -d '[:space:]')" == "$trimmed" ]]; then
            relation="identical-except-whitespace"
        elif [[ $name == *"$APPLE_SIGNING_IDENTITY"* ]]; then
            relation="configured-is-part-of-keychain-name"
        elif [[ $APPLE_SIGNING_IDENTITY == *"$name"* ]]; then
            relation="keychain-name-is-part-of-configured"
        fi
        echo "Keychain identity $count: kind '${name%%:*}', ${#name} characters; configured identity has ${#APPLE_SIGNING_IDENTITY} characters; relation: $relation" >&2
    done < <(security find-identity -v -p codesigning "$keychain" 2>/dev/null)
    echo "Valid code-signing identities in the temporary keychain: $count" >&2
}

# codesign output can name the signing identity, so it is printed only with the identity redacted.
sign() {
    local target="$1"
    shift
    local output
    if ! output="$(codesign --force --keychain "$keychain" --sign "$APPLE_SIGNING_IDENTITY" \
        --options runtime --timestamp "$@" "$target" 2>&1)"; then
        echo "Failed to sign $target. Check the certificate, private key and timestamp service." >&2
        echo "codesign: ${output//"$APPLE_SIGNING_IDENTITY"/<signing identity>}" >&2
        describe_identities
        exit 1
    fi
}

entitlements="$(dirname "$0")/../macos/Architect.entitlements"
shopt -s nullglob
for lib in "$app"/Contents/MacOS/lib/*.dylib; do
    sign "$lib"
done
sign "$app/Contents/MacOS/architect-mcp"
# Signing the enclosing app also signs its main executable.
sign "$app" --entitlements "$entitlements"
if ! codesign --verify --deep --strict "$app" >/dev/null 2>&1; then
    echo "Signature verification failed for $app." >&2
    exit 1
fi
