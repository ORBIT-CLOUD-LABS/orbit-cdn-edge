#!/usr/bin/env bash
# Edge 이미지 통합 시험. 이미지를 띄우고 가짜 Origin(TLS nginx, S3처럼 없는 객체에 403)에 붙여 다운로드 동작을 확인한다.
#   사용: tests/run.sh [이미지]   (기본 orbit-cdn-edge:test, 없으면 먼저 docker build)
# 필요: docker, openssl, curl, sha256sum
set -euo pipefail

IMAGE="${1:-orbit-cdn-edge:test}"
# 조각 캐시 시험에서 headless Service의 SRV 레코드를 흉내 내는 DNS
DNS_IMAGE="${DNS_IMAGE:-coredns/coredns:1.12.0}"
ORIGIN_IMAGE="$(sed -n 's/^FROM \(nginx:[^ ]*\).*/\1/p' "$(dirname "$0")/../Dockerfile")"
RUN="edge-test-$$"
NET="$RUN-net"
WORK="$(mktemp -d)"
KID=v1
SECRET="test-url-signing-secret-0123456789abcdef"
OLD_KID=v0
OLD_SECRET="old-url-signing-secret-0123456789abcdef"
EDGE_TOKEN="test-cdn-edge-token-0123456789abcdef"
FILE=/firmware/MODEL-A/1.0.0/firmware.bin
BOOT_FILE=/firmware/BOOT/1.0.0/firmware.bin
SLOW_FILE=/firmware/SLOW/1.0.0/firmware.bin
MULTI_FILE=/firmware/MULTI/1.0.0/firmware.bin
SLICE_BYTES=10485760
PASS=0

cleanup() {
    docker rm -f "$RUN-edge" "$RUN-origin" "$RUN-dns" "$RUN-peer-1" "$RUN-peer-2" "$RUN-peer-3" > /dev/null 2>&1 || true
    docker network rm "$NET" > /dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; echo "--- edge log ---" >&2; docker logs "$RUN-edge" 2>&1 | tail -n 30 >&2 || true
    for i in 1 2 3; do
        docker inspect "$RUN-peer-$i" > /dev/null 2>&1 || continue
        echo "--- peer-$i log ---" >&2; docker logs "$RUN-peer-$i" 2>&1 | grep -v '"block":"' | tail -n 30 >&2 || true
    done
    exit 1; }
ok() { PASS=$((PASS + 1)); echo "ok - $*"; }

if ! docker image inspect "$IMAGE" > /dev/null 2>&1; then
    docker build -q -t "$IMAGE" "$(dirname "$0")/.." > /dev/null
fi

# 가짜 Origin: 자체 CA로 서명한 인증서, firmware 파일 하나
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=test-ca" \
    -keyout "$WORK/ca.key" -out "$WORK/ca.crt" 2> /dev/null
openssl req -newkey rsa:2048 -nodes -subj "/CN=origin.test" \
    -keyout "$WORK/origin.key" -out "$WORK/origin.csr" 2> /dev/null
printf 'subjectAltName=DNS:origin.test\n' > "$WORK/san.ext"
openssl x509 -req -in "$WORK/origin.csr" -CA "$WORK/ca.crt" -CAkey "$WORK/ca.key" -CAcreateserial \
    -days 1 -extfile "$WORK/san.ext" -out "$WORK/origin.crt" 2> /dev/null
mkdir -p "$WORK/root/test-bucket$(dirname "$FILE")"
head -c 3145728 /dev/urandom > "$WORK/root/test-bucket$FILE"
WANT_SHA="$(sha256sum "$WORK/root/test-bucket$FILE" | cut -d' ' -f1)"
mkdir -p "$WORK/root/test-bucket$(dirname "$BOOT_FILE")"
printf '기동 중 펌웨어\n' > "$WORK/root/test-bucket$BOOT_FILE"
# 가짜 서버(ota)도 같은 컨테이너가 맡는다. 내부 API 두 곳 모두 토큰을 검사한다.
write_blocklist() { # write_blocklist <version> <"경로","경로">
    printf '{"isSuccess":true,"code":"OK","message":"ok","data":{"version":%s,"blockedPaths":[%s]},"error":null}' \
        "$1" "$2" > "$WORK/blocklist.json"
}
write_blocklist 1 ""
write_purges() { # write_purges <after> <lastId> <"경로","경로">
    printf '{"isSuccess":true,"code":"OK","message":"ok","data":{"lastId":%s,"paths":[%s]},"error":null}' \
        "$2" "$3" > "$WORK/purges.next.json"
    mv "$WORK/purges.next.json" "$WORK/purges-$1.json"
}
write_purges "" 10 ""
write_purges 10 10 ""
write_purges 11 11 ""
write_purges 12 12 ""
write_purges 13 13 ""
write_purges 14 14 ""
touch "$WORK/purges.unavailable"
cat > "$WORK/origin.conf" <<'EOF'
server {
    listen 443 ssl;
    ssl_certificate /work/origin.crt;
    ssl_certificate_key /work/origin.key;
    root /work/root;
    access_log /work/origin.log;
    location = /api/v1/internal/cdn/blocklist {
        if ($http_x_cdn_token != "test-cdn-edge-token-0123456789abcdef") { return 401; }
        default_type application/json;
        alias /work/blocklist.json;
    }
    location = /api/v1/internal/cdn/purges {
        if ($http_x_cdn_token != "test-cdn-edge-token-0123456789abcdef") { return 401; }
        if (-f /work/purges.unavailable) { return 503; }
        if ($arg_after !~ "^(1[0-4])?$") { return 400; }
        default_type application/json;
        alias /work/purges-$arg_after.json;
    }
    location = /test-bucket/firmware/SLOW/1.0.0/firmware.bin { limit_rate 24k; }
    location / { error_page 404 =403 /403; }
    location = /403 { internal; return 403; }
}
EOF
chmod -R a+rX "$WORK"

docker network create "$NET" > /dev/null
docker run -d --name "$RUN-origin" --network "$NET" --network-alias origin.test \
    -v "$WORK:/work" -v "$WORK/origin.conf:/etc/nginx/conf.d/default.conf:ro" "$ORIGIN_IMAGE" > /dev/null
sleep 1
# 클러스터와 같게 루트 파일시스템을 읽기 전용으로, 쓰는 곳(conf.d, 캐시, /tmp)만 따로 둔다
docker run -d --name "$RUN-edge" --network "$NET" -p 127.0.0.1::8080 \
    --read-only --tmpfs /tmp --tmpfs /etc/nginx/conf.d:uid=101 --tmpfs /var/cache/nginx:uid=101 \
    -e EDGE_ID=edge-seoul -e EDGE_PATH=seoul \
    -e ORIGIN_ENDPOINT=https://origin.test -e ORIGIN_BUCKET=test-bucket -e ORIGIN_CA_FILE=/work/ca.crt -v "$WORK/ca.crt:/work/ca.crt:ro" \
    -e CDN_URL_SIGNING_KEY_ID="$KID" -e CDN_URL_SIGNING_SECRET="$SECRET" \
    -e CDN_URL_SIGNING_PREVIOUS_KEY_ID="$OLD_KID" -e CDN_URL_SIGNING_PREVIOUS_SECRET="$OLD_SECRET" \
    -e EDGE_BLOCKLIST_URL=https://origin.test/api/v1/internal/cdn/blocklist -e EDGE_BLOCKLIST_CA_FILE=/work/ca.crt \
    -e EDGE_PURGE_URL=https://origin.test/api/v1/internal/cdn/purges \
    -e CDN_EDGE_TOKEN="$EDGE_TOKEN" \
    "$IMAGE" > /dev/null
PORT="$(docker port "$RUN-edge" 8080 | head -n 1 | sed 's/.*://')" || fail "Edge 포트 확인"
BASE="http://127.0.0.1:$PORT"
for _ in $(seq 1 30); do
    curl -fs "$BASE/seoul/healthz" > /dev/null 2>&1 && break
    sleep 0.5
done

origin_hits() { grep -c " /test-bucket$1 " "$WORK/origin.log" 2> /dev/null || true; }
sign() { # sign <path> <expires> <secret>  (서버 SecureLinkSigner와 같은 식)
    printf '%s%s %s' "$2" "$1" "$3" | openssl md5 -binary | openssl base64 | tr '+/' '-_' | tr -d '='
}
url() { # url <edge> <path> <expires> [kid] [secret]
    local kid="${4:-$KID}" secret="${5:-$SECRET}"
    echo "$BASE/$1$2?md5=$(sign "$2" "$3" "$secret")&expires=$3&kid=$kid"
}
status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
wait_status() { # wait_status <기대 코드> <url>  (차단 목록은 5초마다 받으므로 12초까지 기다린다)
    for _ in $(seq 1 24); do
        [ "$(status "$2")" = "$1" ] && return 0
        sleep 0.5
    done
    return 1
}
header() { curl -s -D - -o /dev/null "${@:2}" | tr -d '\r' | sed -n "s/^$1: //Ip" | head -n 1; }

wait_purge_result() {
    local logs count
    for _ in $(seq 1 24); do
        logs="$(docker logs "$RUN-edge" 2>&1)"
        count="$(grep -Fc "\"event\":\"purge_sync\",\"edge_id\":\"edge-seoul\",\"result\":\"$1\"" <<<"$logs" || true)"
        [ "$count" -ge "${2:-1}" ] && return 0
        sleep 0.5
    done
    fail "퍼지 동기화 결과 $1 확인"
}

wait_purge_after() {
    for _ in $(seq 1 48); do
        grep -Fq "GET /api/v1/internal/cdn/purges?after=$1 " "$WORK/origin.log" && return 0
        sleep 0.25
    done
    fail "퍼지 서버 요청 after=$1 확인"
}

check_purged_download() { # check_purged_download <url> <새 파일 sha256>
    # 폴링 중 첫 MISS의 헤더와 본문을 같은 응답에서 확인한다. 주기 5초에 실행 여유 1초를 둔다.
    local cache_status got
    for _ in $(seq 1 24); do
        curl -fs -D "$WORK/purge.headers" -o "$WORK/purge.body" "$1" || fail "퍼지 후 다운로드 요청"
        cache_status="$(tr -d '\r' < "$WORK/purge.headers" | sed -n 's/^X-Cache-Status: //Ip')"
        if [ "$cache_status" = MISS ]; then
            got="$(sha256sum "$WORK/purge.body" | cut -d' ' -f1)"
            [ "$got" = "$2" ] || fail "퍼지 후 Origin의 새 파일"
            return 0
        fi
        sleep 0.25
    done
    fail "퍼지 후 MISS"
}

FUTURE=$(( $(date +%s) + 3600 ))

[ "$(status "$BASE/seoul/healthz")" = 200 ] || fail "healthz 200"
[ "$(header X-Edge-ID "$BASE/seoul/healthz")" = edge-seoul ] || fail "healthz X-Edge-ID"
ok "healthz 200, X-Edge-ID"

wait_purge_result http_503
grep -Fq 'GET /api/v1/internal/cdn/purges HTTP/' "$WORK/origin.log" || fail "첫 퍼지 조회에 after가 포함됨"
BOOT_URL="$(url seoul "$BOOT_FILE" "$FUTURE")"
[ "$(header X-Cache-Status "$BOOT_URL")" = BYPASS ] || fail "기동 퍼지 조회 실패 중 캐시 BYPASS"
[ "$(curl -fs "$BOOT_URL")" = '기동 중 펌웨어' ] || fail "기동 퍼지 조회 실패 중 다운로드"
[ "$(origin_hits "$BOOT_FILE")" = 2 ] || fail "시작 ID를 받기 전 두 요청 모두 Origin 조회"
rm "$WORK/purges.unavailable"
wait_purge_after 10
[ "$(header X-Cache-Status "$BOOT_URL")" = MISS ] || fail "시작 ID를 받기 전에는 저장하지 않음"
[ "$(header X-Cache-Status "$BOOT_URL")" = HIT ] || fail "시작 ID를 받은 뒤 캐시 HIT"
ok "기동 퍼지 API 장애 중 다운로드 BYPASS, 복구 후 서버 시작 ID부터 조회하고 캐시 사용"

U="$(url seoul "$FILE" "$FUTURE")"
[ "$(header X-Cache-Status "$U")" = MISS ] || fail "첫 요청 MISS"
got="$(curl -fs "$U" | sha256sum | cut -d' ' -f1)"
[ "$got" = "$WANT_SHA" ] || fail "받은 파일 sha256"
[ "$(header X-Cache-Status "$U")" = HIT ] || fail "다음 요청 HIT"
[ "$(origin_hits "$FILE")" = 1 ] || fail "Origin 요청 1번 (지금 $(origin_hits "$FILE"))"
ok "MISS → HIT, sha256 일치, Origin 1번"

U2="$(url seoul "$FILE" $((FUTURE + 60)))"
[ "$(header X-Cache-Status "$U2")" = HIT ] || fail "다른 expires도 같은 캐시"
ok "캐시 키에 쿼리 없음 (다른 서명 URL도 HIT)"

[ "$(curl -s -o /dev/null -w '%{http_code} %{size_download}' -H 'Range: bytes=0-99' "$U")" = "206 100" ] \
    || fail "Range 206"
ok "Range 요청 206"

FILE2=/firmware/MODEL-B/2.0.0/firmware.bin
mkdir -p "$WORK/root/test-bucket$(dirname "$FILE2")" && head -c 1048576 /dev/urandom > "$WORK/root/test-bucket$FILE2" && chmod -R a+rX "$WORK/root"
U3="$(url seoul "$FILE2" "$FUTURE")"
[ "$(curl -s -o /dev/null -w '%{http_code} %{size_download}' -H 'Range: bytes=10-19' "$U3")" = "206 10" ] \
    || fail "첫 요청이 Range여도 206"
[ "$(header X-Cache-Status "$U3")" = HIT ] || fail "Range로 시작해도 파일 전체를 캐시"
ok "첫 요청이 Range여도 파일 전체를 캐시"

[ "$(status "$(url seoul "$FILE" "$FUTURE" "$OLD_KID" "$OLD_SECRET")")" = 200 ] || fail "이전 kid 200"
ok "이전 kid로 서명한 URL 200"

BAD="$BASE/seoul$FILE?md5=AAAAAAAAAAAAAAAAAAAAAA&expires=$FUTURE&kid=$KID"
[ "$(status "$BAD")" = 403 ] || fail "서명 틀림 403"
ok "서명 틀림 403 (캐시 HIT여도)"

[ "$(status "$(url seoul "$FILE" "$FUTURE" v9 "$SECRET")")" = 403 ] || fail "모르는 kid 403"
ok "모르는 kid 403"

PAST=$(( $(date +%s) - 10 ))
[ "$(status "$(url seoul "$FILE" "$PAST")")" = 410 ] || fail "만료 410"
ok "만료 410"

[ "$(status -X POST "$U")" = 405 ] || fail "POST 405"
[ "$(status -I "$U")" = 200 ] || fail "HEAD 200"
ok "GET·HEAD만 받음"

MISSING=/firmware/MODEL-A/9.9.9/firmware.bin
[ "$(status "$(url seoul "$MISSING" "$FUTURE")")" = 404 ] || fail "없는 파일 404"
[ "$(status "$(url seoul "$MISSING" "$FUTURE")")" = 404 ] || fail "없는 파일 다시 404"
[ "$(origin_hits "$MISSING")" = 2 ] || fail "오류 응답은 캐시하지 않음"
ok "없는 파일 404 (Origin 403 → 404, 캐시 안 함)"

[ "$(status "$(url busan "$FILE" "$FUTURE")")" = 404 ] || fail "다른 Edge 경로 404"
[ "$(status "$BASE$FILE?md5=x&expires=$FUTURE&kid=$KID")" = 404 ] || fail "앞 경로 없음 404"
[ "$(status "$(url seoul-other "$FILE" "$FUTURE")")" = 404 ] || fail "/seoul-other 404"
ok "다른 앞 경로 404"

write_blocklist 2 "\"$FILE\""
wait_status 410 "$U" || fail "차단 목록의 경로 410"
[ "$(status "$BAD")" = 410 ] || fail "차단이 서명 확인보다 먼저"
[ "$(status "$U3")" = 200 ] || fail "목록에 없는 경로 200"
ok "차단 목록의 경로 410 (캐시 HIT여도, 서명 확인보다 먼저)"

echo 'not json' > "$WORK/blocklist.json"
sleep 6
[ "$(status "$U")" = 410 ] || fail "목록을 못 받으면 마지막 목록 유지"
ok "목록을 받지 못하면 마지막 목록 유지"

write_blocklist 3 ""
wait_status 200 "$U" || fail "목록에서 빠지면 다시 200"
ok "목록에서 빠지면 다시 200"

[ "$(header X-Cache-Status "$U")" = HIT ] || fail "퍼지 전 기존 파일 HIT"
printf '새 펌웨어\n' > "$WORK/replacement.bin"
PURGE_SHA="$(sha256sum "$WORK/replacement.bin" | cut -d' ' -f1)"
mv "$WORK/replacement.bin" "$WORK/root/test-bucket$FILE"
write_purges 10 11 "\"$FILE\""
check_purged_download "$U" "$PURGE_SHA"
[ "$(header X-Cache-Status "$U3")" = HIT ] || fail "퍼지 목록에 없는 파일은 HIT"
ok "퍼지 후 MISS, Origin의 새 파일, 다른 캐시 HIT"

FILE2_SHA="$(sha256sum "$WORK/root/test-bucket$FILE2" | cut -d' ' -f1)"
printf '복구 후 펌웨어\n' > "$WORK/replacement.bin"
RECOVERED_SHA="$(sha256sum "$WORK/replacement.bin" | cut -d' ' -f1)"
mv "$WORK/replacement.bin" "$WORK/root/test-bucket$FILE2"
touch "$WORK/purges.unavailable"
wait_purge_result http_503 2
[ "$(header X-Cache-Status "$U3")" = HIT ] || fail "퍼지 API 503 중 캐시 HIT"
[ "$(curl -fs "$U3" | sha256sum | cut -d' ' -f1)" = "$FILE2_SHA" ] || fail "퍼지 API 503 중 다운로드"
ok "퍼지 API 503 중에도 기존 파일 다운로드"

printf 'not json\n' > "$WORK/purges.next.json"
mv "$WORK/purges.next.json" "$WORK/purges-11.json"
rm "$WORK/purges.unavailable"
wait_purge_result invalid_body
[ "$(header X-Cache-Status "$U3")" = HIT ] || fail "잘못된 퍼지 JSON을 받은 뒤 캐시 HIT"
[ "$(curl -fs "$U3" | sha256sum | cut -d' ' -f1)" = "$FILE2_SHA" ] || fail "잘못된 퍼지 JSON을 받은 뒤 다운로드"
ok "잘못된 퍼지 JSON을 받은 뒤에도 기존 파일 다운로드"

# 밀린 경로는 after=11 요청에만 내려준다. 실패 중 ID가 바뀌었으면 기존 캐시가 남는다.
write_purges 11 12 "\"$FILE2\""
check_purged_download "$U3" "$RECOVERED_SHA"
ok "복구 후 같은 after로 밀린 퍼지 재시도, 새 파일 다운로드"

# 경로가 비었는데 ID가 전진하는 응답도 처리 위치를 바꾸면 안 된다.
write_purges 12 13 ""
wait_purge_result invalid_body 2
ok "경로 없는 응답이 ID를 전진시키면 거부"

# 퍼지 직전에 열린 Origin 파일이 퍼지 이후에 전송을 끝내도 새 요청은 옛 캐시 키를 쓰지 않는다.
mkdir -p "$WORK/root/test-bucket$(dirname "$SLOW_FILE")"
head -c 524288 /dev/urandom > "$WORK/root/test-bucket$SLOW_FILE"
SLOW_SHA="$(sha256sum "$WORK/root/test-bucket$SLOW_FILE" | cut -d' ' -f1)"
SLOW_URL="$(url seoul "$SLOW_FILE" "$FUTURE")"
curl -fsN --max-time 45 "$SLOW_URL" -o "$WORK/in-flight.body" &
SLOW_PID=$!
for _ in $(seq 1 40); do
    [ -s "$WORK/in-flight.body" ] && break
    sleep 0.25
done
[ -s "$WORK/in-flight.body" ] || fail "퍼지 전 Origin 다운로드 시작"
printf '진행 중 다운로드가 끝난 뒤 받을 새 펌웨어\n' > "$WORK/replacement.bin"
SLOW_NEW_SHA="$(sha256sum "$WORK/replacement.bin" | cut -d' ' -f1)"
mv "$WORK/replacement.bin" "$WORK/root/test-bucket$SLOW_FILE"
write_purges 12 13 "\"$SLOW_FILE\""
wait_purge_after 13
kill -0 "$SLOW_PID" 2>/dev/null || fail "퍼지 처리 전에 느린 다운로드가 완료됨"
wait "$SLOW_PID" || fail "퍼지 전부터 진행 중이던 다운로드"
[ "$(sha256sum "$WORK/in-flight.body" | cut -d' ' -f1)" = "$SLOW_SHA" ] || fail "진행 중이던 다운로드는 기존 Origin 파일"
check_purged_download "$SLOW_URL" "$SLOW_NEW_SHA"
[ "$(header X-Cache-Status "$SLOW_URL")" = HIT ] || fail "새 세대에 저장한 캐시 HIT"
ok "늦게 저장된 이전 Origin 응답을 건너뛰고 새 파일을 캐시"

# grep -q가 먼저 끝나면 앞 명령이 SIGPIPE로 실패하므로(pipefail) 로그를 먼저 받아 둔다
LOG="$(docker logs "$RUN-edge" 2>&1)"
grep -q '"status":410,"reason":"expired"' <<<"$LOG" || fail "로그 reason"
if grep -q 'md5=' <<<"$LOG"; then fail "로그에 서명 쿼리가 남음"; fi
grep -q '"cache":"HIT"' <<<"$LOG" || fail "로그 cache"
grep -q '"status":410,"reason":"revoked"' <<<"$LOG" || fail "로그 차단 reason"
grep -q '"event":"blocklist_sync","edge_id":"edge-seoul","result":"invalid_body"' <<<"$LOG" || fail "로그 목록 동기화 실패"
if grep -q "$EDGE_TOKEN" <<<"$LOG"; then fail "로그에 Edge 토큰이 남음"; fi
ok "JSON 로그 (reason, cache, 목록 동기화), 서명 쿼리·토큰 없음"

# path는 내부 이동(/__origin) 뒤에도 요청 경로 그대로 (#8)
grep -Eq "\"path\":\"/seoul$FILE\",[^}]*\"status\":200,[^}]*\"cache\":\"MISS\"" <<<"$LOG" || fail "로그 path (200 MISS)"
grep -Eq "\"path\":\"/seoul$FILE\",[^}]*\"status\":200,[^}]*\"cache\":\"HIT\"" <<<"$LOG" || fail "로그 path (200 HIT)"
grep -Eq "\"path\":\"/seoul$FILE\",[^}]*\"status\":403,\"reason\":\"signature\"" <<<"$LOG" || fail "로그 path (403)"
grep -Eq "\"path\":\"/seoul$MISSING\",[^}]*\"status\":404,\"reason\":\"origin_not_found\"" <<<"$LOG" || fail "로그 path (404 origin_not_found)"
if grep -q '/__origin' <<<"$LOG"; then fail "로그에 /__origin이 남음"; fi
ok "로그 path는 요청 경로 (200 MISS·HIT, 403, 404), /__origin 없음"

[ "$(docker exec "$RUN-edge" wget -qO- http://127.0.0.1:8081/stub_status | head -n 1 | cut -d: -f1)" = "Active connections" ] \
    || fail "stub_status"
[ "$(status "$BASE/stub_status")" = 404 ] || fail "stub_status 밖에서 404"
ok "stub_status는 파드 안에서만"

# 조각 캐시: 같은 Edge의 파드 3개가 한 이름으로 서로를 찾는다.
# 쿠버네티스의 headless Service처럼 SRV 레코드(_peer._tcp.<이름>)와 파드마다 다른 이름을 주는 DNS를 띄운다
mkdir -p "$WORK/root/test-bucket$(dirname "$MULTI_FILE")" "$WORK/dns"
head -c 26214400 /dev/urandom > "$WORK/root/test-bucket$MULTI_FILE"
MULTI_SHA="$(sha256sum "$WORK/root/test-bucket$MULTI_FILE" | cut -d' ' -f1)"
MULTI_SLICES=3
cat > "$WORK/dns/Corefile" <<'EOF'
edge-peers.test {
    file /dns/zone {
        reload 1s
    }
    errors
}
EOF
write_zone() { # write_zone <serial> [파드 IP...]
    local serial="$1" ip
    shift
    {
        echo "\$ORIGIN edge-peers.test."
        echo "@ 1 IN SOA ns admin $serial 60 60 60 1"
        echo "@ 1 IN NS ns"
        echo "ns 1 IN A 127.0.0.1"
        for ip in "$@"; do
            echo "_peer._tcp 1 IN SRV 0 0 8082 ${ip//./-}"
            echo "${ip//./-} 1 IN A $ip"
        done
    } > "$WORK/dns/zone.new"
    mv "$WORK/dns/zone.new" "$WORK/dns/zone"
}
write_zone 1
chmod -R a+rX "$WORK/root" "$WORK/dns"
docker run -d --name "$RUN-dns" --network "$NET" -v "$WORK/dns:/dns:ro" "$DNS_IMAGE" -conf /dns/Corefile > /dev/null
DNS_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$RUN-dns")"
for i in 1 2 3; do
    docker run -d --name "$RUN-peer-$i" --hostname "peer-$i" --network "$NET" --dns "$DNS_IP" \
        -p 127.0.0.1::8080 \
        --read-only --tmpfs /tmp --tmpfs /etc/nginx/conf.d:uid=101 --tmpfs /var/cache/nginx:uid=101 \
        -e EDGE_ID=edge-seoul -e EDGE_PATH=seoul -e EDGE_PEER_HOST=edge-peers.test -e SLICE_SIZE=10m \
        -e ORIGIN_ENDPOINT=https://origin.test -e ORIGIN_BUCKET=test-bucket -e ORIGIN_CA_FILE=/work/ca.crt -v "$WORK/ca.crt:/work/ca.crt:ro" \
        -e CDN_URL_SIGNING_KEY_ID="$KID" -e CDN_URL_SIGNING_SECRET="$SECRET" \
        -e EDGE_BLOCKLIST_URL=https://origin.test/api/v1/internal/cdn/blocklist -e EDGE_BLOCKLIST_CA_FILE=/work/ca.crt \
        -e EDGE_PURGE_URL=https://origin.test/api/v1/internal/cdn/purges \
        -e CDN_EDGE_TOKEN="$EDGE_TOKEN" \
        "$IMAGE" > /dev/null
done
peer_base() { echo "http://127.0.0.1:$(docker port "$RUN-peer-$1" 8080 | head -n 1 | sed 's/.*://')"; }
peer_ip() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$RUN-peer-$1"; }
peer_url() { # peer_url <파드 번호> <path>
    echo "$(peer_base "$1")/seoul$2?md5=$(sign "$2" "$FUTURE" "$SECRET")&expires=$FUTURE&kid=$KID"
}
peer_log() { docker logs "$RUN-peer-$1" 2>&1; }
# 조각 캐시 블록이 Origin에서 받아 온 조각 수 (파드 하나)
peer_misses() { peer_log "$1" | grep -c "\"block\":\"peer\".*\"path\":\"$2\".*\"cache\":\"MISS\"" || true; }
# 파드마다 시작 퍼지 ID를 받을 때까지 기다린다 (그 전에는 캐시를 쓰지 않음)
for i in 1 2 3; do
    for _ in $(seq 1 60); do
        [ "$(peer_log "$i" | grep -c '"event":"purge_sync".*"result":"ok"')" -ge 1 ] && break
        sleep 0.5
    done
    [ "$(status "$(peer_base "$i")/seoul/healthz")" = 200 ] || fail "조각 캐시 파드 $i healthz"
done

# 아직 DNS에 파드가 없다 (막 뜬 파드는 Ready 전이라 Service에 없음). 이때는 자기 조각 캐시 블록으로 받는다
[ "$(header X-Cache-Pod "$(peer_url 1 "$FILE")")" = peer-1 ] || fail "다른 파드를 찾기 전에는 자기 캐시로 응답"
[ "$(status "$(peer_url 1 "$FILE")")" = 200 ] || fail "다른 파드를 찾기 전 다운로드"
ok "다른 파드를 찾기 전에는 자기 조각 캐시로 응답"

write_zone 2 "$(peer_ip 1)" "$(peer_ip 2)" "$(peer_ip 3)"
# nginx는 "없는 이름" 응답을 resolver valid(30초) 동안 기억하므로 그만큼 기다린다
for i in 1 2 3; do
    for _ in $(seq 1 180); do
        grep -q '"event":"peer_probe".*"result":"ok"' <<<"$(peer_log "$i")" && break
        sleep 0.5
    done
    grep -q '"event":"peer_probe".*"result":"ok"' <<<"$(peer_log "$i")" || fail "파드 $i가 다른 파드를 찾음"
done
# 세 파드가 모두 같은 파드 목록을 가질 때까지 (DNS 응답을 받은 시점이 파드마다 다르다)
sleep 3

HITS_BEFORE="$(origin_hits "$MULTI_FILE")"
got="$(curl -fs "$(peer_url 1 "$MULTI_FILE")" | sha256sum | cut -d' ' -f1)"
[ "$got" = "$MULTI_SHA" ] || fail "조각으로 나눠 받은 파일 sha256"
[ "$(( $(origin_hits "$MULTI_FILE") - HITS_BEFORE ))" = "$MULTI_SLICES" ] \
    || fail "25MB 파일의 Origin 요청이 조각 수와 같음 (지금 $(( $(origin_hits "$MULTI_FILE") - HITS_BEFORE )))"
ok "25MB 파일을 조각 3개로 받음, sha256 일치, Origin 요청 3번"

for i in 2 3 1; do
    got="$(curl -fs "$(peer_url "$i" "$MULTI_FILE")" | sha256sum | cut -d' ' -f1)"
    [ "$got" = "$MULTI_SHA" ] || fail "파드 $i로 받은 파일 sha256"
done
[ "$(( $(origin_hits "$MULTI_FILE") - HITS_BEFORE ))" = "$MULTI_SLICES" ] || fail "다른 파드로 받아도 Origin 요청이 늘지 않음"
total=0
for i in 1 2 3; do total=$(( total + $(peer_misses "$i" "$MULTI_FILE") )); done
[ "$total" = "$MULTI_SLICES" ] || fail "조각마다 한 파드만 저장 (MISS 합계 $total)"
ok "어느 파드로 받아도 sha256 일치, 조각은 담당 파드 한 곳만 Origin에서 받음"

# 조각 경계를 걸친 Range (이어받기). 두 조각에서 잘라 붙인 내용이 원본과 같아야 한다
RANGE_START=$(( SLICE_BYTES - 10 ))
want="$(dd if="$WORK/root/test-bucket$MULTI_FILE" bs=1 skip="$RANGE_START" count=20 2> /dev/null | sha256sum | cut -d' ' -f1)"
curl -s -o "$WORK/range.body" -w '%{http_code}' -H "Range: bytes=$RANGE_START-$(( RANGE_START + 19 ))" "$(peer_url 2 "$MULTI_FILE")" > "$WORK/range.code"
[ "$(cat "$WORK/range.code")" = 206 ] || fail "조각 경계 Range 206"
[ "$(sha256sum "$WORK/range.body" | cut -d' ' -f1)" = "$want" ] || fail "조각 경계 Range 내용"
[ "$(curl -s -o /dev/null -w '%{http_code} %{size_download}' -H "Range: bytes=$(( SLICE_BYTES * 2 ))-" "$(peer_url 3 "$MULTI_FILE")")" = "206 5242880" ] \
    || fail "마지막 조각부터 끝까지 Range"
[ "$(( $(origin_hits "$MULTI_FILE") - HITS_BEFORE ))" = "$MULTI_SLICES" ] || fail "Range 요청도 저장된 조각을 씀"
ok "조각 경계를 걸친 Range 206, 내용 일치, 저장된 조각 사용"

[ -n "$(header X-Cache-Pod "$(peer_url 1 "$MULTI_FILE")")" ] || fail "X-Cache-Pod 응답 머리"
[ "$(header X-Edge-ID "$(peer_url 1 "$MULTI_FILE")")" = edge-seoul ] || fail "조각 캐시를 거친 응답의 X-Edge-ID"
[ "$(curl -s -D - -o /dev/null "$(peer_url 1 "$MULTI_FILE")" | grep -ci '^X-Edge-ID:')" = 1 ] || fail "X-Edge-ID는 한 번만"
PEER_LOG="$(peer_log 1; peer_log 2; peer_log 3)"
grep -q "\"block\":\"peer\".*\"path\":\"$MULTI_FILE\".*\"slice_range\":\"bytes=10485760-20971519\"" <<<"$PEER_LOG" || fail "로그 slice_range"
grep -q "\"block\":\"edge\".*\"path\":\"/seoul$MULTI_FILE\".*\"status\":200" <<<"$PEER_LOG" || fail "로그 block edge"
if grep -q 'md5=' <<<"$PEER_LOG"; then fail "조각 캐시 로그에 서명 쿼리가 남음"; fi
[ "$(status "$(peer_base 1)$MULTI_FILE")" = 404 ] || fail "8080으로는 조각 캐시 경로가 열리지 않음"
ok "X-Cache-Pod, X-Edge-ID 한 번, 로그 block·slice_range"

# 파드 하나를 끈다. 그 파드 몫의 조각만 다른 파드가 Origin에서 다시 받는다
LOST="$(peer_misses 3 "$MULTI_FILE")"
docker rm -f "$RUN-peer-3" > /dev/null
got="$(curl -fs --max-time 30 "$(peer_url 1 "$MULTI_FILE")" | sha256sum | cut -d' ' -f1)"
[ "$got" = "$MULTI_SHA" ] || fail "파드 하나를 끈 뒤 받은 파일 sha256"
got="$(curl -fs --max-time 30 "$(peer_url 2 "$MULTI_FILE")" | sha256sum | cut -d' ' -f1)"
[ "$got" = "$MULTI_SHA" ] || fail "파드 하나를 끈 뒤 다른 파드로 받은 파일 sha256"
[ "$(( $(origin_hits "$MULTI_FILE") - HITS_BEFORE ))" = "$(( MULTI_SLICES + LOST ))" ] \
    || fail "꺼진 파드 몫($LOST개)만 Origin에서 다시 받음 (지금 $(( $(origin_hits "$MULTI_FILE") - HITS_BEFORE )))"
ok "파드 하나를 꺼도 다운로드 성공, 그 파드 몫의 조각 ${LOST}개만 Origin에서 다시 받음"

# 퍼지: 남은 두 파드가 모두 목록을 처리한 뒤에는 모든 조각을 Origin에서 새로 받는다
head -c 26214400 /dev/urandom > "$WORK/replacement.bin"
MULTI_NEW_SHA="$(sha256sum "$WORK/replacement.bin" | cut -d' ' -f1)"
chmod a+r "$WORK/replacement.bin"
mv "$WORK/replacement.bin" "$WORK/root/test-bucket$MULTI_FILE"
write_purges 13 14 "\"$MULTI_FILE\""
# 두 파드가 after=14로 묻기 시작했으면 이 퍼지를 처리한 것이다 (파드마다 5초 주기가 어긋나 있다)
for _ in $(seq 1 60); do
    done_pods=0
    for i in 1 2; do
        grep -q "^$(peer_ip "$i") .*GET /api/v1/internal/cdn/purges?after=14 " "$WORK/origin.log" && done_pods=$(( done_pods + 1 ))
    done
    [ "$done_pods" = 2 ] && break
    sleep 0.5
done
[ "$done_pods" = 2 ] || fail "두 파드가 퍼지를 처리함"
grep -q '"event":"purge_sync".*"result":"ok","removed":2' <<<"$(peer_log 1)" || fail "파드 1이 맡은 조각 파일 2개를 지움"
HITS_BEFORE="$(origin_hits "$MULTI_FILE")"
got="$(curl -fs "$(peer_url 1 "$MULTI_FILE")" | sha256sum | cut -d' ' -f1)"
[ "$got" = "$MULTI_NEW_SHA" ] || fail "퍼지 후 새 파일 sha256"
[ "$(( $(origin_hits "$MULTI_FILE") - HITS_BEFORE ))" = "$MULTI_SLICES" ] || fail "퍼지 후 모든 조각 MISS"
got="$(curl -fs "$(peer_url 2 "$MULTI_FILE")" | sha256sum | cut -d' ' -f1)"
[ "$got" = "$MULTI_NEW_SHA" ] || fail "퍼지 후 다른 파드로 받은 파일 sha256"
[ "$(( $(origin_hits "$MULTI_FILE") - HITS_BEFORE ))" = "$MULTI_SLICES" ] || fail "퍼지 후 다시 저장된 조각 사용"
ok "퍼지 후 모든 조각을 Origin에서 새로 받고 조각 파일 삭제"

# 기동 검사 시험: 하나만 틀리게 넣어 그 값 때문에 뜨지 않는지 본다. 먼저 모두 맞는 값으로 뜨는지 확인한다
starts() {
    docker run --rm --network "$NET" -e EDGE_ID=edge-seoul -e EDGE_PATH=seoul -e ORIGIN_ENDPOINT=https://origin.test \
        -e ORIGIN_BUCKET=test-bucket \
        -e EDGE_BLOCKLIST_URL=https://origin.test/api/v1/internal/cdn/blocklist \
        -e EDGE_PURGE_URL=https://origin.test/api/v1/internal/cdn/purges -e CDN_URL_SIGNING_KEY_ID="$KID" "$@" \
        "$IMAGE" nginx -t > /dev/null 2>&1
}
starts -e CDN_URL_SIGNING_SECRET="$SECRET" -e CDN_EDGE_TOKEN="$EDGE_TOKEN" || fail "맞는 값으로 뜨지 않음"
if starts -e CDN_URL_SIGNING_SECRET=short -e CDN_EDGE_TOKEN="$EDGE_TOKEN"; then fail "짧은 비밀값으로 뜸"; fi
if starts -e CDN_URL_SIGNING_SECRET="$SECRET"; then fail "Edge 토큰 없이 뜸"; fi
ok "짧은 비밀값이나 Edge 토큰이 없으면 뜨지 않음"
if starts -e CDN_URL_SIGNING_SECRET="$SECRET" -e CDN_EDGE_TOKEN="$EDGE_TOKEN" -e EDGE_PURGE_URL=; then
    fail "퍼지 URL 없이 뜸"
fi
if starts -e CDN_URL_SIGNING_SECRET="$SECRET" -e CDN_EDGE_TOKEN="$EDGE_TOKEN" \
    -e EDGE_PURGE_URL=http://origin.test/api/v1/internal/cdn/purges; then
    fail "HTTP 퍼지 URL로 뜸"
fi
ok "퍼지 URL이 없거나 HTTPS가 아니면 뜨지 않음"
starts -e CDN_URL_SIGNING_SECRET="$SECRET" -e CDN_EDGE_TOKEN="$EDGE_TOKEN" -e SLICE_SIZE=5m -e EDGE_PEER_HOST=edge-peers.test \
    || fail "조각 크기와 피어 이름을 준 값으로 뜨지 않음"
for bad in SLICE_SIZE=10 SLICE_SIZE=512k SLICE_SIZE=0m 'EDGE_PEER_HOST=edge peers' EDGE_PEER_HOST=http://edge-peers; do
    if starts -e CDN_URL_SIGNING_SECRET="$SECRET" -e CDN_EDGE_TOKEN="$EDGE_TOKEN" -e "$bad"; then fail "$bad 로 뜸"; fi
done
ok "조각 크기나 피어 이름 형식이 틀리면 뜨지 않음"

echo "통과 ${PASS}개"
