#!/usr/bin/env bash
# Local, AWS-free end-to-end test of the application logic:
#   - throwaway PostgreSQL cluster (two databases: bankdb for EKS services, branchbank for the monolith)
#   - db_bootstrap in local mode, twice (idempotency)
#   - 5 microservices on 127.0.0.1:18080-18084, canary in METRICS_DRY_RUN mode
#   - monolith + its healthcheck script (dry-run)
#   - the three drills replayed locally
# Requires: python3 with requirements.txt installed, PostgreSQL server binaries (initdb, pg_ctl), curl, jq.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export PGOPTIONS="-c client_min_messages=warning"
WORK="$(mktemp -d /tmp/kestrel-local.XXXX)"
PGPORT_LOCAL=55432
PIDS=()
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  PASS $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
step(){ echo; echo "==> $*"; }

PGBIN="$(dirname "$(command -v pg_ctl 2>/dev/null || ls -d /usr/lib/postgresql/*/bin/pg_ctl 2>/dev/null | sort -V | tail -1)")"
[ -x "$PGBIN/pg_ctl" ] || { echo "PostgreSQL server binaries not found"; exit 1; }
AS=(); if [ "$(id -u)" = 0 ]; then id postgres >/dev/null 2>&1 || useradd -r postgres; chown -R postgres "$WORK"; AS=(runuser -u postgres --); fi

cleanup() {
  for p in "${PIDS[@]:-}"; do kill "$p" 2>/dev/null || true; done
  "${AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/pg" -m fast stop >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

step "Start throwaway PostgreSQL on :$PGPORT_LOCAL"
"${AS[@]}" "$PGBIN/initdb" -D "$WORK/pg" -U bankadmin --auth=trust -E UTF8 --locale=C >/dev/null
"${AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/pg" -o "-p $PGPORT_LOCAL -k $WORK -c listen_addresses=127.0.0.1" -l "$WORK/pg.log" -w start >/dev/null
PSQL=(psql -h 127.0.0.1 -p "$PGPORT_LOCAL" -U bankadmin -v ON_ERROR_STOP=1 -q)
"${PSQL[@]}" -d postgres -c "CREATE DATABASE bankdb" -c "CREATE ROLE branchapp LOGIN PASSWORD 'branch'" -c "CREATE DATABASE branchbank OWNER branchapp"
ok "postgres up"

export DB_HOST=127.0.0.1 DB_PORT=$PGPORT_LOCAL DB_NAME=bankdb DB_AUTH_MODE=password DB_SSLMODE=disable DB_PASSWORD=local-dev-only
step "DB bootstrap (local mode) — run twice to prove idempotency"
cd "$ROOT/apps/microservices"
for i in 1 2; do
  BOOTSTRAP_MODE=local MASTER_USER=bankadmin MASTER_PASSWORD=x LOCAL_ROLE_PASSWORD=local-dev-only python3 -m jobs.db_bootstrap | tail -1
done
counts=$("${PSQL[@]}" -d bankdb -tAc "select (select count(*) from customers.account_holders)||' '||(select count(*) from catalog.card_products)||' '||(select count(*) from orders.card_orders)||' '||(select count(*) from inventory.card_stock)")
[ "$counts" = "500 12 5000 12" ] && ok "dummy data stable after 2 runs: customers products orders stock = $counts" || bad "counts=$counts"
canary_row=$("${PSQL[@]}" -d bankdb -tAc "select customer_id||' '||sku from orders.card_orders where order_id='ORD-1001'")
[ "$canary_row" = "CUST-001 CARD-PLAT-RWD" ] && ok "ORD-1001 unchanged (canary order)" || bad "ORD-1001 changed: $canary_row"
denied=$(psql "postgresql://svc_catalog:local-dev-only@127.0.0.1:$PGPORT_LOCAL/bankdb" -tAc "select count(*) from customers.account_holders" 2>&1 || true)
[[ "$denied" == *"permission denied"* ]] && ok "schema isolation: svc_catalog cannot read customers schema" || bad "svc_catalog read customers: $denied"

step "Start the five services"
declare -A SVC_PORT=([gateway]=18080 [orders]=18081 [customers]=18082 [catalog]=18083 [inventory]=18084)
declare -A USER_=([gateway]=none [orders]=svc_orders [customers]=svc_customers [catalog]=svc_catalog [inventory]=svc_inventory)
export ORDERS_URL=http://127.0.0.1:18081 CUSTOMERS_URL=http://127.0.0.1:18082 CATALOG_URL=http://127.0.0.1:18083 INVENTORY_URL=http://127.0.0.1:18084
start_svc() {
  local s=$1; shift
  env "$@" APP_SERVICE="$s" PORT="${SVC_PORT[$s]}" DB_USER="${USER_[$s]}" python3 -m bankapp.server >>"$WORK/$s.log" 2>&1 &
  PIDS+=($!); eval "PID_$s=$!"
}
for s in customers catalog inventory orders gateway; do start_svc "$s"; done
for s in "${!SVC_PORT[@]}"; do
  for _ in $(seq 1 50); do curl -sf "127.0.0.1:${SVC_PORT[$s]}/healthz" >/dev/null && break; sleep 0.2; done
  curl -sf "127.0.0.1:${SVC_PORT[$s]}/healthz" >/dev/null && ok "$s /healthz" || bad "$s not healthy"
done

step "Checkout + request-ID propagation"
RID=local-$(date +%s)
code=$(curl -s -o "$WORK/co.json" -w '%{http_code}' -H "X-Request-ID: $RID" "127.0.0.1:18080/checkout?order_id=ORD-1001")
[ "$code" = 200 ] && ok "GET /checkout 200" || bad "GET /checkout $code"
jq -c '{checkout_status, total: .pricing.total_due, timings_ms}' "$WORK/co.json"
for s in gateway orders customers catalog inventory; do
  grep -q "\"request_id\": \"$RID\"" "$WORK/$s.log" && ok "request_id in $s log" || bad "request_id missing in $s log"
done
code=$(curl -s -o /dev/null -w '%{http_code}' "127.0.0.1:18080/checkout?order_id=ORD-1004")
[ "$code" = 200 ] && [ "$(curl -s '127.0.0.1:18080/checkout?order_id=ORD-1004' | jq -r .checkout_status)" = WAITLISTED ] && ok "out-of-stock order -> WAITLISTED" || bad "ORD-1004 handling"
html=$(curl -s 127.0.0.1:18080/); [[ "$html" == *"Kestrel Bank"* ]] && ok "gateway serves the web app at /" || bad "web app not served"
ol=$(curl -s "127.0.0.1:18080/api/orders?limit=8")
echo "$ol" | jq -e '.total == 5000 and (.orders|length) == 8 and .orders[0].order_id == "ORD-1001"' >/dev/null && ok "/api/orders lists dummy orders (total 5000, ORD-1001 first)" || bad "api/orders: $(echo "$ol" | head -c 200)"
code=$(curl -s -o "$WORK/r.json" -w '%{http_code}' "127.0.0.1:18080/checkout?order_id=ORD-4321")
[ "$code" = 200 ] && ok "checkout of a dummy order ORD-4321 -> $(jq -r .checkout_status "$WORK/r.json")" || bad "dummy checkout $code"
[ "$(curl -s -o /dev/null -w '%{http_code}' "127.0.0.1:18080/checkout?order_id=ORD-999999")" = 404 ] && ok "unknown order -> 404" || bad "unknown order not 404"

step "Card issuance (write transactions)"
post() { curl -s -o "$WORK/p.json" -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d "{\"order_id\":\"$1\"}" 127.0.0.1:18080/checkout; }
before=$("${PSQL[@]}" -d bankdb -tAc "select reserved_units from inventory.card_stock where sku='CARD-SIG-TRV'")
[ "$(post ORD-1002)" = 201 ] && ok "issue ORD-1002 -> 201, payment $(jq -r .payment.payment_id "$WORK/p.json"), total $(jq -r .payment.total_due "$WORK/p.json")" || bad "issue ORD-1002: $(cat "$WORK/p.json")"
after=$("${PSQL[@]}" -d bankdb -tAc "select reserved_units from inventory.card_stock where sku='CARD-SIG-TRV'")
[ $((after - before)) = 1 ] && ok "stock reserved: CARD-SIG-TRV reserved_units $before -> $after" || bad "reservation $before -> $after"
[ "$("${PSQL[@]}" -d bankdb -tAc "select status from orders.card_orders where order_id='ORD-1002'")" = ISSUED ] && ok "ORD-1002 status ISSUED" || bad "status not ISSUED"
[ "$(post ORD-1002)" = 409 ] && [ "$(jq -r .error "$WORK/p.json")" = already_issued ] && ok "second issue -> 409 already_issued" || bad "double issue: $(cat "$WORK/p.json")"
[ "$(post ORD-1001)" = 403 ] && ok "canary order ORD-1001 protected -> 403" || bad "ORD-1001 not protected"
[ "$(post ORD-1004)" = 409 ] && [ "$(jq -r .error "$WORK/p.json")" = out_of_stock ] && ok "out of stock (Metal Elite) -> 409, order untouched" || bad "out of stock: $(cat "$WORK/p.json")"
kyc_order=$("${PSQL[@]}" -d bankdb -tAc "select o.order_id from orders.card_orders o join customers.account_holders c using (customer_id) where c.kyc_status <> 'VERIFIED' limit 1")
[ "$(post "$kyc_order")" = 422 ] && ok "KYC not verified ($kyc_order) -> 422" || bad "kyc: $(cat "$WORK/p.json")"
[ "$(curl -s 127.0.0.1:18080/checkout?order_id=ORD-1002 | jq -r .checkout_status)" = ISSUED ] && ok "GET /checkout shows ISSUED" || bad "GET after issue"
pl=$(curl -s "127.0.0.1:18080/api/payments?limit=5"); echo "$pl" | jq -e '.payment_count == 1 and .payments[0].order_id == "ORD-1002"' >/dev/null && ok "/api/payments lists the payment" || bad "payments: $pl"
( cd "$ROOT/apps/microservices" && BOOTSTRAP_MODE=local MASTER_USER=bankadmin MASTER_PASSWORD=x LOCAL_ROLE_PASSWORD=local-dev-only python3 -m jobs.db_bootstrap >/dev/null )
[ "$("${PSQL[@]}" -d bankdb -tAc "select status from orders.card_orders where order_id='ORD-1002'")|$("${PSQL[@]}" -d bankdb -tAc "select reserved_units from inventory.card_stock where sku='CARD-SIG-TRV'")" = "ISSUED|$after" ] && ok "re-running bootstrap keeps issued orders and reservations" || bad "bootstrap rerun reset data"
denied=$(psql "postgresql://svc_catalog:local-dev-only@127.0.0.1:$PGPORT_LOCAL/bankdb" -tAc "update catalog.card_products set annual_fee = 0" 2>&1 || true)
[[ "$denied" == *"permission denied"* ]] && ok "catalog stays read-only (UPDATE denied)" || bad "catalog writable: $denied"

step "On-call practice: RDS fault scenarios (jobs.chaos) against local PostgreSQL"
CH=(env BOOTSTRAP_MODE=local MASTER_USER=bankadmin MASTER_PASSWORD=x python3 -m jobs.chaos)
co() { curl -s -o /dev/null -m 6 -w '%{http_code}' "127.0.0.1:18080/checkout?order_id=ORD-4321"; }
waiting() { "${PSQL[@]}" -d bankdb -tAc "select count(*) from pg_stat_activity where application_name='$1' and ${2:-true}"; }
term() { "${PSQL[@]}" -d bankdb -tAc "select count(pg_terminate_backend(pid)) from pg_stat_activity where application_name='$1'" >/dev/null; }
"${CH[@]}" sql "select count(*) as orders from orders.card_orders" | grep -q 5000 && ok "rds-sql: master-user SQL prints rows" || bad "chaos sql"
"${CH[@]}" revoke-stock >/dev/null; c=$(co)
[ "$c" != 200 ] && ok "eks-checkout-availability fault: privileges revoked -> checkout $c" || bad "checkout still 200 after revoke"
grep -q "permission denied" "$WORK/inventory.log" && ok "inventory log shows 'permission denied' (the clue in the runbook)" || bad "no permission denied in inventory log"
BOOTSTRAP_MODE=local MASTER_USER=bankadmin MASTER_PASSWORD=x LOCAL_ROLE_PASSWORD=local-dev-only python3 -m jobs.db_bootstrap >/dev/null
[ "$(co)" = 200 ] && ok "runbook fix: re-run db-bootstrap -> checkout 200" || bad "bootstrap did not restore grants"
CHAOS_MINUTES=1 "${CH[@]}" lock-payments >"$WORK/lock.log" 2>&1 & LP=$!; sleep 4
[ "$(waiting statement-export "wait_event_type='Lock'")" -ge 4 ] && ok "rds-db-load fault: statement-export sessions queued behind a lock" || bad "no lock waiters"
"${PSQL[@]}" -d bankdb -tAc "select string_agg(distinct application_name, ',') from pg_stat_activity where pid in (select unnest(pg_blocking_pids(pid)) from pg_stat_activity)" | grep -q schema-migration \
  && ok "pg_blocking_pids() names the blocker: schema-migration" || bad "blocker not found"
term schema-migration; sleep 3
[ "$(waiting statement-export "wait_event_type='Lock'")" = 0 ] && ok "runbook fix: terminate the blocker -> queue drains" || bad "still waiting"
kill $LP 2>/dev/null || true; wait $LP 2>/dev/null || true; term statement-export
CHAOS_MINUTES=1 "${CH[@]}" lock-stock >/dev/null 2>&1 & LS=$!; sleep 3
c=$(co); [ "$c" != 200 ] && ok "rds-impacting-eks-checkout fault: card_stock locked -> checkout $c" || bad "checkout not affected by lock"
term schema-migration; sleep 2; [ "$(co)" = 200 ] && ok "terminate blocker -> checkout 200" || bad "checkout not back"
kill $LS 2>/dev/null || true; wait $LS 2>/dev/null || true; term stock-report
CHAOS_MINUTES=0.5 "${CH[@]}" cpu 2 >/dev/null 2>&1 & CP=$!; sleep 3
[ "$(waiting month-end-report "state='active'")" = 2 ] && ok "rds-cpu fault: 2 month-end-report queries running" || bad "cpu sessions"
kill $CP 2>/dev/null || true; wait $CP 2>/dev/null || true; sleep 1
[ "$(waiting month-end-report "state='active'")" = 2 ] && ok "killing the client does NOT stop the query (why the runbook uses pg_terminate_backend)" || bad "query stopped with client"
term month-end-report; sleep 1; [ "$(waiting month-end-report)" = 0 ] && ok "pg_terminate_backend stops it" || bad "still running"
CHAOS_MINUTES=0.1 "${CH[@]}" connections 20 >/dev/null 2>&1 & CN=$!; sleep 3
[ "$(waiting statement-mailer)" = 20 ] && ok "rds-connections fault: 20 idle statement-mailer connections" || bad "connections $(waiting statement-mailer)"
wait $CN 2>/dev/null || true
CHAOS_MINUTES=0.05 "${CH[@]}" fill 0.02 >/dev/null && [ "$("${PSQL[@]}" -d bankdb -tAc "select pg_total_relation_size('chaos.archive_2019') > 15000000")" = t ] \
  && ok "rds-storage fault: incompressible archive rows written" || bad "fill"
CHAOS_MINUTES=0.05 "${CH[@]}" write-load 2 >/dev/null && [ "$("${PSQL[@]}" -d bankdb -tAc "select count(*) > 0 from chaos.bulk_import")" = t ] && ok "rds-write-lat fault: bulk import writes" || bad "write-load"
CHAOS_MINUTES=0.05 "${CH[@]}" read-load 0.01 2 >/dev/null && ok "rds-read-lat fault: table built, random reads ran" || bad "read-load"
CHAOS_MINUTES=0.05 "${CH[@]}" memory 1 64MB >/dev/null && ok "rds-memory fault: big in-memory sorts ran" || bad "memory"
"${PSQL[@]}" -d bankdb -c "DROP SCHEMA chaos CASCADE" >/dev/null && ok "clean-up: chaos schema dropped" || bad "drop chaos"

step "Canary (dry-run metrics)"
CHECKOUT_URL="http://127.0.0.1:18080/checkout?order_id=ORD-1001" METRICS_DRY_RUN=1 python3 -m jobs.checkout_canary > "$WORK/canary.out" && ok "canary PASS" || bad "canary failed"
grep -q '"result": "PASS"' "$WORK/canary.out" && grep -q '"MetricName": "Latency"' "$WORK/canary.out" && ok "canary emits Availability=1 + Latency" || bad "canary output"

step "Drill 1 (local): inventory down"
kill "$PID_inventory"; sleep 0.5
code=$(curl -s -o "$WORK/d1.json" -w '%{http_code}' "127.0.0.1:18080/checkout")
[ "$code" = 503 ] && [ "$(jq -r .dependency "$WORK/d1.json")" = inventory ] && ok "checkout 503 dependency=inventory" || bad "drill1 got $code $(cat "$WORK/d1.json")"
CHECKOUT_URL="http://127.0.0.1:18080/checkout" METRICS_DRY_RUN=1 python3 -m jobs.checkout_canary > "$WORK/canary1.out" && bad "canary should fail" || ok "canary FAIL -> Availability=0"
grep -q '"Value": 0' "$WORK/canary1.out" && ! grep -q Latency "$WORK/canary1.out" && ok "no Latency datapoint on failure" || bad "canary failure metrics"

step "Drill 2 (local): 2.5 s SQL delay"
start_svc inventory INVENTORY_SQL_DELAY_SECONDS=2.5
for _ in $(seq 1 50); do curl -sf 127.0.0.1:18084/healthz >/dev/null && break; sleep 0.2; done
read -r code t < <(curl -s -o "$WORK/d2.json" -w '%{http_code} %{time_total}\n' "127.0.0.1:18080/checkout")
ms=$(python3 -c "print(int(float('$t')*1000))")
[ "$code" = 200 ] && [ "$ms" -ge 2500 ] && ok "checkout 200 in ${ms} ms (latency alarm would fire > 2000)" || bad "drill2 $code ${ms}ms"
jq -c .timings_ms "$WORK/d2.json"
kill "$PID_inventory"; sleep 0.3; start_svc inventory

step "Monolith (EC2 app) against local PostgreSQL"
PGPASSWORD=branch psql -h 127.0.0.1 -p "$PGPORT_LOCAL" -U branchapp -d branchbank -v ON_ERROR_STOP=1 -q -f "$ROOT/apps/monolith/seed.sql"
PGPASSWORD=branch psql -h 127.0.0.1 -p "$PGPORT_LOCAL" -U branchapp -d branchbank -v ON_ERROR_STOP=1 -q -f "$ROOT/apps/monolith/seed.sql" && ok "monolith seed idempotent"
PGHOST=127.0.0.1 PGPORT=$PGPORT_LOCAL PGUSER=branchapp PGPASSWORD=branch PORT=18090 APP_LOG_FILE="$WORK/monolith.log" ATM_TRAFFIC=off \
  python3 "$ROOT/apps/monolith/branch_monolith.py" >/dev/null 2>&1 & PIDS+=($!)
for _ in $(seq 1 50); do curl -sf 127.0.0.1:18090/healthz >/dev/null && break; sleep 0.2; done
[ "$(curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:18090/stock)" = 200 ] && ok "monolith /stock 200" || bad "monolith /stock"
curl -s 127.0.0.1:18090/stock | jq -c '{branch: .branch.name, cash_total_inr, cassettes: (.atm_cassettes|length), cards: (.card_stock|length)}'
st=$(curl -s 127.0.0.1:18090/stock); [ "$(echo "$st" | jq '[.atm_cassettes[].atm_id]|unique|length')" = 20 ] && [ "$(echo "$st" | jq '.card_stock|length')" = 8 ] && ok "monolith: 20 ATMs, 8 card types" || bad "monolith stock counts"
sm=$(curl -s 127.0.0.1:18090/api/summary); echo "$sm" | jq -e '.account_count == 240 and (.accounts|length) == 12 and (.transactions|length) == 10' >/dev/null && ok "monolith: 240 accounts, top 12 + 10 recent transactions" || bad "summary: $(echo "$sm" | head -c 200)"
txc=$(PGPASSWORD=branch psql -h 127.0.0.1 -p "$PGPORT_LOCAL" -U branchapp -d branchbank -tAc "select count(*) from branch.transactions"); [ "$txc" = 2500 ] && ok "monolith: 2500 teller transactions" || bad "transactions=$txc"
cat > "$WORK/hc.env" <<EOF
PORT=18090
PGHOST=127.0.0.1
PGPORT=$PGPORT_LOCAL
PGDATABASE=branchbank
METRICS_DRY_RUN=1
PG_ADMIN_USER=bankadmin
HC_STATE_DIR=$WORK/hcstate
EOF
hc() { ( set -a; . "$WORK/hc.env"; set +a; PATH="$PGBIN:$PATH" bash "$ROOT/apps/monolith/branch-healthcheck.sh" ); }
out=$(hc | tail -1); echo "  $out"
[[ "$out" == *'"stock_ok":1'* && "$out" == *'"pg_ready":1'* ]] && ok "healthcheck script: stock_ok=1 pg_ready=1" || bad "healthcheck $out"
echo "$out" | jq -e '.postgres.connections >= 0 and .postgres.cache_hit_pct > 0 and .postgres.db_size_bytes > 0' >/dev/null \
  && ok "healthcheck publishes self-managed PostgreSQL internals" || bad "no postgres internals in $out"
dbs=$(curl -s 127.0.0.1:18090/api/dbstats)
echo "$dbs" | jq -e '.status=="ok" and .max_connections > 0 and (.connections_used_pct|type=="number")' >/dev/null && ok "monolith /api/dbstats 200" || bad "dbstats $dbs"

step "Teller transactions (monolith writes)"
tpost() { curl -s -o "$WORK/t.json" -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d "$1" 127.0.0.1:18090/api/transactions; }
[ "$(tpost '{"account_no":"SB-1042-000118","txn_type":"CASH_DEPOSIT","amount_inr":"5000"}')" = 201 ] && ok "deposit 5000 -> 201, balance $(jq -r .balance_inr "$WORK/t.json"), txn $(jq -r .txn_id "$WORK/t.json")" || bad "deposit: $(cat "$WORK/t.json")"
[ "$(jq -r .balance_inr "$WORK/t.json")" = "189250.75" ] && ok "balance 184250.75 + 5000 = 189250.75" || bad "balance wrong"
[ "$(tpost '{"account_no":"SB-1042-000118","txn_type":"CASH_WITHDRAWAL","amount_inr":"250.75"}')" = 201 ] && [ "$(jq -r .balance_inr "$WORK/t.json")" = "189000.00" ] && ok "withdrawal 250.75 -> 189000.00" || bad "withdrawal: $(cat "$WORK/t.json")"
[ "$(tpost '{"account_no":"SB-1042-000406","txn_type":"CASH_WITHDRAWAL","amount_inr":"1"}')" = 422 ] && ok "KYC_REVIEW account -> 422 account_not_active" || bad "inactive: $(cat "$WORK/t.json")"
[ "$(tpost '{"account_no":"SB-1042-000118","txn_type":"CASH_WITHDRAWAL","amount_inr":"999999"}')" = 422 ] && [ "$(jq -r .error "$WORK/t.json")" = insufficient_funds ] && ok "overdraft -> 422 insufficient_funds" || bad "overdraft: $(cat "$WORK/t.json")"
[ "$(tpost '{"account_no":"SB-1042-000118","txn_type":"CASH_DEPOSIT","amount_inr":"-5"}')" = 400 ] && ok "negative amount -> 400" || bad "negative amount"
[ "$(tpost '{"account_no":"XX-0","txn_type":"CASH_DEPOSIT","amount_inr":"5"}')" = 404 ] && ok "unknown account -> 404" || bad "unknown account"
[ "$(curl -s 127.0.0.1:18090/api/summary | jq -r '.transactions[0].txn_id')" -ge 100001 ] && ok "new transactions listed first (txn_id >= 100001)" || bad "txn list"
PGPASSWORD=branch psql -h 127.0.0.1 -p "$PGPORT_LOCAL" -U branchapp -d branchbank -v ON_ERROR_STOP=1 -q -f "$ROOT/apps/monolith/seed.sql"
[ "$(PGPASSWORD=branch psql -h 127.0.0.1 -p "$PGPORT_LOCAL" -U branchapp -d branchbank -tAc "select balance_inr from branch.accounts where account_no='SB-1042-000118'")" = "189000.00" ] && ok "re-running seed keeps the new balance" || bad "seed rerun reset balance"

step "ATM cash: withdrawals, alerts, refills, simulated customers"
q() { PGPASSWORD=branch psql -h 127.0.0.1 -p "$PGPORT_LOCAL" -U branchapp -d branchbank -tAc "$1"; }
apost() { curl -s -o "$WORK/a.json" -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d "$2" "127.0.0.1:${3:-18090}$1"; }
at=$(curl -s 127.0.0.1:18090/api/atms)
echo "$at" | jq -e '(.atms|length) == 20 and .settings.traffic_enabled == true and .settings.per_minute == 60 and .settings.auto_refill == false' >/dev/null \
  && ok "/api/atms: 20 ATMs, traffic on at 60/min, manual refill" || bad "atms: $(echo "$at" | head -c 300)"
[ "$(echo "$at" | jq -r '.atms[]|select(.atm_id=="ATM-AW-02").status')" = LOW ] && ok "ATM-AW-02 starts LOW (100s cassette at 12%)" || bad "AW-02 not LOW"
[ "$(apost /api/atm/withdraw '{"atm_id":"ATM-AW-01","amount_inr":5000,"account_no":"SB-1042-000118"}')" = 201 ] \
  && jq -e '.result=="DISPENSED" and .notes=={"500":10} and .balance_inr=="184000.00"' "$WORK/a.json" >/dev/null \
  && ok "withdraw 5000 at ATM-AW-01 -> 10 x 500 notes, balance 184000.00, txn $(jq -r .txn_id "$WORK/a.json")" || bad "withdraw: $(cat "$WORK/a.json")"
[ "$(q "select notes_loaded from branch.atm_cassettes where atm_id='ATM-AW-01' and denomination=500")" = 1840 ] && ok "ATM-AW-01 500s cassette 1850 -> 1840" || bad "cassette not debited"
[ "$(apost /api/atm/withdraw '{"atm_id":"ATM-AW-01","amount_inr":150}')" = 400 ] && ok "amount not a multiple of 100 -> 400" || bad "150 accepted"
[ "$(apost /api/atm/withdraw '{"atm_id":"ATM-XX","amount_inr":1000}')" = 404 ] && ok "unknown ATM -> 404" || bad "unknown atm"
[ "$(apost /api/atm/withdraw '{"atm_id":"ATM-AW-01","amount_inr":1000,"account_no":"SB-1042-000406"}')" = 422 ] && [ "$(jq -r .reason "$WORK/a.json")" = account_not_active ] \
  && ok "KYC_REVIEW account at ATM -> 422 declined (account_not_active)" || bad "kyc: $(cat "$WORK/a.json")"
q "update branch.atm_cassettes set notes_loaded = 0 where atm_id = 'ATM-AW-03'" >/dev/null
[ "$(curl -s 127.0.0.1:18090/api/atms | jq -r '.atms[]|select(.atm_id=="ATM-AW-03").status')" = EMPTY ] && ok "drained ATM-AW-03 shows EMPTY" || bad "AW-03 not EMPTY"
[ "$(apost /api/atm/withdraw '{"atm_id":"ATM-AW-03","amount_inr":2000}')" = 422 ] && [ "$(jq -r .reason "$WORK/a.json")" = cannot_dispense ] \
  && ok "empty ATM declines -> 422 cannot_dispense" || bad "empty: $(cat "$WORK/a.json")"
out=$(hc | tail -1)
echo "$out" | jq -e '.atm.atms_out_of_cash >= 1 and .atm.atms_low >= 2 and .atm.declines_1m >= 2 and .atm.withdrawals_1m >= 1 and .atm.min_cassette_fill_pct == 0' >/dev/null \
  && ok "healthcheck publishes ATM metrics: $(echo "$out" | jq -c .atm)" || bad "atm metrics: $out"
[ "$(apost /api/atm/refill '{"atm_id":"ATM-AW-03"}')" = 201 ] && [ "$(jq -r '.refilled[0].cash_loaded_inr' "$WORK/a.json")" = 2000000 ] \
  && ok "refill ATM-AW-03 -> loaded 20,00,000 INR" || bad "refill: $(cat "$WORK/a.json")"
[ "$(apost /api/atm/refill '{"all_low":true}')" = 201 ] && jq -e '[.refilled[].atm_id] | index("ATM-AW-02") != null' "$WORK/a.json" >/dev/null \
  && ok "refill all low -> $(jq -c '[.refilled[].atm_id]' "$WORK/a.json")" || bad "refill all: $(cat "$WORK/a.json")"
curl -s 127.0.0.1:18090/api/atms | jq -e '.counts.LOW == 0 and .counts.EMPTY == 0 and .last_hour.refills >= 2' >/dev/null && ok "after refills: no LOW or EMPTY ATMs" || bad "still low after refill"
out=$(hc | tail -1); echo "$out" | jq -e '.atm.atms_out_of_cash == 0 and .atm.atms_low == 0 and .atm.refills_1m >= 2' >/dev/null && ok "healthcheck: alarms would clear (0 low, 0 empty)" || bad "after refill: $out"
[ "$(apost /api/atm/settings '{"per_minute":700}')" = 400 ] && ok "settings: per_minute 700 -> 400" || bad "700 accepted"
[ "$(apost /api/atm/settings '{"per_minute":600,"traffic_enabled":true}')" = 200 ] && ok "settings: rush 600/min" || bad "settings: $(cat "$WORK/a.json")"
PGPASSWORD=branch psql -h 127.0.0.1 -p "$PGPORT_LOCAL" -U branchapp -d branchbank -v ON_ERROR_STOP=1 -q -f "$ROOT/apps/monolith/seed.sql"
[ "$(q "select notes_loaded from branch.atm_cassettes where atm_id='ATM-AW-01' and denomination=500")" = 1840 ] && [ "$(q "select value from branch.settings where key='atm_traffic_per_minute'")" = 600 ] \
  && ok "re-running seed keeps cash levels and settings" || bad "seed reset ATM state"
# simulated customers: a second process with the background thread on
before=$(q "select count(*) from branch.atm_events where source='simulated'")
q "update branch.atm_cassettes set notes_loaded = 0 where atm_id = 'ATM-AW-05'" >/dev/null
q "update branch.settings set value='true' where key='atm_auto_refill'" >/dev/null
PGHOST=127.0.0.1 PGPORT=$PGPORT_LOCAL PGUSER=branchapp PGPASSWORD=branch PORT=18091 APP_LOG_FILE="$WORK/monolith-traffic.log" \
  python3 "$ROOT/apps/monolith/branch_monolith.py" >/dev/null 2>&1 & TPID=$!; PIDS+=("$TPID")
sleep 6
after=$(q "select count(*) from branch.atm_events where source='simulated'")
[ $((after - before)) -ge 20 ] && ok "simulated customers: $((after - before)) ATM withdrawals in 6 s at 600/min" || bad "simulated only $((after - before))"
[ "$(q "select count(*) from branch.atm_events where atm_id='ATM-AW-05' and event_type='REFILL' and source='cash-van'")" -ge 1 ] && ok "cash van auto-refilled empty ATM-AW-05" || bad "no cash-van refill"
grep -q '"message": "atm withdrawal"' "$WORK/monolith-traffic.log" && ok "withdrawals logged as structured JSON" || bad "no atm logs"
[ "$(apost /api/atm/settings '{"traffic_enabled":false}' 18091)" = 200 ] && sleep 1 && c1=$(q "select count(*) from branch.atm_events where source='simulated'") && sleep 2 \
  && [ "$c1" = "$(q "select count(*) from branch.atm_events where source='simulated'")" ] && ok "pausing traffic from the API stops withdrawals" || bad "traffic did not pause"
[ "$(q "select count(*) from branch.accounts where balance_inr < 0")" = 0 ] && ok "no account went negative" || bad "negative balances"
[ "$(q "select count(*) from branch.atm_cassettes where notes_loaded < 0")" = 0 ] && ok "no cassette went negative" || bad "negative cassettes"
kill "$TPID" 2>/dev/null || true

step "On-call practice: EC2 PostgreSQL fault scenarios (chaos_ec2.py)"
CE=(env PGHOST=127.0.0.1 PGPORT="$PGPORT_LOCAL" PGUSER=branchapp PGPASSWORD=branch python3 "$ROOT/apps/monolith/chaos_ec2.py")
bq() { "${PSQL[@]}" -d branchbank -tAc "$1"; }
bq "REVOKE ALL ON ALL TABLES IN SCHEMA branch FROM branchapp"
[ "$(curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:18090/stock)" = 503 ] && ok "ec2-stock-availability fault: privileges revoked -> /stock 503" || bad "stock not 503 after revoke"
bq "GRANT ALL ON ALL TABLES IN SCHEMA branch TO branchapp"
[ "$(curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:18090/stock)" = 200 ] && ok "runbook fix: GRANT back -> /stock 200" || bad "stock not back"
CHAOS_MINUTES=0.15 "${CE[@]}" connections >/dev/null 2>&1 & EC=$!; sleep 4
n=$(bq "select count(*) from pg_stat_activity where application_name='batch-sync'"); [ "$n" -ge 30 ] && ok "ec2-pg-connections fault: $n batch-sync connections (and climbing)" || bad "batch-sync=$n"
out=$(hc | tail -1); echo "$out" | jq -e '.postgres.connections_used_pct > 80' >/dev/null && ok "healthcheck: connections_used_pct $(echo "$out" | jq .postgres.connections_used_pct) > 80" || bad "conn pct $out"
kill $EC 2>/dev/null || true; wait $EC 2>/dev/null || true
d0=$(bq "select deadlocks from pg_stat_database where datname='branchbank'")
CHAOS_MINUTES=0.2 "${CE[@]}" deadlocks >/dev/null 2>&1 || true
d1=$(bq "select deadlocks from pg_stat_database where datname='branchbank'")
[ "$d1" -gt "$d0" ] && ok "ec2-pg-deadlocks fault: $((d1 - d0)) deadlocks detected" || bad "no deadlocks"
hc >/dev/null
CHAOS_MINUTES=0.4 CHAOS_CACHE_TABLE_MB=200 "${CE[@]}" cache >/dev/null 2>&1 & CC=$!
for _ in $(seq 1 60); do grep -q . <(bq "select 1 from pg_stat_activity where application_name='analytics-export' and query like 'SELECT count%'") && break; sleep 1; done
hc >/dev/null; sleep 6; out=$(hc | tail -1)
echo "$out" | jq -e '.postgres.cache_hit_pct < 90' >/dev/null && ok "ec2-pg-cache-hit fault: hit ratio over the last interval $(echo "$out" | jq .postgres.cache_hit_pct)% < 90" || bad "cache $out"
kill $CC 2>/dev/null || true; wait $CC 2>/dev/null || true; bq "select pg_terminate_backend(pid) from pg_stat_activity where application_name='analytics-export'" >/dev/null
bq "DROP TABLE IF EXISTS branch.analytics_events"; hc >/dev/null; sleep 2; out=$(hc | tail -1)
echo "$out" | jq -e '.postgres.cache_hit_pct >= 90' >/dev/null && ok "after the fix the per-minute ratio recovers ($(echo "$out" | jq .postgres.cache_hit_pct)%)" || bad "cache not back $out"

step "Drill 3 (local): stop PostgreSQL"
"${AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/pg" -m fast stop >/dev/null
[ "$(curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:18090/healthz)" = 200 ] && ok "monolith /healthz still 200" || bad "healthz"
[ "$(curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:18090/stock)" = 503 ] && ok "monolith /stock 503" || bad "stock not 503"
[ "$(curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:18090/api/dbstats)" = 503 ] && ok "monolith /api/dbstats 503" || bad "dbstats not 503"
out=$(hc | tail -1); echo "  $out"
[[ "$out" == *'"stock_ok":0'* && "$out" == *'"pg_ready":0'* && "$out" == *'"postgres":{}'* ]] && ok "healthcheck script: stock_ok=0 pg_ready=0, DB internals skipped" || bad "healthcheck $out"
grep -q '"status": 503' "$WORK/monolith.log" && ok "503 logged as structured JSON" || bad "no 503 in monolith log"
"${AS[@]}" "$PGBIN/pg_ctl" -D "$WORK/pg" -o "-p $PGPORT_LOCAL -k $WORK -c listen_addresses=127.0.0.1" -l "$WORK/pg.log" -w start >/dev/null
[ "$(curl -s -o /dev/null -w '%{http_code}' 127.0.0.1:18090/stock)" = 200 ] && ok "recovery: /stock 200 after restart" || bad "no recovery"

echo; echo "Local E2E: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
