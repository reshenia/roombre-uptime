#!/bin/bash
# Проверка отвън на сайтовете на server.roombre.app и на roombre.com (superhosting) — върви в GitHub Actions
# на всеки ~5 минути (GitHub понякога закъснява с няколко минути).
#
# Какво прави при проблем:
#   1. Проверява пак след 60 с — кратко трепване не вдига никого.
#   2. Щом се потвърди: събужда Claude (задачата в облака, ако FIRE_URL е зададен).
#   3. Ако продължава и на следващата проверка: известие на телефона (ntfy).
#   4. При възстановяване: тихо известие „отново работи“.
# Състоянието се пази в state/status.json (commit в това хранилище).
set -u
mkdir -p state
STATE=state/status.json
[ -f "$STATE" ] || echo '{}' > "$STATE"
NOW=$(date -u +%FT%TZ)

# име|вид|цел|очаквано
TARGETS=(
  "app.roombre.com|http|https://app.roombre.com/healthz|ok"
  "support.roombre.app|http|https://support.roombre.app/login|200"
  "epicstamp.com|http|https://epicstamp.com/robots.txt|200"
  "vedro.one|http|https://vedro.one/robots.txt|200"
  "krasotata.net|http|https://krasotata.net/robots.txt|200"
  "roombre.com|http|https://roombre.com/robots.txt|200"
  "roombre.com блог|http|https://roombre.com/blog/|200"
  "dns ns1.roombre.app|dns|bfree.bg|SOA"
)

# Сървърите зад Cloudflare (за проверка покрай него, ако Cloudflare спре проверката)
declare -A ORIGINS=( [roombre.com]=164.138.218.155 )

probe() {   # probe <вид> <цел> <очаквано> → „ok“ или описание на проблема
    local kind=$1 target=$2 want=$3 out code body
    if [ "$kind" = dns ]; then
        out=$(dig +time=5 +tries=2 @ns1.roombre.app "$target" SOA +short 2>&1)
        [ -n "$out" ] && ! grep -qi 'timed out\|refused\|no servers' <<<"$out" && echo ok || echo "DNS не отговаря: ${out:0:80}"
        return
    fi
    body=$(curl -s -m 25 -A 'RoombreUptime/1.0 (+github actions)' -w '\n%{http_code}' "$target" 2>&1)
    code=${body##*$'\n'}; body=${body%$'\n'*}
    # Cloudflare понякога показва „Just a moment…“ на машините на GitHub. Значи
    # Cloudflare работи — тогава питаме направо хостинга зад него.
    if [ "$code" = 403 ] && grep -q 'challenge-platform' <<<"$body"; then
        host=${target#https://}; host=${host%%/*}
        origin=${ORIGINS[$host]:-}
        if [ -n "$origin" ]; then
            body=$(curl -s -m 25 --resolve "$host:443:$origin" -w '\n%{http_code}' "$target" 2>&1)
            code=${body##*$'\n'}; body=${body%$'\n'*}
        fi
    fi
    if [ "$want" = ok ]; then
        [ "$code" = 200 ] && [ "${body:0:2}" = ok ] && echo ok || echo "код $code, отговор „${body:0:40}“"
    else
        [ "$code" = "$want" ] && echo ok || echo "код $code"
    fi
}

declare -A RESULT
# Първо минаваме всички; провалилите се пробваме пак след ОБЩА пауза от 45 с
# (ако целият сървър лежи, иначе проверката би траяла по минута на адрес).
FAILED=()
for t in "${TARGETS[@]}"; do
    IFS='|' read -r name kind target want <<<"$t"
    RESULT[$name]=$(probe "$kind" "$target" "$want")
    [ "${RESULT[$name]}" = ok ] || FAILED+=("$t")
done
if [ ${#FAILED[@]} -gt 0 ]; then
    sleep 45
    for t in "${FAILED[@]}"; do
        IFS='|' read -r name kind target want <<<"$t"
        RESULT[$name]=$(probe "$kind" "$target" "$want")
    done
fi
for t in "${TARGETS[@]}"; do IFS='|' read -r name _ <<<"$t"; echo "$name: ${RESULT[$name]}"; done

notify() {   # notify <приоритет> <заглавие> <текст>
    [ -n "${NTFY_TOPIC:-}" ] || return 0
    # JSON, а не заглавки: кирилицата в HTTP заглавка пристига като „???“.
    local prio=5; [ "$1" = urgent ] || prio=3
    python3 -c 'import json,sys; print(json.dumps({"topic":sys.argv[1],"title":sys.argv[2],"message":sys.argv[3],"priority":int(sys.argv[4]),"tags":["rotating_light"]}, ensure_ascii=False))' \
        "$NTFY_TOPIC" "$2" "$3" "$prio" |
    curl -s -m 15 -H "Content-Type: application/json; charset=utf-8" --data-binary @- https://ntfy.sh/ >/dev/null || true
}
fire() {     # fire <текст> — събужда Claude
    [ -n "${FIRE_URL:-}" ] && [ -n "${FIRE_TOKEN:-}" ] || return 0
    local payload
    payload=$(python3 -c 'import json,sys; print(json.dumps({"text": sys.argv[1]}))' "$1")
    curl -s -m 20 -X POST "$FIRE_URL" -H "Authorization: Bearer $FIRE_TOKEN" \
         -H "anthropic-version: 2023-06-01" -H "Content-Type: application/json" -d "$payload" \
         -o /dev/null -w "fire: %{http_code}\n" || true
}

# Сравнение със старото състояние
python3 - "$STATE" "$NOW" "$(for k in "${!RESULT[@]}"; do printf '%s\t%s\n' "$k" "${RESULT[$k]}"; done)" > actions.txt <<'PY'
import json, sys
path, now, lines = sys.argv[1], sys.argv[2], sys.argv[3]
st = json.load(open(path))
cur = dict(l.split('\t', 1) for l in lines.splitlines() if '\t' in l)
acts = []
for name, res in cur.items():
    s = st.get(name, {"down_since": None, "checks_down": 0, "phone_at": None})
    if res == "ok":
        if s.get("down_since"):
            acts.append(("recovered", name, f"{name} отново работи (лежеше от {s['down_since']})"))
        s = {"down_since": None, "checks_down": 0, "phone_at": None}
    else:
        s["checks_down"] = s.get("checks_down", 0) + 1
        if not s.get("down_since"):
            s["down_since"] = now
            acts.append(("fire", name, f"Проверка отвън: {name} не отговаря ({res}) от {now}."))
        if s["checks_down"] >= 2 and not s.get("phone_at"):
            s["phone_at"] = now
            acts.append(("phone", name, f"{name} не отговаря от {s['down_since']} — {res}. Claude е уведомен."))
        elif s["checks_down"] >= 2 and s.get("phone_at") and s["checks_down"] % 30 == 0:
            acts.append(("phone", name, f"{name} още не отговаря (от {s['down_since']}) — {res}."))
    st[name] = s
st["_last_check"] = now
if any(v.get("down_since") for k, v in st.items() if not k.startswith("_")) or acts or now[8:10] == "01":
    st["_keepalive"] = now[:10]
json.dump(st, open(path, "w"), ensure_ascii=False, indent=1, sort_keys=True)
for a in acts:
    print("\t".join(a))
PY

FIRE_TEXT=""
while IFS=$'\t' read -r act name text; do
    [ -z "$act" ] && continue
    echo "→ $act $name"
    case $act in
        fire)      FIRE_TEXT+="$text"$'\n' ;;
        phone)     notify urgent "Roombre: $name не отговаря" "$text" ;;
        recovered) notify low "Roombre: $name работи" "$text"; FIRE_TEXT+="$text"$'\n' ;;
    esac
done < actions.txt
[ -n "$FIRE_TEXT" ] && fire "$FIRE_TEXT"
rm -f actions.txt

# Запис само при промяна (иначе историята се пълни с еднакви редове).
# _last_check се сменя всеки път — затова сравняваме без него.
if git status --porcelain -- state | grep -q '^??' || [ -n "$(git diff -I '_last_check' -- "$STATE")" ]; then
    git config user.name 'roombre-uptime'; git config user.email 'uptime@roombre.app'
    git add state && git commit -qm "състояние $NOW" && git push -q || true
fi
