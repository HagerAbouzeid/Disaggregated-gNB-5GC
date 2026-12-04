#!/usr/bin/env bash
# bootstrap.sh - recreates everything that lives only in the cluster. Safe to run repeatedly.
set -euo pipefail
NS=open5gs
KEYDIR=${KEYDIR:-$HOME/hnet}   # private keys stay here, never in git

echo "== 1/4 UDM home-network keys"
mkdir -p "$KEYDIR"
for i in 1 3 5; do [ -f "$KEYDIR/curve25519-$i.key" ] || openssl genpkey -algorithm X25519 -out "$KEYDIR/curve25519-$i.key"; done
for i in 2 4 6; do [ -f "$KEYDIR/secp256r1-$i.key" ]  || openssl ecparam -name prime256v1 -genkey -noout -out "$KEYDIR/secp256r1-$i.key"; done
kubectl -n $NS create secret generic open5gs-udm-hnet --from-file="$KEYDIR" --dry-run=client -o yaml | kubectl apply -f -

echo "== 2/4 UE SIM secret (ue-auth)"
if kubectl -n $NS get secret ue-auth >/dev/null 2>&1; then
  K=$(kubectl -n $NS get secret ue-auth -o jsonpath='{.data.k}' | base64 -d)
  OPC=$(kubectl -n $NS get secret ue-auth -o jsonpath='{.data.opc}' | base64 -d)
else
  K=$(openssl rand -hex 16); OPC=$(openssl rand -hex 16)
  kubectl -n $NS create secret generic ue-auth --from-literal=k="$K" --from-literal=opc="$OPC"
fi

echo "== 3/4 Subscribers in MongoDB"
kubectl -n $NS rollout status deploy/mongo --timeout=180s
{ echo "const K='$K', OPC='$OPC';"; cat <<'JS'
[ {imsi:"999700000000002", sst:1, dnn:"internet", qi:9},
  {imsi:"999700000000003", sst:2, dnn:"urllc",    qi:7},
  {imsi:"999700000000004", sst:3, dnn:"mmtc",     qi:9} ].forEach(s => db.subscribers.updateOne({imsi:s.imsi}, {$set:{
  imsi:s.imsi, security:{k:K, opc:OPC, amf:"8000", sqn:NumberLong(0)},
  ambr:{downlink:{value:1,unit:3}, uplink:{value:1,unit:3}},
  slice:[{sst:s.sst, default_indicator:true, session:[{name:s.dnn, type:1,
    qos:{index:s.qi, arp:{priority_level:8, pre_emption_capability:1, pre_emption_vulnerability:1}},
    ambr:{downlink:{value:1,unit:3}, uplink:{value:1,unit:3}}}]}],
  access_restriction_data:32, subscriber_status:0, network_access_mode:0, subscribed_rau_tau_timer:12 }}, {upsert:true}));
print("subscribers: " + db.subscribers.countDocuments());
JS
} | kubectl -n $NS exec -i deploy/mongo -- mongosh --quiet open5gs

echo "== 4/4 Restart UDM so it picks up the keys"
kubectl -n $NS rollout restart deploy/open5gs-udm
kubectl -n $NS get pods
