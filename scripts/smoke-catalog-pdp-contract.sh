#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

C=zetruv-pg-catalog-pdp
DB=zetruv_catalog_pdp_test
PORT=56441
API=18189
PID=""
cleanup(){ [[ -n "$PID" ]] && kill "$PID" >/dev/null 2>&1 || true; docker rm -fv "$C" >/dev/null 2>&1 || true; }
trap cleanup EXIT

dotnet build src/Zetruv.Api/Zetruv.Api.csproj --configuration Release --nologo
docker rm -fv "$C" >/dev/null 2>&1 || true
docker run -d --name "$C" -e POSTGRES_USER=zetruv -e POSTGRES_PASSWORD=zetruvtest -e POSTGRES_DB="$DB" -p 127.0.0.1:$PORT:5432 postgres:17-alpine >/dev/null
until docker exec "$C" pg_isready -U zetruv -d "$DB" >/dev/null 2>&1; do sleep 1; done

export ConnectionStrings__Postgres="Host=127.0.0.1;Port=$PORT;Database=$DB;Username=zetruv;Password=zetruvtest"
export Jwt__Key='0123456789abcdef0123456789abcdef'
export CmsAdmin__Email='catalog-smoke@zetruv.local'
export CmsAdmin__Password='CatalogSmoke123!'
export Payments__Provider=mock
export Payments__Mock__WebhookSecret=smoke-secret
export GameAccountValidation__Provider=mock
export ManualLogin__EncryptionKey
ManualLogin__EncryptionKey=$(printf '%s' '0123456789abcdef0123456789abcdef' | openssl base64 -A)
export ManualLogin__ProviderAuthorizationConfirmed=true
export ManualLogin__OperatorsReady=true
export ManualLogin__AuthorizedProductIds__0='a2000000-0000-0000-0000-000000000001'
export Shipping__Provider=mock
export ASPNETCORE_ENVIRONMENT=Staging

dotnet run --project src/Zetruv.Api/Zetruv.Api.csproj --configuration Release --no-build --urls="http://127.0.0.1:$API" >/tmp/zetruv-catalog-pdp.log 2>&1 & PID=$!
for _ in $(seq 1 40); do curl -fsS "http://127.0.0.1:$API/health" >/dev/null 2>&1 && break; sleep 1; done
curl -fsS "http://127.0.0.1:$API/health" >/dev/null

docker exec -i "$C" psql -v ON_ERROR_STOP=1 -U zetruv -d "$DB" <<'SQL'
INSERT INTO games ("Id","Name","Slug","Publisher","IsActive","IsPopular","SortOrder","CreatedAt","UpdatedAt") VALUES
('a1000000-0000-0000-0000-000000000001','Genshin Impact','genshin-impact','HoYoverse',TRUE,TRUE,0,NOW(),NOW()),
('a1000000-0000-0000-0000-000000000002','Mobile Legends','mobile-legends','Moonton',TRUE,TRUE,1,NOW(),NOW()),
('a1000000-0000-0000-0000-000000000003','Hidden Game','hidden-game','Hidden Studio',FALSE,FALSE,2,NOW(),NOW());

INSERT INTO products ("Id","CategoryId","GameId","Name","Slug","Kind","FulfillmentMethod","RequiresGameAccountValidation","IsActive","IsFeatured","SortOrder","CreatedAt","UpdatedAt") VALUES
('a2000000-0000-0000-0000-000000000001',(SELECT "Id" FROM catalog_categories WHERE "Key"='top_up_login'),'a1000000-0000-0000-0000-000000000001','Genshin Impact','genshin-impact','TopUpLogin','MANUAL_LOGIN',FALSE,TRUE,TRUE,0,NOW(),NOW()),
('a2000000-0000-0000-0000-000000000002',(SELECT "Id" FROM catalog_categories WHERE "Key"='top_up_games'),'a1000000-0000-0000-0000-000000000002','Mobile Legends','mobile-legends','TopUpGame','AUTO_ID',TRUE,TRUE,TRUE,1,NOW(),NOW()),
('a2000000-0000-0000-0000-000000000003',(SELECT "Id" FROM catalog_categories WHERE "Key"='top_up_login'),'a1000000-0000-0000-0000-000000000003','Hidden Product','hidden-product','TopUpLogin','MANUAL_LOGIN',FALSE,TRUE,FALSE,2,NOW(),NOW()),
('a2000000-0000-0000-0000-000000000004',(SELECT "Id" FROM catalog_categories WHERE "Key"='top_up_login'),'a1000000-0000-0000-0000-000000000001','Unconfigured Product','unconfigured-product','TopUpLogin','MANUAL_LOGIN',FALSE,TRUE,FALSE,3,NOW(),NOW());

INSERT INTO product_variants ("Id","ProductId","Name","Sku","Price","StockQuantity","IsActive","SortOrder","CreatedAt","UpdatedAt") VALUES
('a3000000-0000-0000-0000-000000000001','a2000000-0000-0000-0000-000000000001','60 Genesis Crystals','GEN-60',16500,10,TRUE,0,NOW(),NOW()),
('a3000000-0000-0000-0000-000000000002','a2000000-0000-0000-0000-000000000001','300+30 Genesis Crystals','GEN-330',81000,0,TRUE,1,NOW(),NOW()),
('a3000000-0000-0000-0000-000000000003','a2000000-0000-0000-0000-000000000002','86 Diamonds','ML-86',25000,20,TRUE,0,NOW(),NOW()),
('a3000000-0000-0000-0000-000000000004','a2000000-0000-0000-0000-000000000003','Hidden Pack','HIDDEN-1',10000,10,TRUE,0,NOW(),NOW()),
('a3000000-0000-0000-0000-000000000005','a2000000-0000-0000-0000-000000000004','Disabled Pack','DISABLED-1',10000,10,FALSE,0,NOW(),NOW());

INSERT INTO product_input_fields ("Id","ProductId","Key","Label","Scope","Type","IsRequired","IsSensitive","MaxLength","SortOrder","CreatedAt","UpdatedAt") VALUES
('a6000000-0000-0000-0000-000000000001','a2000000-0000-0000-0000-000000000001','email','Email / Username','LoginCredential','Text',TRUE,FALSE,200,0,NOW(),NOW()),
('a6000000-0000-0000-0000-000000000002','a2000000-0000-0000-0000-000000000001','password','Password','LoginCredential','Password',TRUE,TRUE,1000,1,NOW(),NOW()),
('a6000000-0000-0000-0000-000000000003','a2000000-0000-0000-0000-000000000002','userid','User ID','AccountValidation','Text',TRUE,FALSE,200,0,NOW(),NOW()),
('a6000000-0000-0000-0000-000000000004','a2000000-0000-0000-0000-000000000002','zoneid','Zona','AccountValidation','Text',TRUE,FALSE,200,1,NOW(),NOW());

INSERT INTO promotions ("Id","Name","Slug","IsFlashSale","IsActive","StartsAt","EndsAt","CreatedAt","UpdatedAt") VALUES
('a4000000-0000-0000-0000-000000000001','Genesis Flash Sale','genesis-flash-sale',TRUE,TRUE,NOW()-INTERVAL '1 hour',NOW()+INTERVAL '2 hours',NOW(),NOW());
INSERT INTO promotion_items ("Id","PromotionId","ProductVariantId","SalePrice","SortOrder") VALUES
('a5000000-0000-0000-0000-000000000001','a4000000-0000-0000-0000-000000000001','a3000000-0000-0000-0000-000000000001',15000,0);
SQL

json_assert(){ python3 - "$@"; }

echo '=== LIST CONTRACT ==='
LIST=$(curl -fsS "http://127.0.0.1:$API/api/v1/catalog/products?kind=TopUpLogin&q=HoYoverse&pageSize=50")
python3 - "$LIST" <<'PY'
import json,sys
x=json.loads(sys.argv[1]); assert x['totalItems']==1 and len(x['items'])==1
p=x['items'][0]
assert p['slug']=='genshin-impact'
assert p['gameSlug']=='genshin-impact' and p['publisher']=='HoYoverse'
assert p['minPrice']==15000 and p['maxPrice']==81000
assert p['regularMinPrice']==16500 and p['regularMaxPrice']==81000
assert p['activeVariantCount']==2 and p['isAvailable'] is True and p['isOnSale'] is True
PY

ALL=$(curl -fsS "http://127.0.0.1:$API/api/v1/catalog/products?pageSize=50")
python3 - "$ALL" <<'PY'
import json,sys
slugs={x['slug'] for x in json.loads(sys.argv[1])['items']}
assert 'genshin-impact' in slugs and 'mobile-legends' in slugs
assert 'hidden-product' not in slugs and 'unconfigured-product' not in slugs
PY

echo '=== PDP CONTRACT ==='
DETAIL=$(curl -fsS "http://127.0.0.1:$API/api/v1/catalog/products/genshin-impact")
python3 - "$DETAIL" <<'PY'
import json,sys
p=json.loads(sys.argv[1]); assert p['isAvailable'] is True and p['isOnSale'] is True
assert p['fulfillmentMethod']=='MANUAL_LOGIN' and p['game']['publisher']=='HoYoverse'
assert [f['key'] for f in p['inputFields']]==['email','password']
assert p['inputFields'][1]['type']=='Password' and p['inputFields'][1]['isSensitive'] is True
assert len(p['variants'])==2
v={x['sku']:x for x in p['variants']}
assert v['GEN-60']['price']==16500 and v['GEN-60']['effectivePrice']==15000
assert v['GEN-60']['isOnSale'] is True and v['GEN-60']['isAvailable'] is True
assert v['GEN-60']['promotionName']=='Genesis Flash Sale' and v['GEN-60']['promotionEndsAt']
assert v['GEN-330']['effectivePrice']==81000 and v['GEN-330']['isAvailable'] is False
PY
[[ "$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:$API/api/v1/catalog/products/hidden-product")" == 404 ]]
[[ "$(curl -sS -o /dev/null -w '%{http_code}' "http://127.0.0.1:$API/api/v1/catalog/products/unconfigured-product")" == 404 ]]

echo '=== CHECKOUT PRICE PARITY ==='
CHECKOUT_BODY='{"customerEmail":"catalog@zetruv.local","customerPhone":"+6281234567890","items":[{"productVariantId":"a3000000-0000-0000-0000-000000000001","quantity":1,"loginCredentials":{"email":"player@example.com","password":"demo-password"}}]}'
ORDER=$(curl -fsS -X POST "http://127.0.0.1:$API/api/v1/checkout/orders" -H 'Content-Type: application/json' -d "$CHECKOUT_BODY")
python3 - "$ORDER" <<'PY'
import json,sys
x=json.loads(sys.argv[1]); assert x['items'][0]['unitPrice']==15000
assert x['subtotal']==16500 and x['discountAmount']==1500 and x['grandTotal']==15000
PY

echo '=== FIGMA PRICE CHANGE ==='
CHANGED=$(CHECKOUT_BODY="$CHECKOUT_BODY" python3 -c 'import os,json; x=json.loads(os.environ["CHECKOUT_BODY"]); x["items"][0]["expectedUnitPrice"]=16500; print(json.dumps(x))')
CODE=$(curl -sS -o /tmp/zetruv-price-change.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/checkout/orders" -H 'Content-Type: application/json' -d "$CHANGED")
[[ "$CODE" == 409 ]] || { echo "FAIL: price changed must return 409, got $CODE"; exit 1; }
python3 -c 'import json; x=json.load(open("/tmp/zetruv-price-change.json")); assert x["code"]=="PRICE_CHANGED" and x["priceChanges"][0]["currentUnitPrice"]==15000'
STALE_ACK=$(CHANGED="$CHANGED" python3 -c 'import os,json; x=json.loads(os.environ["CHANGED"]); x["items"][0]["acknowledgePriceChange"]=True; print(json.dumps(x))')
CODE=$(curl -sS -o /tmp/zetruv-price-stale-ack.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/checkout/orders" -H 'Content-Type: application/json' -d "$STALE_ACK")
[[ "$CODE" == 409 ]] || { echo "FAIL: stale acknowledged quote returned $CODE (wanted 409)"; exit 1; }
python3 -c 'import json; x=json.load(open("/tmp/zetruv-price-stale-ack.json")); assert x["code"]=="PRICE_CHANGED" and x["priceChanges"][0]["currentUnitPrice"]==15000'
MISSING_PRICE_ACK=$(CHECKOUT_BODY="$CHECKOUT_BODY" python3 -c 'import os,json; x=json.loads(os.environ["CHECKOUT_BODY"]); x["items"][0]["acknowledgePriceChange"]=True; print(json.dumps(x))')
CODE=$(curl -sS -o /tmp/zetruv-price-missing-ack.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/checkout/orders" -H 'Content-Type: application/json' -d "$MISSING_PRICE_ACK")
[[ "$CODE" == 400 ]] || { echo "FAIL: unquoted acknowledgment returned $CODE (wanted 400)"; exit 1; }
ACK=$(STALE_ACK="$STALE_ACK" python3 -c 'import os,json; x=json.loads(os.environ["STALE_ACK"]); x["items"][0]["expectedUnitPrice"]=15000; print(json.dumps(x))')
CODE=$(curl -sS -o /tmp/zetruv-price-ack.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/checkout/orders" -H 'Content-Type: application/json' -d "$ACK")
[[ "$CODE" == 201 ]] || { echo "FAIL: latest-price acknowledgment returned $CODE"; exit 1; }
python3 -c 'import json; x=json.load(open("/tmp/zetruv-price-ack.json")); assert x["items"][0]["unitPrice"]==15000'
echo 'PASS: stale/missing-price acknowledgments rejected, latest quoted price accepted'

echo '=== DYNAMIC GAME DISCOVERY ==='
docker exec -i "$C" psql -v ON_ERROR_STOP=1 -U zetruv -d "$DB" <<'SQL'
INSERT INTO products ("Id","CategoryId","GameId","Name","Slug","Kind","FulfillmentMethod","RequiresGameAccountValidation","IsActive","IsFeatured","SortOrder","CreatedAt","UpdatedAt") VALUES
('a2000000-0000-0000-0000-000000000010',(SELECT "Id" FROM catalog_categories WHERE "Key"='joki_game' OR "Kind"='Joki' LIMIT 1),'a1000000-0000-0000-0000-000000000001','QA Joki One','qa-joki-one','Joki','MANUAL',FALSE,TRUE,FALSE,0,NOW(),NOW()),
('a2000000-0000-0000-0000-000000000011',(SELECT "Id" FROM catalog_categories WHERE "Kind"='Joki' LIMIT 1),'a1000000-0000-0000-0000-000000000001','QA Joki Two','qa-joki-two','Joki','MANUAL',FALSE,TRUE,FALSE,1,NOW(),NOW()),
('a2000000-0000-0000-0000-000000000012',(SELECT "Id" FROM catalog_categories WHERE "Kind"='GameItem' LIMIT 1),'a1000000-0000-0000-0000-000000000001','QA Item','qa-item','GameItem','MANUAL',FALSE,TRUE,FALSE,2,NOW(),NOW());
INSERT INTO product_variants ("Id","ProductId","Name","Sku","Price","IsActive","SortOrder","CreatedAt","UpdatedAt") VALUES
('a3000000-0000-0000-0000-000000000010','a2000000-0000-0000-0000-000000000010','QA Joki','QA-JOKI1',10000,TRUE,0,NOW(),NOW()),
('a3000000-0000-0000-0000-000000000011','a2000000-0000-0000-0000-000000000011','QA Joki','QA-JOKI2',10000,TRUE,0,NOW(),NOW()),
('a3000000-0000-0000-0000-000000000012','a2000000-0000-0000-0000-000000000012','QA Item','QA-ITEM1',10000,TRUE,0,NOW(),NOW());
SQL
export DISCOVERY_API="http://127.0.0.1:$API/api/v1"
python3 - <<'PYTEST'
import json, os, urllib.request
base=os.environ['DISCOVERY_API']
def get(path):
    with urllib.request.urlopen(base+path) as r: return json.load(r)
p=get('/catalog/products/genshin-impact')
c={x['kind']:x for x in p['availableCategories']}
assert set(c)=={'TopUpLogin','Joki','GameItem'},c
assert c['Joki']['productCount']==2 and c['Joki']['productSlug'] is None
assert c['TopUpLogin']['productSlug']=='genshin-impact'
assert c['GameItem']['productSlug']=='qa-item'
h=get('/homepage')
assert [x['game']['slug'] for x in h['topUpGames']]==['mobile-legends'],h['topUpGames']
assert [x['game']['slug'] for x in h['topUpLoginGames']]==['genshin-impact']
assert [x['game']['slug'] for x in h['itemGames']]==['genshin-impact']
assert h['gameCounts']['itemGames']==1 and h['gameCounts']['topUpGames']==1 and h['gameCounts']['topUpLoginGames']==1
assert get('/catalog/games?kind=GameAccount')==[]
assert [x['slug'] for x in get('/catalog/games?kind=GameItem')]==['genshin-impact']
rows=get('/catalog/products?game=genshin-impact&kind=Joki&pageSize=1')
assert rows['totalItems']==2 and rows['totalPages']==2 and len(rows['items'])==1
assert rows['items'][0]['gameSlug']=='genshin-impact'
PYTEST
docker exec -i "$C" psql -v ON_ERROR_STOP=1 -U zetruv -d "$DB" <<'SQL'
UPDATE product_variants SET "IsActive"=false WHERE "Id"='a3000000-0000-0000-0000-000000000012';
SQL
python3 - <<'PYTEST'
import json,os,urllib.request
base=os.environ['DISCOVERY_API']
with urllib.request.urlopen(base+'/catalog/products/genshin-impact') as r: p=json.load(r)
assert 'GameItem' not in [x['kind'] for x in p['availableCategories']]
with urllib.request.urlopen(base+'/homepage') as r: h=json.load(r)
assert not h['itemGames'] and h['gameCounts']['itemGames']==0
with urllib.request.urlopen(base+'/catalog/games?kind=GameItem') as r: assert json.load(r)==[]
PYTEST
echo '=== HOMEPAGE COUNT AND ACCOUNT CATALOG PARITY ==='
docker exec -i "$C" psql -v ON_ERROR_STOP=1 -U zetruv -d "$DB" <<'SQL'
INSERT INTO games ("Id","Name","Slug","IsActive","IsPopular","SortOrder","CreatedAt","UpdatedAt")
SELECT gen_random_uuid(), 'QA Popular '||i, 'qa-popular-'||i, TRUE, TRUE, 100+i, NOW(), NOW() FROM generate_series(1,9) i;
INSERT INTO products ("Id","CategoryId","GameId","Name","Slug","Kind","FulfillmentMethod","RequiresGameAccountValidation","IsActive","IsFeatured","SortOrder","CreatedAt","UpdatedAt")
VALUES ('a2000000-0000-0000-0000-000000000013',(SELECT "Id" FROM catalog_categories WHERE "Kind"='GameAccount' LIMIT 1),'a1000000-0000-0000-0000-000000000001','QA Account','qa-account','GameAccount','MANUAL',FALSE,TRUE,FALSE,0,NOW(),NOW());
INSERT INTO product_variants ("Id","ProductId","Name","Sku","Price","StockQuantity","IsActive","SortOrder","CreatedAt","UpdatedAt")
VALUES ('a3000000-0000-0000-0000-000000000013','a2000000-0000-0000-0000-000000000013','QA Account','QA-ACCOUNT1',10000,1,TRUE,0,NOW(),NOW());
SQL
python3 - <<'PYTEST'
import json,os,urllib.request
base=os.environ['DISCOVERY_API']
def get(path):
    with urllib.request.urlopen(base+path) as r:return json.load(r)
h=get('/homepage')
assert h['gameCounts']['popularGames']==11 and len(h['popularGames'])==10,h['gameCounts']
assert [x['slug'] for x in get('/catalog/games?kind=GameAccount')]==['genshin-impact']
assert [x['slug'] for x in h['gameAccounts']]==['qa-account']
assert get('/catalog/products?kind=GameAccount')['totalItems']==1
PYTEST
docker exec -i "$C" psql -v ON_ERROR_STOP=1 -U zetruv -d "$DB" <<'SQL'
UPDATE products SET "IsActive"=false WHERE "Id"='a2000000-0000-0000-0000-000000000013';
SQL
python3 - <<'PYTEST'
import json,os,urllib.request
base=os.environ['DISCOVERY_API']
for path,key in [('/homepage','gameAccounts'),('/catalog/products?kind=GameAccount','items'),('/catalog/games?kind=GameAccount',None)]:
    with urllib.request.urlopen(base+path) as r:d=json.load(r)
    assert not (d[key] if key else d)
PYTEST
echo 'PASS: true count exceeds capped preview; account game list and homepage agree on publish/unpublish'
echo 'PASS: grouped homepage games, exact category routing, inactive exclusion and dynamic removal'
echo 'PASS: catalog search + public gating + promo-aware PDP + checkout price parity'
