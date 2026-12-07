#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
cd "$tmp"
export DICTIONARY_CONFIG="$tmp/config.local.json"
export CURL_TRACE="$tmp/trace"
export EXPECTED_CREATE="$tmp/create.json" EXPECTED_UPDATE="$tmp/update.json"
export PATH="$tmp/bin:$PATH"
mkdir bin
# Test double: consumes the actual curl args and input, never opens a socket.
cat > bin/curl <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$CURL_TRACE"
[[ $1 == --disable ]]
while [[ $# -gt 0 ]]; do
  case $1 in
    --header)
      if [[ $2 == @* ]]; then
        grep -qx 'Authorization: Bearer test-token' "${2#@}"
        [[ -z ${DICTIONARY_API_TOKEN:-} ]]
      fi
      shift 2 ;;
    --output) response=$2; shift 2 ;;
    --request) method=$2; shift 2 ;;
    --url) url=$2; shift 2 ;;
    *) shift ;;
  esac
done
if [[ $method == PATCH ]]; then
  [[ $url == 'https://example.test/api/entries/ci12345_profile' ]]
  jq -e --slurpfile expected "$EXPECTED_UPDATE" '. == $expected[0]' >/dev/null
else
  [[ $method == POST && $url == 'https://example.test/api/entries' ]]
  jq -e --slurpfile expected "$EXPECTED_CREATE" '. == $expected[0]' >/dev/null
fi
printf '{"mock":true}\n' > "$response"
printf '%s' "${MOCK_STATUS:-200}"
MOCK
chmod +x bin/curl
jq '.baseUrl = "https://example.test/api/"
    | .operations.create.route = "/entries"
    | .operations.update.url = "https://example.test/api/entries/{code}"' "$root/config.json" > "$DICTIONARY_CONFIG"
cat > create.json <<'JSON'
{"code":"ci12345_profile","businessName":"Профиль клиента","projectKey":"ci12345","moduleKey":"profile","path":"/static/profile","browserPath":"/profile","permissions":["profile.read"],"responsibleFullName":"Петров Пётр Иванович","responsibleEmail":"owner@example.test"}
JSON
printf '{"code":"ci12345_profile","teamName":"Профиль"}\n' > update.json
request() { bash "$root/scripts/request.sh" "$@"; }
reject() { if request "$@" >/dev/null 2>&1; then printf 'Expected rejection: %s\n' "$*" >&2; exit 1; fi; }
request create create.json > preview
grep -qx 'POST https://example.test/api/entries' preview
request update update.json > preview
grep -qx 'PATCH https://example.test/api/entries/ci12345_profile' preview
sed '1d' preview | jq -e --slurpfile expected update.json '. == $expected[0]' >/dev/null
[[ ! -e $CURL_TRACE ]]
reject create update.json
jq '.path = "/public/profile"' create.json > bad.json
reject create bad.json
printf '{"code":"ci12345_profile","path":"/static-profile"}\n' > bad.json
reject update bad.json
reject update bad.json --send
for field in businessName responsibleFullName responsibleEmail; do
  jq --arg field "$field" 'del(.[$field])' create.json > bad.json
  reject create bad.json --send
done
printf '{"code":"ci12345_profile"}\n' > bad.json
reject update bad.json --send
printf '{"code":"ci12345_profile","permissions":"profile.read"}\n' > bad.json
reject update bad.json --send
printf '{"code":"ci12345_profile","extra":"unknown"}\n' > bad.json
reject update bad.json --send
[[ ! -e $CURL_TRACE ]]
request create create.json --send | jq -e '.mock'
request update update.json --send | jq -e '.mock'
MOCK_STATUS=422 reject update update.json --send
jq '.auth = "bearer"' "$DICTIONARY_CONFIG" > bearer.json
mv bearer.json "$DICTIONARY_CONFIG"
DICTIONARY_API_TOKEN= reject update update.json --send
DICTIONARY_API_TOKEN=test-token request update update.json --send | jq -e '.mock'
! grep -q 'test-token' "$CURL_TRACE"
printf 'Request tests passed (no live API calls).\n'
