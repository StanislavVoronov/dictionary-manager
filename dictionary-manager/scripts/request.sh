#!/usr/bin/env bash
set +x
set -euo pipefail

fail() { printf '%s\n' "$*" >&2; exit 1; }
usage='Использование: request.sh [--dictionary modules|start-page-rules|menu] create|update payload.json [--send]'
dictionary=modules
if [[ ${1:-} == --dictionary ]]; then
  [[ $# -ge 2 ]] || fail "$usage"
  dictionary=$2
  shift 2
fi
[[ $dictionary == modules || $dictionary == start-page-rules || $dictionary == menu ]] || fail 'Неизвестный справочник.'
[[ $# -ge 2 && $# -le 3 ]] || fail "$usage"
op=$1; payload=$2; mode=${3:-}
[[ $op == create || $op == update ]] || fail 'Операция должна быть create или update.'
[[ -z $mode || $mode == --send ]] || fail 'Разрешён только флаг --send.'
command -v jq >/dev/null || fail 'Установите jq.'

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
config=${DICTIONARY_CONFIG:-"$root/config.local.json"}
[[ -r $config && -f $payload && -r $payload ]] || fail 'Нужны рабочая локальная конфигурация и файл JSON с данными.'

settings=$(jq -ces --arg op "$op" --arg dictionary "$dictionary" '
  if length != 1 then error("ожидается один объект конфигурации") else .[0] end
  | (if $dictionary == "modules" then . else .dictionaries[$dictionary] end) as $cfg
  | $cfg.operations[$op] as $entry
  | if ($entry | type) != "object" then error("настройте операцию выбранного справочника")
    elif $entry.url != null then
      if (($entry.url | type) != "string") or $entry.route != null
      then error("задайте либо полный url, либо baseUrl и route") else . end
    elif (($cfg.baseUrl | type) != "string") or (($entry.route | type) != "string")
      then error("настройте url или baseUrl и route") else . end
  | if ($entry.requiredFields | type) != "array" then error("настройте requiredFields") else . end
  | if $dictionary != "modules" then
      if ($entry.fields | type) != "object" or ($entry.fields | length) == 0
        then error("настройте fields для операции выбранного справочника")
      elif any($entry.fields[]; if type == "object" then
        (.purpose | if type == "string" then test("[^[:space:]]") | not else true end)
        else true end)
        then error("укажите назначение каждого поля в purpose")
      elif any($entry.requiredFields[]; . as $field | $entry.fields | has($field) | not)
        then error("обязательные поля должны быть описаны в fields")
      else . end
    else . end
  | {baseUrl: $cfg.baseUrl, auth: $cfg.auth, method: $entry.method, route: $entry.route,
     url: $entry.url, requiredFields: $entry.requiredFields, fields: $entry.fields}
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

body=$(jq -ces --arg op "$op" --arg dictionary "$dictionary" --argjson settings "$settings" '
  def is_junction_url:
    if type == "string" then
      (capture("\\Ahttps?://(\\[[0-9a-f]*:[0-9a-f:.]+\\]|[a-z0-9][a-z0-9_.-]*)(:(?<port>[0-9]{1,5}))?([/?][^[:space:][:cntrl:]#\\\\]*)?\\z"; "i")
        | (.port // "1" | tonumber) as $port | $port > 0 and $port <= 65535) // false
    else false end;
  def validate_junctions:
    . as $junctions
    | if type != "object" then error("junctions должен быть объектом с адресами по средам")
      elif any(keys[]; . != "iftSb" and . != "iftGf" and . != "psi" and . != "prom")
        then error("в junctions указана неизвестная среда")
      elif any("iftGf", "psi", "prom"; . as $env | $junctions | has($env) | not)
        then error("в junctions нужны адреса ИФТ ГФ, ПСИ и ПРОМ")
      elif any(.[]; is_junction_url | not)
        then error("адреса джанкшенов должны быть полными HTTP(S) URL без учётных данных и фрагмента")
      elif (([.iftGf, .psi, .prom] | unique | length) != 3) or .iftSb == .psi or .iftSb == .prom
        then error("адреса сред должны различаться; ИФТ СБ может совпадать с ИФТ ГФ")
      else . end;
  def validate_module:
    if any(to_entries[]; if .key == "permissions"
      then ((.value | type) != "array" or any(.value[]; type != "string" or test("[^[:space:]]") == false))
      elif .key == "junctions" then false
      else (.value | type != "string" or test("[^[:space:]]") == false) end)
      then error("ожидаются непустые строки и массив строк для permissions") else . end
    | if has("junctions") then .junctions |= validate_junctions else . end
    | if has("path") and ((.path // "") | startswith("/static/") | not)
      then error("публичный путь должен начинаться с /static/") else . end
    | if $op == "update" and length < 2 then error("укажите хотя бы одно изменение кроме code") else . end;
  (if $dictionary == "modules" then
     ["code", "businessName", "projectKey", "moduleKey", "path", "browserPath",
      "permissions", "responsibleFullName", "responsibleEmail", "teamName", "junctions"]
   else ($settings.fields | keys) end) as $allowed
  | (if $dictionary != "modules" then []
     elif $op == "create" then ["code", "junctions"] else ["code"] end) as $invariants
  | if length != 1 or (.[0] | type) != "object" or (.[0] | length) == 0
    then error("ожидается один непустой объект JSON") else .[0] end
  | . as $data
  | if any(keys[]; . as $k | ($allowed | index($k)) == null) then error("неизвестное поле") else . end
  | if any(($settings.requiredFields + $invariants | unique)[]; . as $k | ($data | has($k) | not))
    then error("не заполнены обязательные поля") else . end
  | if $dictionary == "modules" then validate_module
    elif any(.[]; . == null) then error("пропущенные поля нужно опускать") else . end
' -- "$payload")
if [[ $route == *'{code}'* ]]; then
  [[ $op == update && $route =~ (^|/)\{code\}(/|$) ]] || fail '{code} допустим как сегмент маршрута update.'
  code=$(jq -er '.code | strings | select(test("[^[:space:]]"))' <<<"$body") || fail 'Для маршрута с {code} нужен непустой строковый code.'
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
