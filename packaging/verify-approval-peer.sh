#!/bin/bash
# Verify both the staging artifacts and the copies used after local deployment.
set -euo pipefail

target=$1
case "$2" in
    com.immurok.app) binary="$target/Contents/MacOS/immurok" ;;
    com.immurok.imk) binary="$target" ;;
    *) exit 1 ;;
esac

requirement="identifier \"$2\""
productionTeam='certificate leaf[subject.OU] = UH43X23J62'
if [[ $# == 4 && $3 == --local-dev && $4 =~ ^[[:xdigit:]]{40}$ ]]; then
    signer="certificate leaf = H\"$4\""
    # Check the compiled pin too. Re-signing a stale binary cannot change it.
    if ! LC_ALL=C /usr/bin/grep -aFq "$signer" "$binary" ||
        LC_ALL=C /usr/bin/grep -aFq "$productionTeam" "$binary"; then
        echo "Missing or mismatched development certificate pin in $binary" >&2
        exit 1
    fi
    requirement+=" and $signer"
elif [[ $# == 2 ]]; then
    # Also runs on the final universal binaries in build-pkg.sh. Reject any
    # local slice even if it was subsequently signed with Developer ID.
    if LC_ALL=C /usr/bin/grep -aFq 'certificate leaf = H"' "$binary"; then
        echo "Development peer trust found in production binary $binary" >&2
        exit 1
    fi
    if ! LC_ALL=C /usr/bin/grep -aFq "$productionTeam" "$binary"; then
        echo "Missing production peer policy in $binary" >&2
        exit 1
    fi
    requirement+=' and anchor apple generic'
    requirement+=' and certificate 1[field.1.2.840.113635.100.6.2.6] exists'
    requirement+=' and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
    requirement+=" and $productionTeam"
else
    echo "Invalid signing policy arguments" >&2
    exit 1
fi
for key in get-task-allow cs.allow-dyld-environment-variables cs.disable-library-validation cs.allow-unsigned-executable-memory; do
    requirement+=" and ! (entitlement[\"com.apple.security.$key\"] exists)"
done
/usr/bin/codesign --verify --all-architectures --strict -R="$requirement" "$target"
archs=$(/usr/bin/lipo -archs "$binary")
for arch in $archs; do
    details=$(/usr/bin/codesign --display --arch "$arch" --verbose=4 "$target" 2>&1)
    if ! /usr/bin/grep -Eq 'flags=.*[(,]runtime[,)]' <<< "$details"; then
        echo "Missing Hardened Runtime for $target ($arch)" >&2
        exit 1
    fi
done
