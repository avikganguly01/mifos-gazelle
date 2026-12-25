#!/usr/bin/env bash
export PGPASSWORD=postgrespw PGHOST=localhost PGUSER=postgres
psql -qc 'create database fineract_tenants' ; psql -qc 'create database fineract_default'
docker run -d --name fineract --network host \
  -e FINERACT_HIKARI_DRIVER_SOURCE_CLASS_NAME=org.postgresql.Driver -e FINERACT_HIKARI_JDBC_URL=jdbc:postgresql://localhost:5432/fineract_tenants \
  -e FINERACT_HIKARI_USERNAME=postgres -e FINERACT_HIKARI_PASSWORD=postgrespw -e FINERACT_HIKARI_TEST_QUERY='SELECT 1' -e FINERACT_HIKARI_AUTO_COMMIT=true \
  -e FINERACT_DEFAULT_TENANTDB_HOSTNAME=localhost -e FINERACT_DEFAULT_TENANTDB_PORT=5432 -e FINERACT_DEFAULT_TENANTDB_UID=postgres \
  -e FINERACT_DEFAULT_TENANTDB_PWD=postgrespw -e FINERACT_DEFAULT_TENANTDB_IDENTIFIER=default -e FINERACT_DEFAULT_TENANTDB_NAME=fineract_default \
  -e FINERACT_DEFAULT_TENANTDB_CONN_PARAMS= -e FINERACT_DEFAULT_TENANTDB_TIMEZONE=UTC -e FINERACT_DEFAULT_TENANTDB_MASTER_PASSWORD=fineract \
  -e FINERACT_SERVER_SSL_ENABLED=false -e FINERACT_SERVER_PORT=8080 -e FINERACT_SECURITY_BASICAUTH_ENABLED=true -e FINERACT_NODE_ID=1 \
  -e JAVA_TOOL_OPTIONS=-Xmx2g "${IMAGE:-openmf/fineract:1.14.0}" >/dev/null
api=http://localhost:8080/fineract-provider/api/v1
call() { # method path [body] [key]
  curl -s --max-time 120 -D /tmp/head -o /tmp/body -w '%{http_code}' -X "$1" -u mifos:password -H 'Fineract-Platform-TenantId: default' \
    -H 'Content-Type: application/json' ${4:+-H "Idempotency-Key: $4"} ${3:+-d "$3"} "$api$2" > /tmp/code; }
show() { echo "$1: $(cat /tmp/code) stored=$(grep -i '^x-served-from-cache' /tmp/head | tr -d '\r' | cut -d' ' -f2) $(jq -c '{state, transferCode, code: (.errors[0].userMessageGlobalisationCode // .userMessageGlobalisationCode)} | del(..|nulls)' /tmp/body 2>/dev/null)"; }
for i in $(seq 90); do call GET /paymenttypes; [ "$(cat /tmp/code)" = 200 ] && break; sleep 5; done
echo "ready after $((i * 5)) s: $(cat /tmp/code)"; [ "$(cat /tmp/code)" = 200 ] || { docker logs fineract 2>&1 | tail -40; exit 1; }
echo "payment types: $(jq -c '[.[] | {name, isCashPayment}]' /tmp/body)"
D='"locale":"en","dateFormat":"yyyy-MM-dd"'; today=$(date -u +%F)
call POST /paymenttypes "{\"name\":\"Payment Hub\",\"description\":\"x\",\"isCashPayment\":false,\"position\":9}"; echo "payment type: $(cat /tmp/code) $(cut -c1-200 /tmp/body)"
call PUT /currencies '{"currencies":["USD"]}'
call POST /savingsproducts "{\"name\":\"s\",\"shortName\":\"s\",\"currencyCode\":\"USD\",\"digitsAfterDecimal\":2,\"inMultiplesOf\":0,\"nominalAnnualInterestRate\":0,\"interestCompoundingPeriodType\":1,\"interestPostingPeriodType\":4,\"interestCalculationType\":1,\"interestCalculationDaysInYearType\":365,\"accountingRule\":1,\"locale\":\"en\"}"; echo "product: $(cat /tmp/code) $(cut -c1-1200 /tmp/body)"; product=$(jq .resourceId /tmp/body)
for n in 1 2; do
  call POST /clients "{\"officeId\":1,\"legalFormId\":1,\"firstname\":\"a\",\"lastname\":\"b\",\"active\":true,\"activationDate\":\"2025-01-01\",\"submittedOnDate\":\"2025-01-01\",$D}"; echo "client: $(cat /tmp/code) $(cut -c1-300 /tmp/body)"; client=$(jq .clientId /tmp/body)
  call POST /savingsaccounts "{\"clientId\":$client,\"productId\":$product,\"submittedOnDate\":\"2025-01-01\",\"externalId\":\"acc-$n\",$D}"; echo "account: $(cat /tmp/code) $(cut -c1-300 /tmp/body)"; id[$n]=$(jq .savingsId /tmp/body)
  call POST "/savingsaccounts/${id[$n]}?command=approve" "{\"approvedOnDate\":\"2025-01-01\",$D}"
  call POST "/savingsaccounts/${id[$n]}?command=activate" "{\"activatedOnDate\":\"2025-01-01\",$D}"
  call POST "/savingsaccounts/${id[$n]}/transactions?command=deposit" "{\"transactionDate\":\"2025-01-02\",\"transactionAmount\":100,\"paymentTypeId\":1,$D}"; echo "100 paid in: $(cat /tmp/code)"
done
t() { echo "{\"transactionCode\":\"tx-$2\",\"transferCode\":\"$2\",\"accountId\":\"$1\",\"amount\":{\"amount\":$4,\"currency\":\"USD\"},\"transactionRole\":\"$3\"}"; }
T=/interoperation/transfers?action
search() { call GET "/savingsaccounts/${id[$1]}/transactions/search?types=$2&offset=0&limit=500"; echo "   search in account $1, type $2: $(jq -c '[.content[] | {r: .paymentDetailData.receiptNumber, routing: .paymentDetailData.routingCode, amount, reversed}]' /tmp/body)"; }
echo; echo "== a hold of 80 of 100, sent twice under one key"
call POST "$T=PREPARE" "$(t acc-1 c1 PAYER 80)" c1-PAYER; show first; call POST "$T=PREPARE" "$(t acc-1 c1 PAYER 80)" c1-PAYER; show "same key"
call POST "$T=PREPARE" "$(t acc-1 c1 PAYER 80)" other; show "another key"
call POST "$T=PREPARE" "$(t acc-1 c2 PAYER 80)" c2-PAYER; show "another payment, too little left"; call POST "$T=PREPARE" "$(t acc-1 c2 PAYER 80)" c2-PAYER; show "the same again"
echo "== booking with the key of the hold, twice; search"
call POST "$T=CREATE" "$(t acc-1 c1 PAYER 80)" c1-PAYER; show first; call POST "$T=CREATE" "$(t acc-1 c1 PAYER 80)" c1-PAYER; show "same key"; call POST "$T=CREATE" "$(t acc-1 c1 PAYER 80)" c1-PAYER#2; show "next key"
search 1 2
echo "== the payee's credit with the same transfer code, twice; search"
call POST "$T=CREATE" "$(t acc-2 c1 PAYEE 80)" c1-PAYEE; show first; call POST "$T=CREATE" "$(t acc-2 c1 PAYEE 80)" c1-PAYEE; show "same key"; call POST "$T=CREATE" "$(t acc-2 c1 PAYEE 80)" c1-PAYEE#2; show "next key"
search 2 1
echo "== a release"
call POST "$T=RELEASE" "$(t acc-1 c1 PAYEE 80)" c1-PAYEE; show "after the booking (no such hold)"
call POST "$T=PREPARE" "$(t acc-1 c3 PAYER 10)" c3-PAYER; show "new hold"; call POST "$T=RELEASE" "$(t acc-1 c3 PAYEE 10)" c3-PAYEE; show release; call POST "$T=RELEASE" "$(t acc-1 c3 PAYEE 10)" c3-PAYEE; show "same key"; call POST "$T=RELEASE" "$(t acc-1 c3 PAYEE 10)" c3-PAYEE#2; show "next key"
echo "== undo and the search"
call GET "/savingsaccounts/${id[2]}/transactions/search?types=1&offset=0&limit=500"; last=$(jq '[.content[] | select(.paymentDetailData.receiptNumber == "c1")][0].id' /tmp/body)
call POST "/savingsaccounts/${id[2]}/transactions/$last?command=undo" "{\"transactionDate\":\"$today\",\"transactionAmount\":80,$D}"; show undo; search 2 1
echo "== balances"; for n in 1 2; do call GET "/savingsaccounts/external-id/acc-$n"; jq -c '.summary | {accountBalance, availableBalance}' /tmp/body; done
echo "== two equal requests at once under one key"
for i in 1 2 3; do curl -s -o /tmp/p$i -D /tmp/h$i -w "%{http_code} " -X POST -u mifos:password -H 'Fineract-Platform-TenantId: default' -H 'Content-Type: application/json' -H 'Idempotency-Key: c5-PAYEE' -d "$(t acc-2 c5 PAYEE 1)" "$api$T=CREATE" & done; wait; echo; search 2 1
echo "== 60,000 deposits: 100 pages of 500"
psql -q fineract_default <<'S'
create table t as select * from m_savings_account_transaction where transaction_type_enum = 1 order by id limit 1; alter table t drop column id;
do $$ declare c text; begin
  select string_agg(quote_ident(column_name), ',') into c from information_schema.columns where table_name = 't' and column_name not in ('external_id', 'ref_no');
  execute format('insert into m_savings_account_transaction (%s) select %s from t, generate_series(1, 60000)', c, c); end $$;
analyze m_savings_account_transaction;
S
n=0; s=$(date +%s.%N); for p in $(seq 0 99); do call GET "/savingsaccounts/${id[1]}/transactions/search?types=1&offset=$p&limit=500"; n=$((n + $(jq '.content | length' /tmp/body))); done; e=$(date +%s.%N)
echo "account 1: $n entries on 100 pages, $(echo "$e - $s" | bc) s; last page $(wc -c < /tmp/body) bytes, total $(jq .total /tmp/body)"
