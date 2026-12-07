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
if [[ -n ${EXPECTED_URL:-} ]]; then
  [[ $url == "$EXPECTED_URL" && $method == "$EXPECTED_METHOD" ]]
  jq -e --slurpfile expected "$EXPECTED_BODY" '. == $expected[0]' >/dev/null
elif [[ $method == PATCH ]]; then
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
    | .operations.update.url = "https://example.test/api/entries/{code}"
    | .dictionaries.menu.operations.create |= (.url = "https://menu.example.test/api/menus"
        | .fields = {title: {purpose: "Название меню"}, items: {purpose: "Пункты меню"}}
        | .requiredFields = ["title", "items"])
    | .dictionaries["start-page-rules"].operations.update |= (.url = "https://rules.example.test/api/start-page-rules"
        | .fields = {ruleId: {purpose: "Идентификатор правила"}, destination: {purpose: "Стартовая страница"}}
        | .requiredFields = ["ruleId", "destination"])' "$root/config.json" > "$DICTIONARY_CONFIG"
cat > create.json <<'JSON'
{"code":"ci12345_profile","businessName":"Профиль клиента","projectKey":"ci12345","moduleKey":"profile","path":"/static/profile","browserPath":"/profile","permissions":["profile.read"],"responsibleFullName":"Петров Пётр Иванович","responsibleEmail":"owner@example.test","junctions":{"iftSb":"https://ift.example.test/profile","iftGf":"https://ift.example.test/profile","psi":"http://psi.example.test:8080/profile","prom":"https://prom.example.test/profile"}}
JSON
printf '{"code":"ci12345_profile","teamName":"Профиль"}\n' > update.json
printf '{"title":"Профиль","items":[{"url":"/profile"}]}\n' > menu.json
printf '{"ruleId":42,"destination":"/profile"}\n' > rule.json
request() { bash "$root/scripts/request.sh" "$@"; }
reject() { if request "$@" >/dev/null 2>&1; then printf 'Expected rejection: %s\n' "$*" >&2; exit 1; fi; }
request create create.json > preview
grep -qx 'POST https://example.test/api/entries' preview
sed '1d' preview | jq -e --slurpfile expected create.json '. == $expected[0]' >/dev/null
request update update.json > preview
grep -qx 'PATCH https://example.test/api/entries/ci12345_profile' preview
sed '1d' preview | jq -e --slurpfile expected update.json '. == $expected[0]' >/dev/null
[[ ! -e $CURL_TRACE ]]
request --dictionary menu create menu.json > preview
grep -qx 'POST https://menu.example.test/api/menus' preview
sed '1d' preview | jq -e --slurpfile expected menu.json '. == $expected[0]' >/dev/null
request --dictionary start-page-rules update rule.json > preview
grep -qx 'PATCH https://rules.example.test/api/start-page-rules' preview
reject --dictionary start-page-rules create menu.json
reject --dictionary menu create create.json
reject --dictionary unknown create menu.json
jq 'del(.dictionaries.menu.operations.create.fields.title.purpose)' "$DICTIONARY_CONFIG" > incomplete-menu-config.json
DICTIONARY_CONFIG="$tmp/incomplete-menu-config.json" reject --dictionary menu create menu.json
reject create update.json
jq '.path = "/public/profile"' create.json > bad.json
reject create bad.json
printf '{"code":"ci12345_profile","path":"/static-profile"}\n' > bad.json
reject update bad.json
reject update bad.json --send
for field in businessName responsibleFullName responsibleEmail junctions; do
  jq --arg field "$field" 'del(.[$field])' create.json > bad.json
  reject create bad.json --send
done
jq '.operations.create.requiredFields -= ["junctions"]' "$DICTIONARY_CONFIG" > old-config.json
jq 'del(.junctions)' create.json > no-junctions.json
DICTIONARY_CONFIG="$tmp/old-config.json" reject create no-junctions.json
printf '{"code":"ci12345_profile"}\n' > bad.json
reject update bad.json --send
printf '{"code":"ci12345_profile","permissions":"profile.read"}\n' > bad.json
reject update bad.json --send
printf '{"code":"ci12345_profile","extra":"unknown"}\n' > bad.json
reject update bad.json --send
for change in '.junctions = null' '.junctions = []' 'del(.junctions.iftGf)' 'del(.junctions.psi)' \
  'del(.junctions.prom)' '.junctions.extra = .junctions.iftGf' '.junctions.iftGf = "/static/profile"' \
  '.junctions.iftSb = "https://"' '.junctions.iftGf = "https://user:pass@ift.example.test/profile"' \
  '.junctions.prom += "#fragment"' '.junctions.prom += "\n"' '.junctions.prom += "\u0000"' \
  '.junctions.prom = "https://[.]/profile"' '.junctions.prom = "https://prom.example.test:65536/profile"' \
  '.junctions.iftGf = 42' '.junctions.psi = .junctions.prom' \
  '.junctions.iftSb = .junctions.psi'; do
  jq "{code, junctions} | $change" create.json > bad.json
  reject update bad.json
done
[[ ! -e $CURL_TRACE ]]
request create create.json --send | jq -e '.mock'
request update update.json --send | jq -e '.mock'
jq '{code, junctions} | del(.junctions.iftSb)' create.json > junctions-update.json
EXPECTED_UPDATE="$tmp/junctions-update.json" request update junctions-update.json --send | jq -e '.mock'
EXPECTED_URL=https://menu.example.test/api/menus EXPECTED_METHOD=POST EXPECTED_BODY="$tmp/menu.json" \
  request --dictionary menu create menu.json --send | jq -e '.mock'
EXPECTED_URL=https://rules.example.test/api/start-page-rules EXPECTED_METHOD=PATCH EXPECTED_BODY="$tmp/rule.json" \
  request --dictionary start-page-rules update rule.json --send | jq -e '.mock'
MOCK_STATUS=422 reject update update.json --send
jq '.auth = "bearer"' "$DICTIONARY_CONFIG" > bearer.json
mv bearer.json "$DICTIONARY_CONFIG"
DICTIONARY_API_TOKEN= reject update update.json --send
DICTIONARY_API_TOKEN=test-token request update update.json --send | jq -e '.mock'
! grep -q 'test-token' "$CURL_TRACE"
printf 'Request tests passed (no live API calls).\n'
