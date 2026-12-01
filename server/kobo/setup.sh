#!/bin/bash
# Puts Folio Kobo on your free Cloudflare account and prints what to enter in
# Folio and on the Kobo. Needs Node (npx). Run it again any time to redeploy.
set -euo pipefail
cd "$(dirname "$0")"
W="npx --yes wrangler@4"

$W whoami >/dev/null 2>&1 || $W login

if grep -q REPLACE_WITH_KV_ID wrangler.toml; then
  ID=$($W kv namespace create KV 2>&1 | grep -oE '[0-9a-f]{32}' | head -1)
  [ -n "$ID" ] || { echo "Couldn't create the KV namespace"; exit 1; }
  sed -i.bak "s/REPLACE_WITH_KV_ID/$ID/" wrangler.toml && rm -f wrangler.toml.bak
fi

URL=$($W deploy 2>&1 | tee /dev/stderr | grep -oE 'https://[a-zA-Z0-9.-]+\.workers\.dev' | head -1)
[ -n "$URL" ] || { echo "Deploy didn't print the Worker's address"; exit 1; }

TOKEN_FILE=".folio-token"
if [ ! -s "$TOKEN_FILE" ]; then
  LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 32 > "$TOKEN_FILE.new"
  printf '%s' "$(cat "$TOKEN_FILE.new")" | $W secret put FOLIO_TOKEN
  mv "$TOKEN_FILE.new" "$TOKEN_FILE"
fi
TOKEN=$(cat "$TOKEN_FILE")

echo
echo "Folio Kobo is running."
echo
echo "In Folio, Settings › Sync › Kobo, paste:"
echo "  $URL/kobo/$TOKEN"
echo
echo "On the Kobo (connect it by USB), open .kobo/Kobo/Kobo eReader.conf and,"
echo "under [OneStoreServices], set:"
echo "  api_endpoint=$URL/kobo/$TOKEN"
