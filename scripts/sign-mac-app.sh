#!/bin/bash
set -euo pipefail

app="${1:?expected an app bundle}"
connector="$app/Contents/Helpers/Logcat Mini 跳板机连接.app"
preference_domain=com.songran.LogcatMini.Build
identity=$(/usr/bin/defaults read "$preference_domain" bastionSigningIdentity 2>/dev/null || true)

if [[ -n "$identity" ]]; then
    # Select the exact certificate name, including when two renewals overlap.
    identities=$(/usr/bin/security find-identity -v -p codesigning)
    fingerprint=$(awk -v name="$identity" 'index($0, "\"" name "\"") { print $2; exit }' <<< "$identities")
    if [[ -z "$fingerprint" ]]; then
        echo "钥匙串中找不到已配置的跳板机代码签名证书：$identity" >&2
        exit 1
    fi
    /usr/bin/codesign --force --sign "$fingerprint" "$connector"
else
    echo "此构建账户尚未配置 bastionSigningIdentity，跳板机连接工具将使用临时签名。" >&2
    /usr/bin/codesign --force --sign - "$connector"
fi

# Seal nested code first. Recursive signing of the outer app replaces the connector's identity.
/usr/bin/codesign --force --sign - "$app/Contents/MacOS/IOSSimulatorBridge"
/usr/bin/codesign --force --sign - "$app"
/usr/bin/codesign --verify --deep --strict "$app"
