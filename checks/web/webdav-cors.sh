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
exit 0
