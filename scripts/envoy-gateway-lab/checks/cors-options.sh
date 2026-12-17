#!/bin/bash
# OPTIONS rule check. Usage: checks/cors-options.sh HTTPS_PORT   (nginx 18443, Envoy 28443)
# 1 a real preflight (Origin + Access-Control-Request-Method) must still be answered with the CORS headers
# 2 an OPTIONS with Origin but no Access-Control-Request-Method, to a backend that sets Allow-Credentials (cors=1),
#   must no longer return Access-Control-Allow-Credentials on Envoy
# 3 a GET with cors=1 still gets "*" and no credentials header (unchanged)
LAB="$(cd "$(dirname "$0")/.." && pwd)"; port="$1"
echo "# port $port"
for u in "https://stac.ai.hotosm.org/stac/x" "https://api.imagery.hotosm.org/stac/x" "https://api.imagery.hotosm.org/raster/x"; do
  for t in "preflight|-X OPTIONS -H Origin:https://app.example -H Access-Control-Request-Method:GET -H Access-Control-Request-Headers:authorization" \
           "options-no-acrm|-X OPTIONS -H Origin:https://app.example" "get|-H Origin:https://app.example"; do
    name="${t%%|*}"; args="${t#*|}"
    echo "## ${u#https://} $name"
    curl -sS --noproxy '*' --cacert "$LAB/.work/certs/ca.crt" --connect-to "::127.0.0.1:$port" --max-time 20 -D - -o /dev/null $args "$u?cors=1" \
      | tr -d '\r' | grep -i '^\(HTTP\|access-control\|vary\)' | sed 's/^/  /'
  done
done
