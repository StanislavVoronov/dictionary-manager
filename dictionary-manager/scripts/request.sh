#!/usr/bin/env bash
set +x
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# -ge 2 && $# -le 3 ]] || fail 'Использование: request.sh create|update payload.json [--send]'
op=$1; payload=$2; mode=${3:-}
[[ $op == create || $op == update ]] || fail 'Операция должна быть create или update.'
[[ -z $mode || $mode == --send ]] || fail 'Разрешён только флаг --send.'
command -v jq >/dev/null || fail 'Установите jq.'

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
config=${DICTIONARY_CONFIG:-"$root/config.local.json"}
[[ -r $config && -f $payload && -r $payload ]] || fail 'Нужны рабочая локальная конфигурация и файл JSON с данными.'

settings=$(jq -ces --arg op "$op" '
  if length != 1 then error("ожидается один объект конфигурации") else .[0] end
  | . as $cfg | .operations[$op] as $entry
  | if $entry.url != null then
      if (($entry.url | type) != "string") or $entry.route != null
      then error("задайте либо полный url, либо baseUrl и route") else . end
    elif (($cfg.baseUrl | type) != "string") or (($entry.route | type) != "string")
      then error("настройте url или baseUrl и route") else . end
  | if ($entry.requiredFields | type) != "array" then error("настройте requiredFields") else . end
  | {baseUrl, auth, method: $entry.method, route: $entry.route, url: $entry.url,
     requiredFields: $entry.requiredFields}
' -- "$config")
base=$(jq -r '.baseUrl' <<<"$settings")
route=$(jq -r '.route' <<<"$settings")
method=$(jq -r '.method' <<<"$settings")
auth=$(jq -r '.auth' <<<"$settings")
base_re='^https://[[:alnum:].-]+(:[0-9]+)?(/[[:alnum:]._%~-]+)*/?$'
route_re='^(/[[:alnum:]._%~{}-]+)+/?$'
configured=$(jq -r '.url // empty' <<<"$settings")
if [[ $(jq -r '.url != null' <<<"$settings") == true ]]; then
  target_re='^(https://[[:alnum:].-]+(:[0-9]+)?)(/.*)?$'
  [[ $configured =~ $target_re ]] || fail 'url должен быть полным HTTPS-адресом.'
  base=${BASH_REMATCH[1]}
  route=${BASH_REMATCH[3]}
  [[ -z $route || $route == / || $route =~ $route_re ]] || fail 'url должен быть без query или fragment.'
else
  [[ $base =~ $base_re && $route =~ $route_re ]] || fail 'Нужны HTTPS baseUrl и относительный route без query или fragment.'
fi
[[ $auth == none || $auth == bearer ]] || fail 'auth должен быть none или bearer.'
[[ "$op:$method" == create:POST || "$op:$method" == update:PATCH || "$op:$method" == update:PUT ]] || fail 'Допустимы POST для create и PATCH или PUT для update. Для частичных изменений используйте PATCH, если API не поддерживает частичный PUT.'

body=$(jq -ces --arg op "$op" --argjson settings "$settings" '
  ["code", "businessName", "projectKey", "moduleKey", "path", "browserPath",
   "permissions", "responsibleFullName", "responsibleEmail", "teamName"] as $allowed
  | if length != 1 or (.[0] | type) != "object" then error("ожидается один объект JSON") else .[0] end
  | . as $data
  | if any(keys[]; . as $k | ($allowed | index($k)) == null) then error("неизвестное поле") else . end
  | if any(($settings.requiredFields + ["code"] | unique)[]; . as $k | ($data | has($k) | not))
    then error("не заполнены обязательные поля") else . end
  | if any(to_entries[]; if .key == "permissions"
    then ((.value | type) != "array" or any(.value[]; type != "string" or test("[^[:space:]]") == false))
    else (.value | type != "string" or test("[^[:space:]]") == false) end)
    then error("ожидаются непустые строки и массив строк для permissions") else . end
  | if has("path") and ((.path // "") | startswith("/static/") | not)
    then error("публичный путь должен начинаться с /static/") else . end
  | if $op == "update" and length < 2 then error("укажите хотя бы одно изменение кроме code") else . end
' -- "$payload")
if [[ $route == *'{code}'* ]]; then
  [[ $op == update && $route =~ (^|/)\{code\}(/|$) ]] || fail '{code} допустим как сегмент маршрута update.'
  code=$(jq -r '.code' <<<"$body")
  [[ $code != . && $code != .. ]] || fail 'Недопустимый код для сегмента URL.'
  code=$(jq -r '.code | @uri' <<<"$body")
  route=${route//\{code\}/$code}
fi
[[ $route != *'{'* && $route != *'}'* ]] || fail 'Неизвестная подстановка в маршруте.'
url="${base%/}$route"

if [[ $mode != --send ]]; then
  printf '%s %s\n' "$method" "$url"
  jq . <<<"$body"
  exit 0
fi

command -v curl >/dev/null || fail 'Установите curl.'
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
headers=(--header 'Content-Type: application/json' --header 'Accept: application/json')
if [[ $auth == bearer ]]; then
  token=${DICTIONARY_API_TOKEN:-}
  [[ $token =~ ^[[:alnum:]_~+./=-]+$ ]] || fail 'DICTIONARY_API_TOKEN отсутствует или имеет неверный формат.'
  printf 'Authorization: Bearer %s\n' "$token" > "$tmp/headers"
  headers+=(--header "@$tmp/headers")
  unset token DICTIONARY_API_TOKEN
fi
status=$(printf '%s' "$body" | curl --disable --silent --show-error --proto '=https' --globoff --connect-timeout 10 --max-time 30 --request "$method" "${headers[@]}" --data-binary @- --output "$tmp/response" --write-out '%{http_code}' --url "$url") || fail 'Ошибка связи. Проверьте состояние записи перед повторной отправкой.'
printf 'HTTP %s\n' "$status" >&2
cat "$tmp/response"
[[ $status == 2[0-9][0-9] ]]
