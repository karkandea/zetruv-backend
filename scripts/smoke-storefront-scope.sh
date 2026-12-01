#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
C="zetruv-pg-storefront-$$"
PID=""
cleanup() {
  status=$?
  if [[ "$status" != 0 ]]; then echo "--- API ERROR LOG ---" >&2; tail -85 "$TMP/api.log" >&2 || true; fi
  [[ -n "$PID" ]] && kill "$PID" >/dev/null 2>&1 || true
  docker rm -fv "$C" >/dev/null 2>&1 || true
  rm -rf "$TMP"
}
trap cleanup EXIT
dotnet build src/Zetruv.Api/Zetruv.Api.csproj -c Release --nologo >/dev/null
docker run -d --name "$C" -e POSTGRES_USER=zetruv -e POSTGRES_PASSWORD=zetruvtest \
  -e POSTGRES_DB=zetruv_storefront_test -p 127.0.0.1::5432 postgres:17-alpine >/dev/null
until docker exec "$C" pg_isready -U zetruv -d zetruv_storefront_test >/dev/null 2>&1; do sleep 1; done
DB_PORT=$(docker port "$C" 5432/tcp | awk -F: 'NR==1 {print $NF}')
API_PORT=$(python3 -c 'import socket; s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()')
export ConnectionStrings__Postgres="Host=127.0.0.1;Port=$DB_PORT;Database=zetruv_storefront_test;Username=zetruv;Password=zetruvtest"
export Jwt__Key='0123456789abcdef0123456789abcdef'
export CmsAdmin__Email='storefront-admin@zetruv.test'
export CmsAdmin__Password='StorefrontAdmin123!'
export CustomerEmail__Provider=capture
export CustomerEmail__CaptureDirectory="$TMP/emails"
export CustomerAuth__FrontendBaseUrl=https://dev.zetruv.com
export Payments__Provider=mock
export Payments__Mock__WebhookSecret=smoke-secret
export Shipping__Provider=mock
export GameAccountValidation__Provider=mock
export ASPNETCORE_ENVIRONMENT=Development
export TEST_API="http://127.0.0.1:$API_PORT"
export TEST_CONTAINER="$C"
export TEST_MAIL="$TMP/emails"
dotnet run --project src/Zetruv.Api/Zetruv.Api.csproj --configuration Release \
  --no-build --urls="$TEST_API" > "$TMP/api.log" 2>&1 & PID=$!
ready=false
for _ in $(seq 1 50); do
 if curl -fsS "$TEST_API/health" >/dev/null 2>&1; then ready=true; break; fi
 if ! kill -0 "$PID" 2>/dev/null; then break; fi
 sleep 1
done
if [[ "$ready" != true ]]; then tail -65 "$TMP/api.log" >&2; exit 1; fi
python3 - <<'PY'
import glob, html, json, os, re, subprocess, urllib.error, urllib.parse, urllib.request, uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
BASE=os.environ['TEST_API']
MAIL=Path(os.environ['TEST_MAIL'])
C=os.environ['TEST_CONTAINER']
def api(method,path,payload=None,token=None,extra_headers=None):
    headers={'Content-Type':'application/json'}
    if token: headers['Authorization']='Bearer '+token
    if extra_headers: headers.update(extra_headers)
    req=urllib.request.Request(BASE+path,data=json.dumps(payload).encode() if payload is not None else None,headers=headers,method=method)
    try:
        with urllib.request.urlopen(req,timeout=15) as r:
            body=r.read()
            return r.status,(json.loads(body) if body else {})
    except urllib.error.HTTPError as exc:
        body=exc.read()
        return exc.code,(json.loads(body) if body else {})
def check(res,status):
    assert res[0]==status,(status,res)
    return res[1]
def sql(value):
    subprocess.run(['docker','exec',C,'psql','-v','ON_ERROR_STOP=1','-U','zetruv','-d','zetruv_storefront_test','-c',value],check=True,stdout=subprocess.DEVNULL)
def signup(email,name):
    before=set(MAIL.glob('*.json'))
    check(api('POST','/api/v1/auth/register',{'name':name,'email':email,'password':'Start1234'}),202)
    new=set(MAIL.glob('*.json'))-before
    assert len(new)==1
    msg=json.loads(next(iter(new)).read_text())
    token=urllib.parse.parse_qs(urllib.parse.urlsplit(html.unescape(re.search('href="([^"]+)"',msg['Html']).group(1))).query)['token'][0]
    return check(api('POST','/api/v1/auth/verify-email',{'token':token}),200)['accessToken']
admin=check(api('POST','/api/v1/cms/auth/login',{'email':'storefront-admin@zetruv.test','password':'StorefrontAdmin123!'}),200)['accessToken']
first=signup('first@zetruv.test','Alpha Storefront')
second=signup('second@zetruv.test','Beta Storefront')
check(api('GET','/api/v1/me/cart'),401)
check(api('GET','/api/v1/me/recent-purchases'),401)
check(api('GET','/api/v1/me/cart',token=admin),401)
assert check(api('GET','/api/v1/homepage'),200)['recentlyPurchased']==[]
# Hero: total capacity counts inactive records, and invalid URLs cannot be stored.
hero={'title':'Test','subtitle':'Test subtitle','imageUrl':'https://example.test/hero.png','mobileImageUrl':'https://example.test/hero-mobile.png','primaryCtaLabel':'Shop','primaryCtaUrl':'/search','secondaryCtaLabel':None,'secondaryCtaUrl':None,'isActive':False,'sortOrder':0,'startsAt':None,'endsAt':None}
check(api('POST','/api/v1/cms/homepage/heroes',hero),401)
check(api('POST','/api/v1/cms/homepage/heroes',{**hero,'primaryCtaUrl':'javascript:alert(1)'},admin),400)
for i in range(50):
    check(api('POST','/api/v1/cms/homepage/heroes',{**hero,'title':str(i),'sortOrder':i},admin),201)
assert check(api('POST','/api/v1/cms/homepage/heroes',hero,admin),409)['code']=='HERO_LIMIT_REACHED'
assert check(api('GET','/api/v1/homepage'),200)['heroes']==[]
# CMS catalog fixture: seeded category Joki, actual paid sales and verified reviews.
cats=check(api('GET','/api/v1/cms/catalog/categories',token=admin),200)
cat=next(x for x in cats if x['kind']=='Joki')
product_payload={
    'categoryId':cat['id'],'gameId':None,'name':'Storefront Joki',
    'slug':'storefront-joki','shortDescription':'Real test','description':'Test service',
    'thumbnailUrl':'https://example.test/item.png','kind':'Joki',
    'fulfillmentMethod':'MANUAL','requiresGameAccountValidation':False,
    'isActive':False,'isFeatured':True,'sortOrder':1}
product=check(api('POST','/api/v1/cms/catalog/products',product_payload,admin),201)
pid=product if isinstance(product,str) else product['id']
variant=check(api('POST',f'/api/v1/cms/catalog/products/{pid}/variants',{
    'name':'Service A','sku':'STOREFRONT-JOKI-A','groupName':'Ranked','price':100000,
    'compareAtPrice':None,'stockQuantity':12,'weightGrams':None,
    'isActive':True,'sortOrder':1},admin),201)
vid=variant if isinstance(variant,str) else variant['id']
check(api('PUT',f'/api/v1/cms/catalog/products/{pid}',{**product_payload,'isActive':True},admin),204)
detail=check(api('GET',f'/api/v1/cms/catalog/products/{pid}',token=admin),200)
assert detail['variants'][0]['groupName']=='Ranked'
public=check(api('GET','/api/v1/catalog/products/storefront-joki'),200)
assert public['variants'][0]['groupName']=='Ranked'
check(api('POST','/api/v1/checkout/orders',{'customerEmail':'guest@zetruv.test','items':[{'productVariantId':vid,'quantity':1}]}),400)
print('PASS: grouped SKU projects in CMS/public PDP and WhatsApp required for digital checkout')

check(api('PUT',f'/api/v1/me/cart/items/{vid}',{'productVariantId':vid,'quantity':2},first),200)
check(api('PUT',f'/api/v1/me/cart/items/{vid}',{'productVariantId':vid,'quantity':1},second),200)
assert len(check(api('GET','/api/v1/me/cart',token=first),200)['items'])==1
assert check(api('GET','/api/v1/me/cart',token=second),200)['items'][0]['quantity']==1
check(api('PUT',f'/api/v1/me/cart/items/{vid}',{'productVariantId':vid,'quantity':99},first),409)

# AUTO_ID cart lines are target-aware: the same SKU can coexist for different
# validated accounts without persisting raw login credentials.
topup_cat=next(x for x in cats if x['kind']=='TopUpGame')
target_game=check(api('POST','/api/v1/cms/catalog/games',{
    'name':'Cart Target Game','slug':'cart-target-game','publisher':'Test',
    'imageUrl':None,'isActive':True,'isPopular':False,'sortOrder':2},admin),201)
target_game_id=target_game if isinstance(target_game,str) else target_game['id']
target_payload={
    'categoryId':topup_cat['id'],'gameId':target_game_id,
    'name':'Cart Target Top Up','slug':'cart-target-top-up',
    'shortDescription':'Target-aware cart','description':'Target-aware cart',
    'thumbnailUrl':'https://example.test/target.png','kind':'TopUpGame',
    'fulfillmentMethod':'AUTO_ID','requiresGameAccountValidation':True,
    'isActive':False,'isFeatured':False,'sortOrder':2}
target_product=check(api('POST','/api/v1/cms/catalog/products',target_payload,admin),201)
target_pid=target_product if isinstance(target_product,str) else target_product['id']
for sort_order,(key,label) in enumerate([
    ('user_id','User ID'),('zone','Zone'),('nickname','Nickname')]):
    check(api('POST',f'/api/v1/cms/catalog/products/{target_pid}/input-fields',{
        'key':key,'label':label,'scope':'AccountValidation','type':'Text',
        'placeholder':None,'helpText':None,'isRequired':True,'isSensitive':False,
        'maxLength':80,'options':None,'sortOrder':sort_order},admin),201)
target_variant=check(api('POST',f'/api/v1/cms/catalog/products/{target_pid}/variants',{
    'name':'86 Diamonds','sku':'CART-TARGET-86','groupName':'Diamonds','price':20000,
    'compareAtPrice':None,'stockQuantity':20,'weightGrams':None,
    'isActive':True,'sortOrder':1},admin),201)
target_vid=target_variant if isinstance(target_variant,str) else target_variant['id']
check(api('PUT',f'/api/v1/cms/provider-mappings/games/{target_game_id}',{'providerCode':'mock','nicknameCheckEnabled':True,'isActive':True},admin),204)
check(api('PUT',f'/api/v1/cms/provider-mappings/variants/{target_vid}',{'providerSku':'CART-TARGET-86','isActive':True},admin),204)
check(api('PUT',f'/api/v1/cms/catalog/products/{target_pid}',{**target_payload,'isActive':True},admin),204)
def validate_target(user_id,zone,nickname):
    return check(api('POST','/api/v1/game-account/validate',{
        'productId':target_pid,
        'fields':{'user_id':user_id,'zone':zone,'nickname':nickname}}),200)
target_a=validate_target('10001','2001','AlphaTarget')
target_b=validate_target('10002','2002','BetaTarget')
check(api('PUT',f'/api/v1/me/cart/items/{target_vid}',{
    'productVariantId':target_vid,'quantity':1,
    'gameAccountValidationId':target_a['validationId']},first),200)
check(api('PUT',f'/api/v1/me/cart/items/{target_vid}',{
    'productVariantId':target_vid,'quantity':2,
    'gameAccountValidationId':target_b['validationId']},first),200)
target_lines=[x for x in check(api('GET','/api/v1/me/cart',token=first),200)['items']
    if x['productVariantId']==target_vid]
assert len(target_lines)==2,target_lines
assert {x['target']['accountDisplayName'] for x in target_lines}=={'AlphaTarget','BetaTarget'}
assert {x['target']['fields']['user_id'] for x in target_lines}=={'10001','10002'}
assert all(x['isAvailable'] for x in target_lines)
# Same variant + same validation updates that target line, not a sibling.
check(api('PUT',f'/api/v1/me/cart/items/{target_vid}',{
    'productVariantId':target_vid,'quantity':3,
    'gameAccountValidationId':target_a['validationId']},first),200)
target_lines=[x for x in check(api('GET','/api/v1/me/cart',token=first),200)['items']
    if x['productVariantId']==target_vid]
assert len(target_lines)==2
assert next(x for x in target_lines if x['target']['accountDisplayName']=='AlphaTarget')['quantity']==3
check(api('PUT',f'/api/v1/me/cart/items/{target_vid}',{
    'productVariantId':target_vid,'quantity':1},first),400)
check(api('PUT',f'/api/v1/me/cart/items/{vid}',{
    'productVariantId':vid,'quantity':1,
    'gameAccountValidationId':target_a['validationId']},first),400)
# Atomic authenticated cart: merging a guest cart is idempotent and
# same SKU + same *logical* account never doubles the quantity.
a_again=validate_target('10001','2001','AlphaTarget')
incoming={'items':[
    {'productVariantId':target_vid,'quantity':2,'gameAccountValidationId':a_again['validationId']},
    {'productVariantId':target_vid,'quantity':1,'gameAccountValidationId':target_b['validationId']}
]}
check(api('POST','/api/v1/me/cart/merge',incoming,first),200)
check(api('POST','/api/v1/me/cart/merge',incoming,first),200)
rows=[x for x in check(api('GET','/api/v1/me/cart',token=first),200)['items']
      if x['productVariantId']==target_vid]
assert len(rows)==2 and sorted(x['quantity'] for x in rows)==[2,3],rows
assert all(x['fulfillmentMethod']=='AUTO_ID' and x['regularPrice']==20000 for x in rows)
assert all(x['gameName']=='Cart Target Game' for x in rows)
assert not [x for x in check(api('GET','/api/v1/me/cart',token=second),200)['items']
            if x['productVariantId']==target_vid]
# Complete replacement is atomic and visible after a fresh GET / new device.
replacement={'revision':check(api('GET','/api/v1/me/cart',token=first),200)['revision'],
             'items':[{'productVariantId':target_vid,'quantity':1,
                       'gameAccountValidationId':target_a['validationId']},
                      {'productVariantId':target_vid,'quantity':2,
                       'gameAccountValidationId':target_b['validationId']}]}
check(api('PUT','/api/v1/me/cart',replacement,first),200)
rows=[x for x in check(api('GET','/api/v1/me/cart',token=first),200)['items']
      if x['productVariantId']==target_vid]
assert len(rows)==2 and sorted(x['quantity'] for x in rows)==[1,2]
check(api('PUT','/api/v1/me/cart',{'revision':check(api('GET','/api/v1/me/cart',token=first),200)['revision'],
    'items':[{'productVariantId':target_vid,'quantity':1}]},first),400)
check(api('PUT','/api/v1/me/cart',replacement,first),409) # stale revision must not overwrite other device
check(api('POST','/api/v1/me/cart/merge',{'items':[{'productVariantId':target_vid,
    'quantity':1,'gameAccountValidationId':str(uuid.uuid4())}]},first),409)
check(api('POST','/api/v1/me/cart/merge',incoming),401)
rows_after=[x for x in check(api('GET','/api/v1/me/cart',token=first),200)['items']
            if x['productVariantId']==target_vid]
assert len(rows_after)==2
print('PASS: atomic guest merge, dedup fingerprint, replacement, owner isolation and invalid target fail-closed')

# Checkout already supports same SKU with different validation IDs as distinct order lines.
target_order=check(api('POST','/api/v1/checkout/orders',{
    'customerPhone':'+6281234567890','items':[
        {'productVariantId':target_vid,'quantity':1,'gameAccountValidationId':target_a['validationId']},
        {'productVariantId':target_vid,'quantity':1,'gameAccountValidationId':target_b['validationId']}
    ]},first),201)
target_order_lines=subprocess.check_output([
    'docker','exec',C,'psql','-At','-U','zetruv','-d','zetruv_storefront_test','-c',
    'SELECT COUNT(*) FROM order_items WHERE "OrderId"=\''+target_order['id']+'\';'
]).decode().strip()
assert target_order_lines=='2'
cms_order=check(api('GET',f'/api/v1/cms/orders/{target_order["id"]}',token=admin),200)
target_items=[x for x in cms_order['items'] if x['productVariantId']==target_vid]
for scope,impact_id in [('products',target_pid),('variants',target_vid),('games',target_game_id)]:
    url=f'/api/v1/cms/catalog/{scope}/{impact_id}/deactivation-impact'
    check(api('GET',url),401)
    assert api('GET',url,token=first)[0] in (401,403)
    impact=check(api('GET',url,token=admin),200)
    assert impact['openOrderCount']==1 and impact['paidOpenOrderCount']==0,impact
    assert impact['activeVariantCount']==1,impact
    assert 'checkedAt' in impact and set(impact)=={'productCount','activeProductCount','activeVariantCount','openOrderCount','paidOpenOrderCount','checkedAt'},impact
check(api('GET','/api/v1/cms/catalog/products/00000000-0000-0000-0000-000000000001/deactivation-impact',token=admin),404)
print('PASS: protected catalog impact counts distinct open orders, no customer data')

assert len(target_items)==2,target_items
assert {x['accountTarget']['accountDisplayName'] for x in target_items}=={'AlphaTarget','BetaTarget'}
assert {x['accountTarget']['fields']['user_id'] for x in target_items}=={'10001','10002'}
assert {x['accountTarget']['fields']['zone'] for x in target_items}=={'2001','2002'}
# Consumed validations make old cart targets unavailable rather than silently reusing them.
target_lines=[x for x in check(api('GET','/api/v1/me/cart',token=first),200)['items']
    if x['productVariantId']==target_vid]
assert len(target_lines)==2 and not any(x['isAvailable'] for x in target_lines)
delete_id=target_lines[0]['id']
check(api('DELETE',f'/api/v1/me/cart/lines/{delete_id}',token=first),204)
assert len([x for x in check(api('GET','/api/v1/me/cart',token=first),200)['items']
    if x['productVariantId']==target_vid])==1
# Legacy variant delete intentionally removes all target lines for old clients.
check(api('DELETE',f'/api/v1/me/cart/items/{target_vid}',token=first),204)
assert not [x for x in check(api('GET','/api/v1/me/cart',token=first),200)['items']
    if x['productVariantId']==target_vid]
print('PASS: customer cart preserves same SKU across distinct validated account targets')

check(api('POST','/api/v1/checkout/orders',{'customerEmail':'second@zetruv.test','customerPhone':'+6281234567890','items':[{'productVariantId':vid,'quantity':1}]},first),400)
order=check(api('POST','/api/v1/checkout/orders',{'customerPhone':'+6281234567890','items':[{'productVariantId':vid,'quantity':1}]},first),201)
oid=order['id']
other=check(api('POST','/api/v1/checkout/orders',{'customerPhone':'+6281234567890','items':[{'productVariantId':vid,'quantity':1}]},second),201)
oid2=other['id']
guest=check(api('POST','/api/v1/checkout/orders',{'customerEmail':'guest@zetruv.test','customerPhone':'+6281234567890','items':[{'productVariantId':vid,'quantity':1}]}),201)
guest_same_email=check(api('POST','/api/v1/checkout/orders',{'customerEmail':'first@zetruv.test','customerPhone':'+6281234567890','items':[{'productVariantId':vid,'quantity':1}]}),201)
orders_endpoint='/api/v1/me/orders'
check(api('GET',orders_endpoint),401)
check(api('GET',orders_endpoint,token=admin),401)
check(api('GET',orders_endpoint+'?group=invalid',token=first),400)
check(api('GET',orders_endpoint+'?limit=51',token=first),400)
check(api('GET',orders_endpoint+'?offset=-1',token=first),400)
initial=check(api('GET',orders_endpoint,token=first),200)
assert [x['id'] for x in initial['items']]==[oid,target_order['id']],initial
assert not initial['hasMore'] and initial['items'][0]['paymentState']=='NotStarted'
assert initial['items'][0]['firstItem']['productName'] and initial['items'][0]['itemCount']==1
assert all('customerEmail' not in x and 'orderAccessToken' not in x for x in initial['items'])
first_page=check(api('GET',orders_endpoint+'?limit=1',token=first),200)
assert first_page['hasMore'] and first_page['items'][0]['id']==oid
next_page=check(api('GET',orders_endpoint+'?limit=1&offset=1',token=first),200)
assert not next_page['hasMore'] and next_page['items'][0]['id']==target_order['id']
assert check(api('GET',orders_endpoint+'?group=history',token=first),200)['items']==[]
assert [x['id'] for x in check(api('GET',orders_endpoint,token=second),200)['items']]==[oid2]
check(api('GET',f'{orders_endpoint}/{oid}',token=second),404)
check(api('GET',f'{orders_endpoint}/{guest_same_email["id"]}',token=first),404)
check(api('POST','/api/v1/orders/lookup',{'orderNumber':order['orderNumber'],'customerPhone':'+6281234567890'}),404)
check(api('POST','/api/v1/orders/lookup',{'orderNumber':guest['orderNumber'].lower(),'customerEmail':'GUEST@ZETRUV.TEST'}),200)
check(api('POST','/api/v1/orders/lookup',{'orderNumber':guest['orderNumber'],'customerEmail':'%@zetruv.test'}),404)
sql("""INSERT INTO payment_transactions ("Id","OrderId","Provider","Type","Status","Amount","Currency",
 "ExpiresAt","CreatedAt","UpdatedAt") VALUES (gen_random_uuid(),'"""+oid+"""','mock','Payment',
 'Expired',100000,'IDR',now()-interval '1 minute',now()-interval '2 minutes',now());""")
expired=check(api('GET',orders_endpoint,token=first),200)['items'][0]
assert expired['id']==oid and expired['paymentState']=='Expired' and expired['status']=='Pending',expired
pending_detail=check(api('GET',f'{orders_endpoint}/{oid}',token=first),200)
assert pending_detail['paymentStatus']=='Pending' and pending_detail['paymentState']=='Expired',pending_detail
assert all(not item['canReview'] for item in pending_detail['items'])
# Isolated DB fixture simulates payment+fulfillment completion to exercise aggregated read models.
sql('UPDATE orders SET "PaymentStatus"=\'Paid\', "Status"=\'Completed\', "PaidAt"=now(), "CompletedAt"=now() WHERE "Id" IN (\''+oid+'\',\''+oid2+'\',\''+guest['id']+'\');')
completed=check(api('GET',orders_endpoint+'?group=completed',token=first),200)
assert [x['id'] for x in completed['items']]==[oid] and completed['items'][0]['paymentState']=='Paid',completed
assert check(api('GET',orders_endpoint+'?group=history',token=first),200)['items']==[]
assert [x['id'] for x in check(api('GET',orders_endpoint,token=first),200)['items']]==[target_order['id']]
assert check(api('GET',f'{orders_endpoint}/{oid}',token=first),200)['status']=='Completed'
print('PASS: account checkout to active/completed, expired attempt, pagination, guest fallback and account isolation')
first_history=check(api('GET','/api/v1/me/recent-purchases',token=first),200)
second_history=check(api('GET','/api/v1/me/recent-purchases',token=second),200)
assert len(first_history)==1 and len(second_history)==1
check(api('GET','/api/v1/homepage/personal'),401)
assert len(check(api('GET','/api/v1/homepage/personal',token=first),200)['recentlyPurchased'])==1
assert len(check(api('GET','/api/v1/homepage/personal',token=second),200)['recentlyPurchased'])==1
assert check(api('GET','/api/v1/homepage'),200)['recentlyPurchased']==[]
board=check(api('GET','/api/v1/leaderboard'),200)
assert len(board['weekly'])==2 and board['weekly'][0]['amount']==100000
assert all('@' not in entry['displayName'] for entry in board['weekly'])
assert len(board['monthly'])==2 and board['podium']==board['weekly'][:3]
assert check(api('GET','/api/v1/catalog/products/storefront-joki'),200)['soldQuantity']==3
assert check(api('GET','/api/v1/catalog/products/storefront-joki'),200)['rating'] is None
public_reviews='/api/v1/catalog/products/storefront-joki/reviews'
review_queue='/api/v1/cms/catalog/reviews/moderation'
check(api('GET',review_queue),401)
check(api('GET',review_queue,token=first),401)
check(api('GET',public_reviews+'?limit=31'),400)
assert check(api('GET',public_reviews),200)['items']==[]
check(api('POST','/api/v1/me/reviews',{'orderItemId':str('00000000-0000-0000-0000-000000000000'),'rating':5},first),400)
sql('UPDATE order_items SET "ProductId"=\''+pid+'\' WHERE "OrderId"=\''+oid+'\';')
def reviewer_item():
    return check(api('GET',f'{orders_endpoint}/{oid}',token=first),200)['items'][0]
eligible=reviewer_item()
assert eligible['canReview'] and eligible['reviewStatus'] is None
raw=eligible['id']
review_payload={'orderItemId':raw,'rating':5,'comment':' Great '}
check(api('POST','/api/v1/me/reviews',{**review_payload,'rating':6},first),400)
with ThreadPoolExecutor(max_workers=2) as workers:
    responses=list(workers.map(lambda _: api('POST','/api/v1/me/reviews',review_payload,first),range(2)))
assert sorted(x[0] for x in responses)==[202,409],responses
pending_review=reviewer_item()
assert not pending_review['canReview'] and pending_review['reviewStatus']=='Pending'
assert check(api('GET','/api/v1/catalog/products/storefront-joki'),200)['rating'] is None
public=check(api('GET',public_reviews),200)
assert public['items']==[] and public['reviewCount']==0 and public['rating'] is None
review=check(api('GET','/api/v1/cms/catalog/reviews',token=admin),200)[0]
pending=check(api('GET',review_queue+'?status=Pending',token=admin),200)['items']
assert len(pending)==1 and pending[0]['id']==review['id'] and pending[0]['status']=='Pending'
assert pending[0]['orderNumber']==order['orderNumber'] and pending[0]['productName']
moderation=f"/api/v1/cms/catalog/reviews/{review['id']}/approval"
check(api('PUT',moderation,{'isApproved':True},admin),204)
detail=check(api('GET','/api/v1/catalog/products/storefront-joki'),200)
assert detail['rating']==5 and detail['reviewCount']==1 and detail['soldQuantity']==3
public=check(api('GET',public_reviews),200)
assert public['reviewCount']==1 and public['rating']==5 and public['distribution']==[{'rating':5,'count':1}]
assert len(public['items'])==1 and public['items'][0]['comment']=='Great'
assert set(public['items'][0])=={'id','rating','comment','createdAt'}
assert reviewer_item()['reviewStatus']=='Published'
check(api('PUT',moderation,{'isApproved':False},admin),204)
assert check(api('GET',public_reviews),200)['reviewCount']==0
assert check(api('GET','/api/v1/catalog/products/storefront-joki'),200)['rating'] is None
hidden=check(api('GET',review_queue+'?status=Hidden',token=admin),200)['items']
assert len(hidden)==1 and hidden[0]['id']==review['id'] and reviewer_item()['reviewStatus']=='Hidden'
check(api('PUT',moderation,{'isApproved':True},admin),204)
assert check(api('GET',public_reviews),200)['reviewCount']==1
print('PASS: one review per completed item, private pending queue, public approval, hide and restore')
check(api('DELETE',f'/api/v1/me/cart/items/{vid}',token=first),204)
assert check(api('GET','/api/v1/me/cart',token=first),200)['items']==[]
search=check(api('GET','/api/v1/search/suggestions?q=storefront'),200)
assert search['totalMatches']>=1 and 'Joki' in search['groups']
assert check(api('GET','/api/v1/search/suggestions?q=st'),200)['totalMatches']==0
# Game account attributes are admin-configurable per GAME and stored per listing.
account_cat=next(x for x in cats if x['kind']=='GameAccount')
unlinked=check(api('POST','/api/v1/cms/catalog/products',{
    'categoryId':account_cat['id'],'gameId':None,'name':'Invalid unlinked account',
    'slug':'invalid-unlinked-account','kind':'GameAccount',
    'fulfillmentMethod':'MANUAL','requiresGameAccountValidation':False,
    'isActive':True,'isFeatured':False,'sortOrder':1},admin),400)
def game(name,slug):
    value=check(api('POST','/api/v1/cms/catalog/games',{
        'name':name,'slug':slug,'publisher':'Test','imageUrl':None,
        'isActive':True,'isPopular':False,'sortOrder':1},admin),201)
    return value if isinstance(value,str) else value['id']
ml=game('Mobile Legends','storefront-mobile-legends')
dota=game('Dota 2','storefront-dota-2')
def definition(game_id,key,label,typ,options=None,required=False,card=False):
    value={'key':key,'label':label,'type':typ,'options':options or [],
       'isRequired':required,'isActive':True,'showOnCard':card,'sortOrder':len(keys)}
    result=check(api('POST',f'/api/v1/cms/catalog/games/{game_id}/account-attributes',value,admin),201)
    keys.append(key)
    return result,value
keys=[]
rank,rank_request=definition(ml,'rank','Rank','Select',['Mythic','Legend'],True,True)
skin,skin_request=definition(ml,'skinCount','Jumlah Skin','Number',required=False,card=True)
starlight,starlight_request=definition(ml,'starlight','Starlight','Boolean',card=True)
hero_count,hero_request=definition(ml,'hero_count','Total Hero','Number')
favorites,_=definition(ml,'favoriteHeroes','Favorite Heroes','MultiSelect',['Miya','Layla','Alucard'])
keys=[]
mmr,_=definition(dota,'mmr','MMR','Number',required=True,card=True)
medal,_=definition(dota,'medal','Medal','Select',['Ancient','Divine','Immortal'],card=True)
arcana,_=definition(dota,'arcana','Arcana','Number')
ml_schema=check(api('GET',f'/api/v1/cms/catalog/games/{ml}/account-attributes',token=admin),200)
dota_schema=check(api('GET',f'/api/v1/cms/catalog/games/{dota}/account-attributes',token=admin),200)
assert len(ml_schema)==5 and len(dota_schema)==3
assert not {x['key'] for x in ml_schema}.intersection({x['key'] for x in dota_schema})
check(api('POST',f'/api/v1/cms/catalog/games/{ml}/account-attributes',rank_request,admin),409)
check(api('POST',f'/api/v1/cms/catalog/games/{ml}/account-attributes',
    {**rank_request,'key':'bad value'},admin),400)
check(api('POST',f'/api/v1/cms/catalog/games/{ml}/account-attributes',
    {**rank_request,'key':'dupe_options','options':['A','a']},admin),400)
listing_payloads={}
def listing(game_id,name,slug,sku):
    payload={
        'categoryId':account_cat['id'],'gameId':game_id,'name':name,
        'slug':slug,'shortDescription':'Real account','description':'Account details',
        'thumbnailUrl':'https://example.test/account.png','kind':'GameAccount',
        'fulfillmentMethod':'MANUAL','requiresGameAccountValidation':False,
        'isActive':False,'isFeatured':True,'sortOrder':1}
    prod=check(api('POST','/api/v1/cms/catalog/products',payload,admin),201)
    pid=prod if isinstance(prod,str) else prod['id']
    check(api('POST',f'/api/v1/cms/catalog/products/{pid}/variants',{
        'name':'Invalid unlimited account','sku':sku+'-BAD',
        'price':1850000,'compareAtPrice':None,'stockQuantity':None,
        'weightGrams':None,'isActive':True,'sortOrder':2},admin),400)
    check(api('POST',f'/api/v1/cms/catalog/products/{pid}/variants',{
        'name':'Unique account','sku':sku,'price':1850000,'compareAtPrice':None,
        'stockQuantity':1,'weightGrams':None,'isActive':True,'sortOrder':1},admin),201)
    listing_payloads[pid]=payload
    return pid
aid=listing(ml,'Real ML Account','real-ml-account','STOREFRONT-ML-A')
dota_id=listing(dota,'Real Dota Account','real-dota-account','STOREFRONT-DOTA-A')
other_ml=listing(ml,'Another ML Account','other-ml-account','STOREFRONT-ML-B')
url=f'/api/v1/cms/catalog/products/{aid}/game-account-details'
check(api('PUT',url,{'attributes':{'starlight':True}},admin),400)
check(api('PUT',url,{'attributes':{'rank':'Wrong Tier'}},admin),400)
check(api('PUT',url,{'attributes':{'rank':123}},admin),400)
check(api('PUT',url,{'attributes':{'rank':'Mythic','mmr':5000}},admin),400)
check(api('PUT',url,{'attributes':{'rank':'Mythic','skinCount':-1}},admin),400)
check(api('PUT',url,{'attributes':{'rank':'Mythic','favoriteHeroes':['Layla','Layla']}},admin),400)
check(api('PUT',url,{'attributes':{'rank':'Mythic','skinCount':119,
    'starlight':True,'hero_count':125,'favoriteHeroes':['Miya','Layla']}},admin),200)
check(api('PUT',f'/api/v1/cms/catalog/products/{other_ml}/game-account-details',
    {'attributes':{'rank':'Legend','skinCount':52,'starlight':False}},admin),200)
check(api('PUT',f'/api/v1/cms/catalog/products/{dota_id}/game-account-details',
    {'attributes':{'mmr':6200,'medal':'Immortal','arcana':3}},admin),200)
for pid,payload in listing_payloads.items():
    check(api('PUT',f'/api/v1/cms/catalog/products/{pid}',{**payload,'isActive':True},admin),204)
editor=check(api('GET',url,token=admin),200)
assert editor['values']['starlight'] is True and editor['gameId']==ml
assert len(editor['schema'])==5 and not editor['isLegacyUnlinked']
ml_detail=check(api('GET','/api/v1/catalog/products/real-ml-account'),200)
ml_attrs={x['key']:x['value'] for x in ml_detail['accountDetails']['attributes']}
assert ml_attrs=={'rank':'Mythic','skinCount':119,'starlight':True,
    'hero_count':125,'favoriteHeroes':['Miya','Layla']}
assert {x['key']:x['value'] for x in check(api('GET','/api/v1/catalog/products/other-ml-account'),200)['accountDetails']['attributes']}['rank']=='Legend'
dota_detail=check(api('GET','/api/v1/catalog/products/real-dota-account'),200)
assert {x['key']:x['value'] for x in dota_detail['accountDetails']['attributes']}=={
    'mmr':6200,'medal':'Immortal','arcana':3}
home=check(api('GET','/api/v1/homepage'),200)
ml_home=next(x for x in home['gameAccounts'] if x['slug']=='real-ml-account')
dota_home=next(x for x in home['gameAccounts'] if x['slug']=='real-dota-account')
assert {x['key'] for x in ml_home['accountDetails']['attributes']}=={'rank','skinCount','starlight'}
assert {x['key'] for x in dota_home['accountDetails']['attributes']}=={'mmr','medal'}
# Schema changes cannot silently invalidate existing values; labels can change.
check(api('PUT',f"/api/v1/cms/catalog/games/{ml}/account-attributes/{rank['id']}",
    {**rank_request,'type':'Number','options':[]},admin),409)
check(api('PUT',f"/api/v1/cms/catalog/games/{ml}/account-attributes/{rank['id']}",
    {**rank_request,'options':['Legend']},admin),409)
check(api('PUT',f"/api/v1/cms/catalog/games/{ml}/account-attributes/{hero_count['id']}",
    {**hero_request,'isRequired':True},admin),409)
check(api('PUT',f"/api/v1/cms/catalog/games/{ml}/account-attributes/{starlight['id']}",
    {**starlight_request,'label':'Status Starlight'},admin),200)
assert next(x for x in check(api('GET','/api/v1/catalog/products/real-ml-account'),200)['accountDetails']['attributes'] if x['key']=='starlight')['label']=='Status Starlight'
check(api('DELETE',f"/api/v1/cms/catalog/games/{ml}/account-attributes/{starlight['id']}",token=admin),204)
assert 'starlight' not in {x['key'] for x in check(api('GET','/api/v1/catalog/products/real-ml-account'),200)['accountDetails']['attributes']}
check(api('PUT',f"/api/v1/cms/catalog/games/{ml}/account-attributes/{starlight['id']}",
    {**starlight_request,'label':'Status Starlight'},admin),200)
assert next(x for x in check(api('GET','/api/v1/catalog/products/real-ml-account'),200)['accountDetails']['attributes'] if x['key']=='starlight')['value'] is True
# Updating a listing replaces active fields and preserves its unrelated account's values.
check(api('PUT',url,{'attributes':{'rank':'Legend','starlight':False}},admin),200)
updated={x['key']:x['value'] for x in check(api('GET','/api/v1/catalog/products/real-ml-account'),200)['accountDetails']['attributes']}
assert updated=={'rank':'Legend','starlight':False}
assert next(x for x in check(api('GET','/api/v1/catalog/products/other-ml-account'),200)['accountDetails']['attributes'] if x['key']=='rank')['value']=='Legend'
# Only the owner of an actual paid item can review it, and refund removes sold quantity.
check(api('POST','/api/v1/me/reviews',{'orderItemId':raw,'rating':1},second),400)
sql('UPDATE orders SET "PaymentStatus"=\'Refunded\' WHERE "Id"=\''+guest['id']+'\';')
assert check(api('GET','/api/v1/catalog/products/storefront-joki'),200)['soldQuantity']==2
# Hero schedule is UTC-aware; disabled drafts never leak.
existing=check(api('GET','/api/v1/cms/homepage/heroes',token=admin),200)
first_hero=existing[0]
check(api('PUT','/api/v1/cms/homepage/heroes/'+first_hero['id'],{
    **hero,'title':'Future banner','isActive':True,'startsAt':'2099-01-01T00:00:00Z',
    'endsAt':'2099-01-02T00:00:00Z'},admin),200)
assert check(api('GET','/api/v1/homepage'),200)['heroes']==[]
# Voucher contract: CMS configuration must affect customer preview and persisted order.
import uuid
import datetime
from concurrent.futures import ThreadPoolExecutor
now=datetime.datetime.now(datetime.timezone.utc)
def iso(dt): return dt.isoformat()
voucher_form={
    'code':'WELCOME10','type':'Percentage','value':10,
    'maximumDiscount':50000,'minimumSpend':50000,'applicableKind':'Joki',
    'maxUses':2,'maxUsesPerCustomer':1,'isActive':True,
    'startsAt':iso(now-datetime.timedelta(hours=1)),
    'endsAt':iso(now+datetime.timedelta(hours=2))}
voucher_id=check(api('POST','/api/v1/cms/discount-vouchers',voucher_form,admin),201)
if isinstance(voucher_id,dict): voucher_id=voucher_id['id']
vouchers=check(api('GET','/api/v1/cms/discount-vouchers',token=admin),200)
assert len(vouchers)==1 and vouchers[0]['code']=='WELCOME10' and vouchers[0]['usedCount']==0
check(api('POST','/api/v1/cms/discount-vouchers',voucher_form,admin),409)
check(api('POST','/api/v1/cms/discount-vouchers',{**voucher_form,'code':'BAD%'},admin),400)
check(api('POST','/api/v1/cms/discount-vouchers',{**voucher_form,'code':'BADDATE','endsAt':voucher_form['startsAt']},admin),400)
preview={'code':'welcome10','customerEmail':'first@zetruv.test','items':[{'productVariantId':vid,'quantity':1}]}
quote=check(api('POST','/api/v1/checkout/vouchers/preview',preview),200)
assert quote['code']=='WELCOME10' and quote['subtotal']==100000 and quote['eligibleSubtotal']==100000
assert quote['discountAmount']==10000 and quote['total']==90000,quote
check(api('POST','/api/v1/checkout/vouchers/preview',{**preview,'code':'MISSING'}),400)
check(api('POST','/api/v1/checkout/vouchers/preview',{**preview,'customerEmail':None,'customerPhone':None}),400)
order_payload={'customerPhone':'+6281234567890','voucherCode':' welcome10 ',
    'items':[{'productVariantId':vid,'quantity':1}]}
coupon_key={'Idempotency-Key':str(uuid.uuid4())}
first_coupon=check(api('POST','/api/v1/checkout/orders',order_payload,first,coupon_key),201)
replayed=check(api('POST','/api/v1/checkout/orders',order_payload,first,coupon_key),200)
# Refresh/crash after an uncertain POST must recover ONLY the existing order,
# with the same owner and UUID, never creating a second order or exposing secrets.
recovered=check(api('GET','/api/v1/checkout/orders/recovery',token=first,extra_headers=coupon_key),200)
assert recovered['id']==first_coupon['id'] and recovered['orderNumber']==first_coupon['orderNumber']
assert recovered['orderAccessToken'].startswith('v1.')
check(api('GET','/api/v1/checkout/orders/recovery',token=second,extra_headers=coupon_key),404)
check(api('GET','/api/v1/checkout/orders/recovery',extra_headers=coupon_key),401)
check(api('GET','/api/v1/checkout/orders/recovery',token=first,extra_headers={'Idempotency-Key':'not-a-uuid'}),400)
print('PASS: customer-only read-only checkout recovery, with no duplicate order')

assert replayed['id']==first_coupon['id'] and replayed['orderNumber']==first_coupon['orderNumber']
assert replayed['grandTotal']==first_coupon['grandTotal'] and replayed['orderAccessToken']
check(api('POST','/api/v1/checkout/orders',{**order_payload,'items':[{'productVariantId':vid,'quantity':2}]},first,coupon_key),409)
check(api('POST','/api/v1/checkout/orders',order_payload,extra_headers=coupon_key),401)
check(api('POST','/api/v1/checkout/orders',order_payload,first,{'Idempotency-Key':'bad-key'}),400)
assert first_coupon['voucherCode']=='WELCOME10' and first_coupon['voucherDiscountAmount']==10000
assert first_coupon['discountAmount']==10000 and first_coupon['grandTotal']==90000,first_coupon
detail=check(api('GET',f"/api/v1/cms/orders/{first_coupon['id']}",token=admin),200)
assert detail['voucherCode']=='WELCOME10' and detail['voucherDiscountAmount']==10000
check(api('POST','/api/v1/checkout/orders',order_payload,first),400)
second_coupon=check(api('POST','/api/v1/checkout/orders',order_payload,second),201)
assert second_coupon['grandTotal']==90000
assert next(v for v in check(api('GET','/api/v1/cms/discount-vouchers',token=admin),200) if v['code']=='WELCOME10')['usedCount']==2
check(api('POST','/api/v1/checkout/orders',{'customerEmail':'guest-voucher@zetruv.test',**order_payload}),400)
check(api('PUT',f'/api/v1/cms/discount-vouchers/{voucher_id}',{**voucher_form,'value':20},admin),409)
check(api('PUT',f'/api/v1/cms/orders/{first_coupon["id"]}/status',{'status':'Cancelled'},admin),204)
assert next(v for v in check(api('GET','/api/v1/cms/discount-vouchers',token=admin),200) if v['code']=='WELCOME10')['usedCount']==1
guest_coupon=check(api('POST','/api/v1/checkout/orders',
    {'customerEmail':'guest-voucher@zetruv.test',**order_payload}),201)
assert guest_coupon['grandTotal']==90000
check(api('POST','/api/v1/checkout/orders',{'customerEmail':'another@zetruv.test',**order_payload}),400)
single={**voucher_form,'code':'ONCEONLY','type':'Fixed','value':5000,
    'maximumDiscount':None,'maxUses':1,'maxUsesPerCustomer':1}
check(api('POST','/api/v1/cms/discount-vouchers',single,admin),201)
def race(i):
    return api('POST','/api/v1/checkout/orders',
        {'customerEmail':f'race{i}@zetruv.test','customerPhone':'+6281234567890',
         'voucherCode':'ONCEONLY','items':[{'productVariantId':vid,'quantity':1}]})[0]
with ThreadPoolExecutor(max_workers=2) as pool:
    statuses=list(pool.map(race,range(2)))
assert sorted(statuses)==[201,400],statuses
counts={x['code']:x['usedCount'] for x in check(api('GET','/api/v1/cms/discount-vouchers',token=admin),200)}
assert counts['ONCEONLY']==1 and counts['WELCOME10']==2,counts
check(api('DELETE',f'/api/v1/cms/discount-vouchers/{voucher_id}',token=admin),204)
check(api('POST','/api/v1/checkout/vouchers/preview',preview),400)
parallel_key={'Idempotency-Key':str(uuid.uuid4())}
plain={'customerPhone':'+6281234567890','items':[{'productVariantId':vid,'quantity':1}]}
def same_key(_): return api('POST','/api/v1/checkout/orders',plain,first,parallel_key)
with ThreadPoolExecutor(max_workers=2) as pool:
    same_results=list(pool.map(same_key,range(2)))
assert sorted(x[0] for x in same_results)==[200,201],same_results
assert same_results[0][1]['id']==same_results[1][1]['id']
print('PASS: customer idempotency replay, conflict, auth gate, concurrent same-key order + coupon claim once')
print('PASS: voucher CMS, quote, persisted discount, per-customer usage, unpaid cancellation, concurrent cap, disable')
print('PASS: 50 total heroes, CTA safety, personal purchase isolation, customer cart, checkout owner, spend leaderboard, paid sales, verified moderated rating, search, dynamic per-game/per-listing account attributes, refunds, hero scheduling')

# Real API lifecycle for Joki MANUAL; separate stock fixture, no DB state shortcuts.
# The suite already runs against a disposable loopback database and mock payment provider.
import hashlib, hmac
joki_cat=next(x for x in cats if x['kind']=='Joki')
joki_product=check(api('POST','/api/v1/cms/catalog/products',{
    'categoryId':joki_cat['id'],'gameId':None,'name':'Joki Lifecycle QA',
    'slug':'joki-lifecycle-qa','kind':'Joki','fulfillmentMethod':'MANUAL',
    'requiresGameAccountValidation':False,'isActive':True,'isFeatured':False,'sortOrder':90},admin),201)
joki_pid=joki_product if isinstance(joki_product,str) else joki_product['id']
joki_variant=check(api('POST',f'/api/v1/cms/catalog/products/{joki_pid}/variants',{
    'name':'Rank Package QA','sku':'JOKI-LIFECYCLE-QA','price':89000,
    'stockQuantity':1,'isActive':True,'sortOrder':0},admin),201)
joki_vid=joki_variant if isinstance(joki_variant,str) else joki_variant['id']
joki_pdp=check(api('GET','/api/v1/catalog/products/joki-lifecycle-qa'),200)
assert joki_pdp['isAvailable'] and joki_pdp['fulfillmentMethod']=='MANUAL'
assert any(v['id']==joki_vid and v['price']==89000 for v in joki_pdp['variants'])
joki_line={'productVariantId':joki_vid,'quantity':1,'expectedUnitPrice':89000}
joki_checkout={'customerPhone':'+6281234567890','items':[joki_line]}
joki_order=check(api('POST','/api/v1/checkout/orders',joki_checkout,first),201)
assert joki_order['grandTotal']==89000 and joki_order['paymentStatus']=='Pending'
joki_id=joki_order['id']
joki_admin_path=f'/api/v1/cms/orders/{joki_id}'
joki_owner_path=f'/api/v1/me/orders/{joki_id}'
joki_payment_path=f'/api/v1/checkout/orders/{joki_id}/payment'
joki_headers={'X-Order-Access-Token':joki_order['orderAccessToken']}
joki_item=check(api('GET',joki_admin_path,token=admin),200)['items'][0]
assert joki_item['fulfillmentStatus']=='Pending'
joki_fulfillment_path=f"{joki_admin_path}/items/{joki_item['id']}/fulfillment"
check(api('GET',joki_owner_path,token=second),404)
check(api('PUT',joki_fulfillment_path,{'status':'Completed','reference':'QA-EARLY'},admin),409)
print('PASS: Joki pending checkout, owner isolation and unpaid completion guard')
joki_attempt=check(api('POST',joki_payment_path,extra_headers=joki_headers),200)
joki_event={'providerReference':joki_attempt['providerReference'],'status':'Paid','amount':89000,'currency':'IDR'}
joki_signature=hmac.new(os.environ['Payments__Mock__WebhookSecret'].encode(),
    json.dumps(joki_event).encode(),hashlib.sha256).hexdigest()
check(api('POST','/api/v1/payments/webhooks/mock',joki_event,
    extra_headers={'X-Mock-Signature':joki_signature}),200)
joki_paid=check(api('GET',joki_owner_path,token=first),200)
assert joki_paid['paymentStatus']=='Paid' and joki_paid['status']=='Processing'
assert joki_paid['items'][0]['fulfillmentStatus']=='Processing'
assert check(api('GET',joki_admin_path,token=admin),200)['items'][0]['fulfillmentStatus']=='Processing'
print('PASS: Joki mock payment callback starts fulfillment in CMS and customer order')
joki_failed=check(api('PUT',joki_fulfillment_path,{
    'status':'Failed','message':'QA operator retry required'},admin),200)
assert joki_failed['hasFulfillmentIssue']
assert check(api('GET',joki_owner_path,token=first),200)['items'][0]['fulfillmentStatus']=='Failed'
check(api('PUT',joki_fulfillment_path,{'status':'Completed','reference':'QA-SKIP'},admin),409)
check(api('PUT',joki_fulfillment_path,{'status':'Processing'},admin),200)
assert check(api('GET',joki_owner_path,token=first),200)['items'][0]['fulfillmentStatus']=='Processing'
joki_completed=check(api('PUT',joki_fulfillment_path,{
    'status':'Completed','reference':'QA-JOKI-COMPLETE'},admin),200)
assert joki_completed['orderStatus']=='Completed' and not joki_completed['hasFulfillmentIssue']
joki_final=check(api('GET',joki_owner_path,token=first),200)
assert joki_final['status']=='Completed' and joki_final['items'][0]['fulfillmentStatus']=='Completed'
check(api('PUT',joki_fulfillment_path,{'status':'Failed','message':'QA late failure'},admin),409)
assert not check(api('GET','/api/v1/catalog/products/joki-lifecycle-qa'),200)['isAvailable']
assert api('POST','/api/v1/checkout/orders',joki_checkout,first)[0] in (400,409)
print('PASS: Joki Failed -> Processing -> Completed, terminal guard and depleted stock')
PY
