#!/bin/bash
# Prints a one-hour installation token for the GitHub App, whose key stays in KMS.
# Every git and gh call runs this, so it reuses a cached token and only signs a new App JWT near expiry.
set -euo pipefail

state_dir=/tmp/orca-github-app
cache=$state_dir/token.json
min_validity_seconds=300

b64url() { base64 -w0 | tr '+/' '-_' | tr -d '='; }

cached_token() {
  jq -er --argjson until $(($(date +%s) + min_validity_seconds)) \
    'select((.expires_at | fromdateiso8601) > $until) | .token' "$cache" 2>/dev/null
}

mint_token() {
  # spiffe-helper retries forever without an agent, which would hang git and gh.
  if ! helper_output=$(timeout 30 spiffe-helper -config /etc/orca/spiffe-helper.hcl 2>&1); then
    echo "Couldn't fetch a JWT SVID: $helper_output" >&2
    exit 1
  fi

  now=$(date +%s)
  header=$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)
  payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$GITHUB_APP_ID" | b64url)
  printf '%s' "$header.$payload" >"$state_dir/signing-input"

  signature=$(
    AWS_ROLE_ARN=$GITHUB_APP_AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE=$state_dir/svid.jwt \
      aws kms sign \
      --key-id "$GITHUB_APP_KMS_KEY" \
      --message-type RAW \
      --signing-algorithm RSASSA_PKCS1_V1_5_SHA_256 \
      --message "fileb://$state_dir/signing-input" \
      --query Signature --output text \
      | base64 -d | b64url
  )

  curl -fsS -X POST \
    -H "Authorization: Bearer $header.$payload.$signature" \
    -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/app/installations/$GITHUB_APP_INSTALLATION_ID/access_tokens" \
    | jq -e '{token, expires_at}' >"$cache.tmp"
  mv "$cache.tmp" "$cache"
}

mkdir -p -m 700 "$state_dir"
# Parallel git and gh calls would otherwise each mint a token when the cache is stale.
exec 9>"$state_dir/lock"
flock -w 60 9

if ! token=$(cached_token); then
  mint_token
  token=$(jq -er .token "$cache")
fi
printf '%s\n' "$token"
