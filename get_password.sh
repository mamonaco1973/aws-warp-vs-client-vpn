#!/bin/bash
# ==============================================================================
# get_password.sh - print a lab login from Secrets Manager
# ------------------------------------------------------------------------------
# Usage:
#   ./get_password.sh <user>     print that login
#   ./get_password.sh            print every lab login
#
# Users:
#   engineer, contractor   Entra ID users, for the AWS VPN Client's and
#                          WARP's sign-in (cvw/<user>). Also prints the
#                          current 6-digit MFA code, from the
#                          authenticator secret signin.py registered
#                          (keys/totp-<user>), when Entra asks for one.
#   linux, windows         "labadmin" on linux.lab.internal (SSH) and
#                          windows.lab.internal (RDP) (cvw/<server>)
# ==============================================================================

set -euo pipefail

cd "$(dirname "$0")"

export AWS_DEFAULT_REGION="us-east-1"
export AWS_REGION="us-east-1"

USERS=(engineer contractor linux windows)

show() {
  local secret code=""
  secret=$(aws secretsmanager get-secret-value --secret-id "cvw/$1" \
    --query SecretString --output text 2>/dev/null) || {
    printf "%-11s (not found)\n" "$1"
    return 0
  }
  if [[ -s "keys/totp-$1" ]]; then
    code=$(python3 -I -c '
import base64, hashlib, hmac, struct, sys, time
s = open(sys.argv[1]).read().strip().replace(" ", "").upper()
key = base64.b32decode(s + "=" * (-len(s) % 8))
mac = hmac.new(key, struct.pack(">Q", int(time.time()) // 30),
               hashlib.sha1).digest()
o = mac[-1] & 15
v = struct.unpack(">I", mac[o:o + 4])[0] & 0x7FFFFFFF
print(f"{v % 1000000:06d} (valid {30 - int(time.time()) % 30}s)")
' "keys/totp-$1")
  fi
  jq -r --arg u "$1" --arg c "${code}" \
    '"\($u | . + " " * (11 - length)) \(.username)  \(.password)" +
     (if $c != "" then "  MFA code " + $c else "" end)' <<<"${secret}"
}

if [[ $# -eq 0 ]]; then
  for user in "${USERS[@]}"; do show "${user}"; done
  exit 0
fi

if [[ " ${USERS[*]} " != *" $1 "* ]]; then
  echo "ERROR: Unknown user '$1'. Known users: ${USERS[*]}" >&2
  exit 1
fi
show "$1"
