#!/bin/sh
# Fails when Teleport's own code awaits an async method through Objective-C.
#
# Swift calls an `@objc` async method (one that is `@objc` and in an extension, such as LiveKit's
# `setMicrophone`, or anything added in an extension of an `@objcMembers` class) with objc_msgSend
# and a completion block that resumes a continuation. That bridge crashed Teleport three times in
# 0.3.0 and 0.3.1 (EXC_BAD_ACCESS in UnsafeContinuation.resume). The compiler emits an
# "@objc completion handler block implementation" in the calling module for each such call, so
# none may appear in Teleport's object files. Call a class-body method, a completion-handler API
# through `firstAnswer`, or a free function instead.
#
# Run after `swift build`.
set -eu
cd "$(dirname "$0")/.."

objects=$(find .build \( -path "*/Teleport-p.build/*" -o -path "*/debug/Teleport.build/*" -o -path "*/release/Teleport.build/*" \) -name "*.o" 2>/dev/null)
if [ -z "$objects" ]; then
    echo "check-objc-async: no Teleport object files under .build; run swift build first" >&2
    exit 2
fi

found=0
for object in $objects; do
    hits=$(nm "$object" 2>/dev/null | swift demangle | grep "completion handler block implementation" | grep -v " U " | sed 's/^[0-9a-f ]*[a-zA-Z] //' | sort -u || true)
    if [ -n "$hits" ]; then
        echo "$(basename "$object") awaits an @objc async method through the Objective-C bridge:" >&2
        echo "$hits" | sed 's/^/  /' >&2
        found=1
    fi
done

if [ "$found" -ne 0 ]; then
    echo "check-objc-async: see the comment at the top of scripts/check-objc-async.sh" >&2
    exit 1
fi
echo "check-objc-async: no Objective-C async bridges in Teleport's code ($(echo "$objects" | wc -l | tr -d ' ') objects)"
