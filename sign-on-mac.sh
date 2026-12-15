#!/bin/bash
# Run on a Mac where the signing certificate's private key is in Keychain.
set -euo pipefail
ipa=${1:-DriveCheck-unsigned.ipa}
profile=${2:?Pass the path to the device provisioning profile as the second argument}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
security cms -D -i "$profile" > "$work/profile.plist"
security find-identity -v -p codesigning > "$work/identities"
ditto -x -k "$ipa" "$work"
app="$work/Payload/DriveCheck.app"
identity=$(python3 - "$work" <<'PY'
from pathlib import Path
import datetime,hashlib,plistlib,sys
root=Path(sys.argv[1])
profile=plistlib.loads((root/'profile.plist').read_bytes())
info=plistlib.loads((root/'Payload/DriveCheck.app/Info.plist').read_bytes())
bundle=info['CFBundleIdentifier']
if bundle!='com.andromedagoddamn.drivecheck': sys.exit('Unexpected bundle ID')
if not profile.get('ProvisionedDevices'): sys.exit('Expected development or Ad Hoc device profile')
if profile['ExpirationDate'] <= datetime.datetime.utcnow(): sys.exit('Expired profile')
prefix=profile['ApplicationIdentifierPrefix'][0]+'.'
appID=prefix+bundle
rights=profile['Entitlements']
allowed=rights['application-identifier']
if allowed!=appID and not (allowed.endswith('*') and appID.startswith(allowed[:-1])):
    sys.exit('Profile does not cover DriveCheck')
ent={'application-identifier':appID,'com.apple.developer.team-identifier':profile['TeamIdentifier'][0],
     'get-task-allow':rights.get('get-task-allow',False)}
(root/'rights.plist').write_bytes(plistlib.dumps(ent))
identities=(root/'identities').read_text()
for cert in profile['DeveloperCertificates']:
    sha=hashlib.sha1(cert).hexdigest().upper()
    if sha in identities:
        print(sha)
        break
else: sys.exit('No matching certificate with private key in Keychain')
PY
)
cp "$profile" "$app/embedded.mobileprovision"
codesign --force --sign "$identity" --entitlements "$work/rights.plist" --generate-entitlement-der "$app"
codesign --verify --strict --verbose "$app"
ditto -c -k --keepParent "$work/Payload" DriveCheck.ipa
unzip -tq DriveCheck.ipa
