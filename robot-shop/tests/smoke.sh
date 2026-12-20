#!/usr/bin/env bash
# End-to-end smoke test: one complete purchase through the public entry point.
#
#   ./smoke.sh http://localhost:8080          # docker compose (CI pull requests)
#   ./smoke.sh http://<nlb-or-domain>         # after a deploy to EKS
#
# Every step goes through web's nginx exactly as the browser does, so a pass
# proves the whole chain: catalogue -> MongoDB, user -> MongoDB + Redis,
# cart -> Redis, shipping -> MySQL, payment -> cart + user + RabbitMQ,
# ratings -> MySQL. It also checks that internal endpoints stay blocked.
#
# Needs bash, curl and python3 (or python). Exits non-zero on the first failure.
set -euo pipefail

BASE="${1:?usage: smoke.sh <base-url>}"
BASE="${BASE%/}"
API="$BASE/api"
# Retries cover a stack that is still warming up (JVM start, Sentinel election).
WAIT_SECONDS="${WAIT_SECONDS:-180}"

PY=""
for c in python3 python; do
  if "$c" -c 'import json' >/dev/null 2>&1; then PY="$c"; break; fi
done
[ -n "$PY" ] || { echo "python 3 is required" >&2; exit 1; }

body="$(mktemp)"
trap 'rm -f "$body" "$body.asset"' EXIT

pass() { printf '  ok   %s\n' "$*"; }
fail() { printf '  FAIL %s\n' "$*" >&2; printf '       response: %s\n' "$(head -c 300 "$body")" >&2; exit 1; }

# req METHOD PATH [JSON-BODY] -> sets $code, response in $body
req() {
  local method="$1" path="$2" data="${3:-}"
  if [ -n "$data" ]; then
    code="$(curl -sS -m 30 -o "$body" -w '%{http_code}' -X "$method" \
            -H 'Content-Type: application/json' -d "$data" "$API$path")" || code=000
  else
    code="$(curl -sS -m 30 -o "$body" -w '%{http_code}' -X "$method" "$API$path")" || code=000
  fi
}

# json EXPR -> evaluates EXPR against the last response, bound to `d`
json() { "$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); print($1)" "$body"; }

echo "smoke test against $BASE"

# 1. Wait until the catalogue answers through web (the slowest path to come up).
deadline=$(( $(date +%s) + WAIT_SECONDS ))
until req GET /catalogue/products && [ "$code" = 200 ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "catalogue not ready after ${WAIT_SECONDS}s (last HTTP $code)"
  sleep 5
done
count="$(json 'len(d)')"
[ "$count" -gt 0 ] || fail "catalogue returned no products"
sku="$(json 'd[0]["sku"]')"
pass "catalogue: $count products (using $sku)"

# 2. Demo user login (seeded by mongo/seed.js and the Atlas seed job).
req POST /user/login '{"name":"user","password":"password"}'
[ "$code" = 200 ] || fail "login returned HTTP $code"
pass "login"

# 3. Anonymous session id, as the frontend gets on first visit.
req GET /user/uniqueid
[ "$code" = 200 ] || fail "uniqueid returned HTTP $code"
id="$(json 'd["uuid"]')"
pass "session $id"

# 4. Cart.
req GET "/cart/add/$id/$sku/1"
[ "$code" = 200 ] || fail "cart add returned HTTP $code"
pass "cart add: total $(json 'd["total"]')"

# 5. Shipping: city lookup and cost (MySQL).
req GET /shipping/match/gb/London
[ "$code" = 200 ] || fail "shipping match returned HTTP $code"
city="$(json 'd[0]["uuid"]')"
location="United Kingdom $(json 'd[0]["name"]')"
req GET "/shipping/calc/$city"
[ "$code" = 200 ] || fail "shipping calc returned HTTP $code"
# The frontend adds the human-readable location before confirming.
ship="$("$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); d['location']=sys.argv[2]; print(json.dumps(d))" "$body" "$location")"
pass "shipping calc: $(head -c 80 "$body")"

req POST "/shipping/confirm/$id" "$ship"
[ "$code" = 200 ] || fail "shipping confirm returned HTTP $code"
cart="$(cat "$body")"
pass "shipping confirm: total $(json 'd["total"]')"

# 6. Payment: publishes the order to RabbitMQ and clears the cart.
req POST "/payment/pay/$id" "$cart"
[ "$code" = 200 ] || fail "payment returned HTTP $code"
order="$(json 'd["orderid"]')"
[ -n "$order" ] || fail "payment returned no order id"
pass "payment: order $order"

req GET "/cart/cart/$id"
[ "$code" = 404 ] || fail "cart still present after payment (HTTP $code)"
pass "cart cleared after payment"

# 7. Ratings (MySQL).
req PUT "/ratings/api/rate/$sku/5"
[ "$code" = 200 ] || fail "rate returned HTTP $code"
req GET "/ratings/api/fetch/$sku"
[ "$code" = 200 ] || fail "fetch rating returned HTTP $code"
pass "ratings: $(head -c 80 "$body")"

# 8. Internal endpoints must not be reachable from outside.
for path in /user/users /shipping/memory /cart/metrics /payment/metrics /catalogue/health; do
  req GET "$path"
  [ "$code" = 404 ] || fail "$path is reachable from outside (HTTP $code), expected 404"
done
pass "internal endpoints blocked"

# UI shell: the page and every local script/stylesheet it references load, and
# a deep link (HTML5 route) serves the app instead of a 404.
curl -sS -m 30 -o "$body" "$BASE/" || fail "home page unreachable"
assets="$("$PY" -c 'import re,sys; print("\n".join(re.findall(r"(?:src|href)=\"(/[^\"?]+\.(?:js|css)(?:\?[^\"]*)?)\"", open(sys.argv[1]).read())))' "$body" | tr -d '\r')"
[ -n "$assets" ] || fail "home page references no scripts or stylesheets"
for a in $assets; do
  c="$(curl -sS -m 30 -o "$body.asset" -w '%{http_code}' "$BASE$a")" || c=000
  [ "$c" = 200 ] || fail "UI asset $a returned $c"
done
c="$(curl -sS -m 30 -o "$body" -w '%{http_code}' "$BASE/product/RD-10")" || c=000
[ "$c" = 200 ] && grep -q 'ng-app' "$body" || fail "deep link /product/RD-10 returned $c"
pass "UI assets and deep links: $(echo "$assets" | wc -l | tr -d ' ') files"

echo "smoke test passed"
