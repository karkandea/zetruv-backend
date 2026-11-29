#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

C=zetruv-pg-media-storage
DB=zetruv_media_storage_test
PORT=57447
API=18197
PID=""
MEDIA_DIR=$(mktemp -d)
cleanup(){
  [[ -n "$PID" ]] && kill "$PID" >/dev/null 2>&1 || true
  docker rm -fv "$C" >/dev/null 2>&1 || true
  rm -rf "$MEDIA_DIR"
  rm -f /tmp/zetruv-media-*.json /tmp/zetruv-media-*.png /tmp/zetruv-media-*.bin /tmp/zetruv-media-*.headers
  rm -f /tmp/zetruv-banner-*.json /tmp/zetruv-banner-*.png /tmp/zetruv-banner-*.webp
  rm -f /tmp/zetruv-catalog-*.json /tmp/zetruv-catalog-*.webp
}
trap cleanup EXIT

dotnet build src/Zetruv.Api/Zetruv.Api.csproj --configuration Release --nologo
docker rm -fv "$C" >/dev/null 2>&1 || true
docker run -d --name "$C" -e POSTGRES_USER=zetruv -e POSTGRES_PASSWORD=zetruvtest -e POSTGRES_DB="$DB" -p 127.0.0.1:$PORT:5432 postgres:17-alpine >/dev/null
until docker exec "$C" pg_isready -U zetruv -d "$DB" >/dev/null 2>&1; do sleep 1; done

export ConnectionStrings__Postgres="Host=127.0.0.1;Port=$PORT;Database=$DB;Username=zetruv;Password=zetruvtest"
export Jwt__Key='0123456789abcdef0123456789abcdef'
export CmsAdmin__Email='media-admin@zetruv.test'
export CmsAdmin__Password='media-smoke-password'
export Payments__Provider=mock
export Payments__Mock__WebhookSecret=smoke-secret
export Shipping__Provider=mock
export GameAccountValidation__Provider=mock
export Media__Provider=local
export Media__LocalPath="$MEDIA_DIR"
export Media__PublicPath=/media
export Media__MaxFileSizeBytes=65536
export ASPNETCORE_ENVIRONMENT=Development

dotnet run --project src/Zetruv.Api/Zetruv.Api.csproj --configuration Release --no-build --urls="http://127.0.0.1:$API" >/tmp/zetruv-media-storage.log 2>&1 & PID=$!
for _ in $(seq 1 40); do
  curl -fsS "http://127.0.0.1:$API/health" >/dev/null 2>&1 && break
  sleep 1
done
curl -fsS "http://127.0.0.1:$API/health" >/dev/null
python3 - <<'PY'
import base64
png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=')
open('/tmp/zetruv-media-valid.png','wb').write(png)
open('/tmp/zetruv-media-fake.png','wb').write(b'not really an image')
open('/tmp/zetruv-media-large.bin','wb').write(b'\x89PNG\r\n\x1a\n' + b'x' * 70000)

# The dedicated banner endpoint rejects tiny images: create a genuine 640x320 PNG.
import struct, zlib
def chunk(kind, data):
    return struct.pack('>I', len(data)) + kind + data + struct.pack('>I', zlib.crc32(kind+data) & 0xffffffff)
width, height = 640, 320
scan = b''.join(b'\0' + (bytes([24, 68, 164]) * width) for _ in range(height))
banner = b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>2I5B', width, height, 8, 2, 0, 0, 0)) + chunk(b'IDAT', zlib.compress(scan, 9)) + chunk(b'IEND', b'')
open('/tmp/zetruv-banner-valid.png','wb').write(banner)
PY

echo '=== CMS AUTH REQUIRED ==='
CODE=$(curl -sS -o /tmp/zetruv-media-unauth.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/media" -F "file=@/tmp/zetruv-media-valid.png;type=image/png")
[[ "$CODE" == 401 ]]

curl -fsS -X POST "http://127.0.0.1:$API/api/v1/cms/auth/login"   -H 'Content-Type: application/json'   -d '{"email":"media-admin@zetruv.test","password":"media-smoke-password"}'   > /tmp/zetruv-media-login.json
TOKEN=$(python3 -c 'import json; print(json.load(open("/tmp/zetruv-media-login.json"))["accessToken"])')

echo '=== VALID PNG UPLOAD ==='
CODE=$(curl -sS -o /tmp/zetruv-media-upload.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/media"   -H "Authorization: Bearer $TOKEN"   -F "file=@/tmp/zetruv-media-valid.png;type=image/png")
[[ "$CODE" == 201 ]]
ASSET_ID=$(python3 -c 'import json; x=json.load(open("/tmp/zetruv-media-upload.json")); assert x["contentType"]=="image/png"; assert x["sizeBytes"]>0; print(x["id"])')
MEDIA_URL=$(python3 -c 'import json; print(json.load(open("/tmp/zetruv-media-upload.json"))["url"])')
[[ "$MEDIA_URL" == http://127.0.0.1:$API/media/* ]]
echo '=== PUBLIC IMMUTABLE MEDIA ==='
curl -fsS -D /tmp/zetruv-media-public.headers "$MEDIA_URL" -o /tmp/zetruv-media-downloaded.png
cmp /tmp/zetruv-media-valid.png /tmp/zetruv-media-downloaded.png
grep -qi '^Content-Type: image/png' /tmp/zetruv-media-public.headers
grep -qi '^Cache-Control: public,max-age=31536000,immutable' /tmp/zetruv-media-public.headers
grep -qi '^X-Content-Type-Options: nosniff' /tmp/zetruv-media-public.headers

echo '=== MEDIA LIST ==='
curl -fsS "http://127.0.0.1:$API/api/v1/cms/media" -H "Authorization: Bearer $TOKEN" > /tmp/zetruv-media-list.json
python3 - "$ASSET_ID" <<'PY'
import json,sys
items=json.load(open('/tmp/zetruv-media-list.json'))
assert len(items)==1
assert items[0]['id']==sys.argv[1]
assert items[0]['contentType']=='image/png'
PY

echo '=== FAKE IMAGE REJECTED ==='
CODE=$(curl -sS -o /tmp/zetruv-media-fake.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/media"   -H "Authorization: Bearer $TOKEN"   -F "file=@/tmp/zetruv-media-fake.png;type=image/png")
[[ "$CODE" == 415 ]]

echo '=== OVERSIZE REJECTED ==='
CODE=$(curl -sS -o /tmp/zetruv-media-large.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/media"   -H "Authorization: Bearer $TOKEN"   -F "file=@/tmp/zetruv-media-large.bin;type=image/png")
[[ "$CODE" == 413 ]]

echo '=== BANNER CAPABILITIES AND SERVER-SIDE WEBP OPTIMIZATION ==='
curl -fsS "http://127.0.0.1:$API/api/v1/cms/media/banner/capabilities" -H "Authorization: Bearer $TOKEN" > /tmp/zetruv-banner-capabilities.json
python3 - <<'PY'
import json
data=json.load(open('/tmp/zetruv-banner-capabilities.json'))
assert data['enabled'] and data['maxUploadBytes']==3*1024*1024
assert data['maxBanners']==50 and data['storageQuotaBytes']==100*1024*1024
PY
CODE=$(curl -sS -o /tmp/zetruv-banner-upload.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/media/banner" -H "Authorization: Bearer $TOKEN" -F "file=@/tmp/zetruv-banner-valid.png;type=image/png")
[[ "$CODE" == 201 ]] || { echo "Banner upload failed: $CODE"; sed -n '1,12p' /tmp/zetruv-banner-upload.json; exit 1; }
BANNER_ID=$(python3 -c 'import json; x=json.load(open("/tmp/zetruv-banner-upload.json")); assert x["contentType"]=="image/webp"; assert x["sizeBytes"]<=500*1024; print(x["id"])')
BANNER_URL=$(python3 -c 'import json; print(json.load(open("/tmp/zetruv-banner-upload.json"))["url"])')
[[ "$BANNER_URL" == http://127.0.0.1:$API/media/banners/* ]]
curl -fsS "$BANNER_URL" -o /tmp/zetruv-banner-download.webp
python3 - <<'PY'
data=open('/tmp/zetruv-banner-download.webp','rb').read()
assert data[:4]==b'RIFF' and data[8:12]==b'WEBP'
PY

echo '=== SAVED BANNER IMAGE CANNOT BE DELETED WHILE REFERENCED ==='
CODE=$(curl -sS -o /tmp/zetruv-banner-invalid.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/homepage/heroes" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{"title":"Invalid banner","subtitle":"Must not publish","imageUrl":"asofdjtogjesf","isActive":true,"sortOrder":200}')
[[ "$CODE" == 400 ]]
python3 - <<'PY'
import json
image=json.load(open('/tmp/zetruv-banner-upload.json'))['url']
with open('/tmp/zetruv-banner-hero.json','w') as f:
    json.dump({'title':'Banner smoke', 'subtitle':'Safe image', 'imageUrl':image, 'mobileImageUrl':image, 'isActive':True, 'sortOrder':10},f)
PY
CODE=$(curl -sS -o /tmp/zetruv-banner-hero-result.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/homepage/heroes" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' --data-binary @/tmp/zetruv-banner-hero.json)
[[ "$CODE" == 201 ]] || { echo "Banner create failed: $CODE"; exit 1; }
HERO_ID=$(python3 -c 'import json; print(json.load(open("/tmp/zetruv-banner-hero-result.json"))["id"])')
CODE=$(curl -sS -o /tmp/zetruv-banner-protected.json -w '%{http_code}' -X DELETE "http://127.0.0.1:$API/api/v1/cms/media/$BANNER_ID" -H "Authorization: Bearer $TOKEN")
[[ "$CODE" == 409 ]]
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE "http://127.0.0.1:$API/api/v1/cms/homepage/heroes/$HERO_ID" -H "Authorization: Bearer $TOKEN")
[[ "$CODE" == 204 ]]
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE "http://127.0.0.1:$API/api/v1/cms/media/$BANNER_ID" -H "Authorization: Bearer $TOKEN")
[[ "$CODE" == 204 ]]

echo '=== CATALOG CAPABILITIES, WEBP OPTIMIZATION, INVALID FILE REJECTION ==='
curl -fsS "http://127.0.0.1:$API/api/v1/cms/media/catalog/capabilities" -H "Authorization: Bearer $TOKEN" > /tmp/zetruv-catalog-capabilities.json
python3 - <<'PY'
import json
x=json.load(open('/tmp/zetruv-catalog-capabilities.json'))
assert x['enabled'] and x['maxUploadBytes']==3*1024*1024 and x['targetBytes']==500*1024
PY
CODE=$(curl -sS -o /tmp/zetruv-catalog-invalid.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/media/catalog" -H "Authorization: Bearer $TOKEN" -F "file=@/tmp/zetruv-media-fake.png;type=image/png")
[[ "$CODE" == 415 ]]
CODE=$(curl -sS -o /tmp/zetruv-catalog-upload.json -w '%{http_code}' -X POST "http://127.0.0.1:$API/api/v1/cms/media/catalog" -H "Authorization: Bearer $TOKEN" -F "file=@/tmp/zetruv-banner-valid.png;type=image/png")
[[ "$CODE" == 201 ]] || { echo "Catalog upload failed: $CODE"; exit 1; }
CATALOG_ID=$(python3 -c 'import json; x=json.load(open("/tmp/zetruv-catalog-upload.json")); assert x["contentType"]=="image/webp" and x["sizeBytes"]<=500*1024; print(x["id"])')
CATALOG_URL=$(python3 -c 'import json; print(json.load(open("/tmp/zetruv-catalog-upload.json"))["url"])')
[[ "$CATALOG_URL" == http://127.0.0.1:$API/media/catalog/* ]]
curl -fsS "$CATALOG_URL" -o /tmp/zetruv-catalog-download.webp
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE "http://127.0.0.1:$API/api/v1/cms/media/$CATALOG_ID" -H "Authorization: Bearer $TOKEN")
[[ "$CODE" == 204 ]]

echo '=== RESPONSIVE MEDIA PROFILES AND PERSISTENCE ==='
python3 - "$API" "$TOKEN" <<'PY'
import sys,json,struct,zlib,tempfile,subprocess,urllib.request,urllib.error
from pathlib import Path
base='http://127.0.0.1:'+sys.argv[1]+'/api/v1'
token=sys.argv[2]
def req(path,method='GET',body=None,expected=200):
    r=urllib.request.Request(base+path,data=json.dumps(body).encode() if body is not None else None,headers={'Authorization':'Bearer '+token,'Content-Type':'application/json'},method=method)
    try:
        with urllib.request.urlopen(r) as resp:
            data=resp.read();assert resp.status==expected,(resp.status,data)
            return json.loads(data) if data else None
    except urllib.error.HTTPError as e:
        assert e.code==expected,(path,e.code,e.read())
def upload(folder,profile,w,h,expected):
    def chunk(kind,data):return struct.pack('>I',len(data))+kind+data+struct.pack('>I',zlib.crc32(kind+data)&0xffffffff)
    raw=b''.join(b'\0'+bytes([32,63,90])*w for _ in range(h))
    png=b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>2I5B',w,h,8,2,0,0,0))+chunk(b'IDAT',zlib.compress(raw,9))+chunk(b'IEND',b'')
    with tempfile.TemporaryDirectory() as d:
        f=Path(d)/'test.png';f.write_bytes(png)
        output=subprocess.check_output(['curl','-sS','-w','\n%{http_code}','-H','Authorization: Bearer '+token,'-F','profile='+profile,'-F','file=@'+str(f)+';type=image/png',base+'/cms/media/'+folder])
    data,code=output.rsplit(b'\n',1);assert int(code)==expected,(profile,data,code)
    return json.loads(data)
upload('catalog/variant-icon','variant',128,128,422)
upload('catalog','bannerDesktop',2400,600,400)
icon=upload('catalog/variant-icon','variant',256,256,201)
assert icon['sizeBytes']<=100*1024
desktop=upload('banner','bannerDesktop',2400,600,201)
mobile=upload('banner','bannerMobile',1080,1080,201)
hero=dict(title='Responsive QA',subtitle='Mobile art',imageUrl=desktop['url'],mobileImageUrl=mobile['url'],isActive=True,sortOrder=0)
req('/cms/homepage/heroes','POST',{**hero,'mobileImageUrl':''},400)
h=req('/cms/homepage/heroes','POST',hero,201);hid=h['id']
public=req('/homepage')
assert any(x['id']==hid and x['mobileImageUrl']==mobile['url'] for x in public['heroes'])
req('/cms/media/'+mobile['id'],'DELETE',expected=409)
hero.pop('mobileImageUrl');req('/cms/homepage/heroes/'+hid,'PUT',hero,400)
assert any(x['id']==hid and x['mobileImageUrl']==mobile['url'] for x in req('/homepage')['heroes'])
hero['mobileImageUrl']='';req('/cms/homepage/heroes/'+hid,'PUT',hero,400)
req('/cms/media/'+mobile['id'],'DELETE',expected=409)
req('/cms/homepage/heroes/'+hid,'DELETE',expected=204)
req('/cms/media/'+mobile['id'],'DELETE',expected=204)
req('/cms/media/'+desktop['id'],'DELETE',expected=204)
for p in [icon]:req('/cms/media/'+p['id'],'DELETE',expected=204)
d=upload('catalog','desktop',1920,480,201);m=upload('catalog','mobile',1080,600,201)
cat=req('/cms/catalog/categories','POST',dict(key='responsive-media-qa',name='Responsive media QA',slug='responsive-media-qa',kind='Merchandise',isActive=True,sortOrder=0),201)
cid=cat['id'] if isinstance(cat,dict) else cat
draft=dict(categoryId=cid,name='Responsive QA',slug='responsive-media-qa',kind='Merchandise',fulfillmentMethod='MANUAL',requiresGameAccountValidation=False,isActive=False,isFeatured=False,sortOrder=0,heroDesktopUrl=d['url'],heroMobileUrl=m['url'])
product=req('/cms/catalog/products','POST',draft,201);pid=product['id'] if isinstance(product,dict) else product
detail=req('/cms/catalog/products/'+pid);assert detail['heroDesktopUrl']==d['url'] and detail['heroMobileUrl']==m['url']
req('/cms/catalog/products/'+pid+'/variants','POST',dict(name='QA package',sku='RESPONSIVE-QA',price=10000,weightGrams=10,stockQuantity=2,isActive=True,sortOrder=0),201)
draft['isActive']=True;req('/cms/catalog/products/'+pid,'PUT',draft,204)
public=req('/catalog/products/responsive-media-qa');assert public['heroDesktopUrl']==d['url'] and public['heroMobileUrl']==m['url']
req('/cms/media/'+m['id'],'DELETE',expected=409)
draft.pop('heroDesktopUrl');draft.pop('heroMobileUrl');req('/cms/catalog/products/'+pid,'PUT',draft,204)
assert req('/cms/catalog/products/'+pid)['heroMobileUrl']==m['url']
draft.update(heroDesktopUrl='',heroMobileUrl='');req('/cms/catalog/products/'+pid,'PUT',draft,204)
for p in [d,m]:req('/cms/media/'+p['id'],'DELETE',expected=204)
print('PASS responsive profiles, banner/product persistence and public projection, legacy client preservation, delete guard')
PY

echo '=== DELETE ==='
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE "http://127.0.0.1:$API/api/v1/cms/media/$ASSET_ID" -H "Authorization: Bearer $TOKEN")
[[ "$CODE" == 204 ]]
CODE=$(curl -sS -o /dev/null -w '%{http_code}' "$MEDIA_URL")
[[ "$CODE" == 404 ]]
CODE=$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE "http://127.0.0.1:$API/api/v1/cms/media/$ASSET_ID" -H "Authorization: Bearer $TOKEN")
[[ "$CODE" == 204 ]]

curl -fsS "http://127.0.0.1:$API/api/v1/cms/media" -H "Authorization: Bearer $TOKEN" > /tmp/zetruv-media-list-after.json
python3 - <<'PY'
import json
assert json.load(open('/tmp/zetruv-media-list-after.json')) == []
PY

DB_STATE=$(docker exec "$C" psql -At -F '|' -U zetruv -d "$DB" -c 'SELECT "Provider","ContentType","SizeBytes","DeletedAt" IS NOT NULL FROM media_assets;')
echo "DB_STATE=$DB_STATE"
[[ "$DB_STATE" == *local\|image/png\|*\|t* ]]
[[ "$DB_STATE" == *local\|image/webp\|*\|t* ]]

echo 'PASS: authenticated media upload + signature validation + public immutable serving + listing + delete'
