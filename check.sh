#!/bin/bash
# Проверка отвън на сайтовете на server.roombre.app и на roombre.com (superhosting) — върви в GitHub Actions
# на всеки ~5 минути (GitHub понякога закъснява с няколко минути).
#
# Какво прави при проблем:
#   1. Проверява пак след 60 с — кратко трепване не вдига никого.
#   2. Щом не отговаря и на следващата проверка (~4 мин): събужда Claude (задачата в облака, ако FIRE_URL е зададен).
#   3. Ако продължава и на следващата проверка: известие на телефона (ntfy).
#   4. При възстановяване: тихо известие „отново работи“ (Claude не се буди).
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
    local hdr; hdr=$(mktemp)
    body=$(curl -s -m 25 -A 'RoombreUptime/1.0 (+github actions)' -D "$hdr" -w '\n%{http_code}' "$target" 2>&1)
    code=${body##*$'\n'}; body=${body%$'\n'*}
    # Сайт зад Cloudflare: при ВСЯКА грешка питаме и направо хостинга. Машините на
    # GitHub (Azure) понякога получават от Cloudflare 403 „Just a moment…“ или 503
    # за минути, докато за хората сайтът работи (17.12: 51 „провала“ на блога за
    # 1,5 дни, от България 0 от 192). Тревога само ако и хостингът не отговаря.
    host=${target#https://}; host=${host%%/*}
    origin=${ORIGINS[$host]:-}
    if [ -n "$origin" ] && [ "$code" != "$want" ] && ! { [ "$want" = ok ] && [ "$code" = 200 ]; }; then
        local cfinfo
        cfinfo=$(tr -d '\r' < "$hdr" | grep -i -E '^(server|cf-ray|cf-mitigated|retry-after):' | tr '\n' ' ')
        echo "  $host през Cloudflare: код $code [$cfinfo] «$(tr -s ' \n\t' ' ' <<<"${body:0:160}")»" >&2
        body=$(curl -s -m 25 --resolve "$host:443:$origin" -w '\n%{http_code}' "$target" 2>&1)
        code=${body##*$'\n'}; body=${body%$'\n'*}
        echo "  $host направо от хостинга: код $code" >&2
    fi
    rm -f "$hdr"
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
    python3 -c 'import json,sys; print(json.dumps({"topic":sys.argv[1],"title":sys.argv[2],"message":sys.argv[3],"priority":int(sys.argv[4]),"tags":["rotating_light" if sys.argv[4]=="5" else "white_check_mark"]}, ensure_ascii=False))' \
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
        if s.get("phone_at"):   # „работи“ само ако е имало тревога; кратко мигане мълчи
            acts.append(("recovered", name, f"{name} отново работи (лежеше от {s['down_since']})"))
        s = {"down_since": None, "checks_down": 0, "phone_at": None}
    else:
        s["checks_down"] = s.get("checks_down", 0) + 1
        if not s.get("down_since"):
            s["down_since"] = now
        # Тревога и Claude едва на втората поредна проверка (~4 мин): roombre.com
        # мига за минута-две на споделения хостинг и всяко мигане будеше всички.
        if s["checks_down"] >= 2 and not s.get("phone_at"):
            s["phone_at"] = now
            acts.append(("fire", name, f"Проверка отвън: {name} не отговаря ({res}) от {s['down_since']}."))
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
        recovered) notify low "Roombre: $name работи" "$text" ;;   # без събуждане: оправеното не иска Claude
    esac
done < actions.txt
[ -n "$FIRE_TEXT" ] && fire "$FIRE_TEXT"
rm -f actions.txt

# ── Последна мярка: рестарт на машината през Leaseweb ─────────────────────────
# Само когато сървърът е мъртъв отвътре и отвън — пазачът на него вече не може нищо.
# Всичко трябва да е вярно:
#   • поне 5 от 6-те неща на сървъра (5 сайта + DNS) не отговарят от 15+ минути;
#   • от машината на GitHub интернет и Leaseweb се виждат (не е наш мрежов проблем);
#   • в хранилището няма файл „maintenance“ (планирана работа);
#   • последният рестарт е бил преди повече от 2 часа (без въртене в кръг).
# LSW_KEY / LSW_SERVER — тайни в това хранилище.
SERVER_TARGETS='app.roombre.com support.roombre.app epicstamp.com vedro.one krasotata.net dns ns1.roombre.app'
if [ -n "${LSW_KEY:-}" ] && [ -n "${LSW_SERVER:-}" ] && [ ! -f maintenance ]; then
    verdict=$(python3 - "$STATE" "$NOW" "$SERVER_TARGETS" <<'PY'
import json, sys, datetime as d
st = json.load(open(sys.argv[1])); now = d.datetime.strptime(sys.argv[2], "%Y-%m-%dT%H:%M:%SZ")
names = ["app.roombre.com", "support.roombre.app", "epicstamp.com", "vedro.one", "krasotata.net", "dns ns1.roombre.app"]
def mins(n):
    s = st.get(n, {}).get("down_since")
    return (now - d.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ")).total_seconds() / 60 if s else 0
long_down = [n for n in names if mins(n) >= 15]
last = st.get("_reboot_at")
recent = last and (now - d.datetime.strptime(last, "%Y-%m-%dT%H:%M:%SZ")).total_seconds() < 7200
print("yes" if len(long_down) >= 5 and not recent else "no", len(long_down), "recent" if recent else "")
PY
)
    echo "рестарт? $verdict"
    if [ "${verdict%% *}" = yes ]; then
        net=$(curl -s -m 15 -o /dev/null -w '%{http_code}' https://www.google.com/generate_204)
        lsw=$(curl -s -m 20 -H "X-LSW-Auth: $LSW_KEY" "https://api.leaseweb.com/cloud/v2/virtualServers/$LSW_SERVER" |
              python3 -c 'import sys,json; print(json.load(sys.stdin).get("state",""))' 2>/dev/null)
        if [ "$net" = 204 ] && [ -n "$lsw" ]; then
            action=reboot; [ "$lsw" = RUNNING ] || action=powerOn
            code=$(curl -s -m 30 -o /dev/null -w '%{http_code}' -X POST -H "X-LSW-Auth: $LSW_KEY" \
                   "https://api.leaseweb.com/cloud/v2/virtualServers/$LSW_SERVER/$action")
            echo "Leaseweb $action (състояние беше $lsw): HTTP $code"
            python3 - "$STATE" "$NOW" <<'PY'
import json, sys
st = json.load(open(sys.argv[1])); st["_reboot_at"] = sys.argv[2]
json.dump(st, open(sys.argv[1], "w"), ensure_ascii=False, indent=1, sort_keys=True)
PY
            msg="Сървърът не отговаряше над 15 минути (вътре и отвън). Стражът поиска $action от Leaseweb (беше $lsw, отговор $code). Обикновено тръгва за 3–5 минути."
            notify urgent "Roombre: рестартирам сървъра" "$msg"
            fire "$msg Провери след рестарта: ops status, watchdog-log, errors."
        else
            echo "не рестартирам: интернет от GitHub=$net, Leaseweb състояние='$lsw'"
        fi
    fi
fi

# Запис само при промяна (иначе историята се пълни с еднакви редове).
# _last_check се сменя всеки път — затова сравняваме без него.
if git status --porcelain -- state | grep -q '^??' || [ -n "$(git diff -I '_last_check' -- "$STATE")" ]; then
    git config user.name 'roombre-uptime'; git config user.email 'uptime@roombre.app'
    git add state && git commit -qm "състояние $NOW" && git push -q || true
fi
