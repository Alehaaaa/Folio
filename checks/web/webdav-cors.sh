#!/bin/bash
# Which public WebDAV services let a page on alehaaaa.github.io talk to them?
# A browser sends a CORS preflight (OPTIONS) before PROPFIND/PUT with a
# password; without Access-Control-Allow-Origin in the answer, the browser
# blocks the request. Report only: never fails.
origin="https://alehaaaa.github.io"
echo "| Server | Preflight status | Allow-Origin | Allow-Methods | Allow-Headers |"
echo "|---|---|---|---|---|"
for u in https://webdav.pcloud.com/ https://ewebdav.pcloud.com/ https://app.koofr.net/dav/Koofr/ https://dav.box.com/dav/ \
         https://webdav.yandex.com/ https://dav.mailbox.org/servlet/webdav.infostore/ https://use08.thegood.cloud/remote.php/dav/files/x/ \
         https://webdav.4shared.com/ https://dav.jianguoyun.com/dav/ https://webdav.drivehq.com/; do
  h=$(curl -s -m 15 -o /dev/null -D - -X OPTIONS "$u" -H "Origin: $origin" \
      -H "Access-Control-Request-Method: PROPFIND" -H "Access-Control-Request-Headers: authorization,depth,content-type" | tr -d '\r')
  st=$(echo "$h" | grep -m1 '^HTTP' | cut -d' ' -f2)
  ao=$(echo "$h" | grep -i -m1 '^access-control-allow-origin:' | cut -d' ' -f2-)
  am=$(echo "$h" | grep -i -m1 '^access-control-allow-methods:' | cut -d' ' -f2-)
  ah=$(echo "$h" | grep -i -m1 '^access-control-allow-headers:' | cut -d' ' -f2-)
  echo "| $u | ${st:-no answer} | ${ao:--} | ${am:--} | ${ah:--} |"
done
echo
echo "pCloud's own API (what pcloud-sdk-js uses in browsers):"
echo
echo "| Request | Status | Allow-Origin | Allow-Methods | Allow-Headers |"
echo "|---|---|---|---|---|"
for host in api.pcloud.com eapi.pcloud.com; do
  for m in OPTIONS GET; do
    if [ $m = OPTIONS ]; then extra=(-X OPTIONS -H "Access-Control-Request-Method: POST" -H "Access-Control-Request-Headers: content-type"); else extra=(); fi
    h=$(curl -s -m 15 -o /tmp/body -D - "${extra[@]}" "https://$host/getdigest" -H "Origin: $origin" | tr -d '\r')
    st=$(echo "$h" | grep -m1 '^HTTP' | cut -d' ' -f2)
    ao=$(echo "$h" | grep -i -m1 '^access-control-allow-origin:' | cut -d' ' -f2-)
    am=$(echo "$h" | grep -i -m1 '^access-control-allow-methods:' | cut -d' ' -f2-)
    ah=$(echo "$h" | grep -i -m1 '^access-control-allow-headers:' | cut -d' ' -f2-)
    echo "| $m $host/getdigest | ${st:-no answer} | ${ao:--} | ${am:--} | ${ah:--} |"
  done
  echo "body: $(head -c 200 /tmp/body)"
  st=$(curl -s -m 15 -o /tmp/body -w "%{http_code}" -X POST -H "Origin: $origin" -H "Content-Type: application/x-www-form-urlencoded" --data "x=1" "https://$host/getdigest")
  echo "POST form $host/getdigest: $st $(head -c 120 /tmp/body | tr -d '\n')"
done
echo
echo "pCloud sign-in parameters (a made-up account, expecting 2000 'Log in failed', not 1000 'Log in required'):"
for host in api.pcloud.com eapi.pcloud.com; do
  d=$(curl -s -m 15 "https://$host/getdigest" | python3 -c "import json,sys;print(json.load(sys.stdin)['digest'])")
  g=$(curl -s -m 15 "https://$host/userinfo?getauth=1&logout=1&username=nobody%40example.com&digest=$d&passworddigest=0000" | tr -d '\n\t')
  d=$(curl -s -m 15 "https://$host/getdigest" | python3 -c "import json,sys;print(json.load(sys.stdin)['digest'])")
  f=$(curl -s -m 15 -X POST --data "getauth=1&logout=1&username=nobody%40example.com&digest=$d&passworddigest=0000" "https://$host/userinfo" | tr -d '\n\t')
  echo "$host GET: $g"
  echo "$host POST form: $f"
done
echo "Plain password variants (made-up account):"
for host in eapi.pcloud.com; do
  echo "userinfo password: $(curl -s -m 15 "https://$host/userinfo?getauth=1&logout=1&username=nobody%40example.com&password=wrongpass1" | tr -d '\n\t')"
  echo "userinfo multipart password: $(curl -s -m 15 -F getauth=1 -F logout=1 -F username=nobody@example.com -F password=wrongpass1 "https://$host/userinfo" | tr -d '\n\t')"
  echo "login password: $(curl -s -m 15 "https://$host/login?getauth=1&username=nobody%40example.com&password=wrongpass1" | tr -d '\n\t')"
  d=$(curl -s -m 15 "https://$host/getdigest" | python3 -c "import json,sys;print(json.load(sys.stdin)['digest'])")
  pd=$(python3 -c "import hashlib;s=lambda x:hashlib.sha1(x.encode()).hexdigest();print(s('wrongpass1'+s('nobody@example.com')+'$d'))")
  echo "userinfo real-shaped digest: $(curl -s -m 15 "https://$host/userinfo?getauth=1&logout=1&username=nobody%40example.com&digest=$d&passworddigest=$pd" | tr -d '\n\t')"
done
exit 0
