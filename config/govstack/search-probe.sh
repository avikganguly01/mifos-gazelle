#!/usr/bin/env bash
# Asks the real Fineract the two questions of FineractClient.hasEntry and compares them with the whole history. Prints counts and field names only.
ns=$(kubectl get svc -A --no-headers | awk '$2 == "fineract-server" {print $1; exit}')
ip=$(kubectl -n "$ns" get svc fineract-server -o jsonpath='{.spec.clusterIP}'); port=$(kubectl -n "$ns" get svc fineract-server -o jsonpath='{.spec.ports[0].port}')
api=http://$ip:$port/fineract-provider/api/v1
ask() { curl -sk --max-time 60 -u mifos:password -H "Fineract-Platform-TenantId: $1" "$api$2"; }
for tenant in greenbank bluebank redbank; do
  ask $tenant "/savingsaccounts?limit=300" | jq -r '.pageItems[]? | select(.externalId != null) | "\(.id) \(.externalId)"' | head -300 > /tmp/accounts
  echo "== $tenant: $(wc -l < /tmp/accounts) accounts with an external ID"
  shown=0
  while read -r id ext; do
    for type in 1 2; do
      all=$(ask $tenant "/savingsaccounts/external-id/$ext?associations=transactions" |
        jq -c "[.transactions[]? | select(.transactionType.id == $type and (.reversed | not)) | .paymentDetailData.receiptNumber // \"\"] | sort")
      n=$(jq length <<< "$all"); [[ ${n:-0} -lt 3 ]] && continue
      size=2; page=0; found='[]'
      while :; do
        answer=$(ask $tenant "/savingsaccounts/$id/transactions/search?types=$type&offset=$page&limit=$size")
        [[ $page == 0 ]] && fields=$(jq -c 'keys' <<< "$answer") && entry=$(jq -c '.content[0] | {t: .transactionType.id, r: .reversed, receipt: (.paymentDetailData.receiptNumber != null)}' <<< "$answer")
        found=$(jq -c --argjson f "$found" '$f + [.content[] | select(.reversed | not) | .paymentDetailData.receiptNumber // ""]' <<< "$answer")
        [[ $(jq '.content | length' <<< "$answer") -lt $size || $page -gt 200 ]] && break
        page=$((page + 1))
      done
      [[ $(jq -c sort <<< "$found") == "$all" ]] && same=SAME || same=DIFFERENT
      echo "$tenant account $id type $type: history $n, $((page + 1)) pages of $size: $(jq length <<< "$found") entries, $(jq '[.[] | select(. != "")] | length' <<< "$found") with a receipt number: $same; fields $fields, first $entry"
      shown=$((shown + 1))
    done
    [[ $shown -ge 6 ]] && break
  done < /tmp/accounts
done
empty=$(ask greenbank "/savingsaccounts/$(ask greenbank '/savingsaccounts?limit=1' | jq '.pageItems[0].id')/transactions/search?types=17&offset=0&limit=500"); echo "no entries: $(jq -c . <<< "$empty" | cut -c1-300)"
echo "unknown account: $(curl -sk -o /dev/null -w '%{http_code}' -u mifos:password -H 'Fineract-Platform-TenantId: greenbank' "$api/savingsaccounts/99999999/transactions/search?types=1&offset=0&limit=500")"
echo "past the end: $(ask greenbank "/savingsaccounts/$(ask greenbank '/savingsaccounts?limit=1' | jq '.pageItems[0].id')/transactions/search?types=1&offset=50&limit=500" | jq -c '.content | length')"
