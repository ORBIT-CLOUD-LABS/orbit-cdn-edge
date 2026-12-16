#!/usr/bin/env bash
# Edge 이미지 통합 시험. 이미지를 띄우고 가짜 Origin(TLS nginx, S3처럼 없는 객체에 403)에 붙여 다운로드 동작을 확인한다.
#   사용: tests/run.sh [이미지]   (기본 orbit-cdn-edge:test, 없으면 먼저 docker build)
# 필요: docker, openssl, curl, sha256sum
set -euo pipefail

IMAGE="${1:-orbit-cdn-edge:test}"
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
PASS=0

cleanup() {
    docker rm -f "$RUN-edge" "$RUN-origin" > /dev/null 2>&1 || true
    docker network rm "$NET" > /dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; echo "--- edge log ---" >&2; docker logs "$RUN-edge" 2>&1 | tail -n 30 >&2 || true; exit 1; }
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
        if ($arg_after !~ "^(1[0-3])?$") { return 400; }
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

echo "통과 ${PASS}개"
