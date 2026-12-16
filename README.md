# orbit-cdn-edge

ORBIT CDN Edge 이미지. 공식 nginx(stable)에 Edge 설정을 넣은 이미지로, CDN-Main·Sub 클러스터에 Edge(서울·대전·부산)마다 Deployment 하나로 뜬다.
차량은 OTA 서버가 준 서명 URL로 `https://cdn.orbit-labs.space/<edge>/firmware/...`를 받는다.

## 요청 처리

| 경로 | 응답 |
| --- | --- |
| `/<EDGE_PATH>/healthz` | `200`. OTA 서버 헬스체크와 Pod readiness |
| `/<EDGE_PATH>/firmware/...` | 아래 순서로 처리 |
| 그 밖 | `404` |

1. GET·HEAD가 아니면 `405`
2. 서버 차단 목록에 있는 경로면 `410` (`reason: revoked`). 캐시 HIT여도, 서명이 틀려도 막는다
3. `kid`를 모르면 `403` (`unknown_kid`)
4. 서명이 틀리면 `403` (`signature`), 만료면 `410` (`expired`). 서명은 서버 `SecureLinkSigner`와 같은 `base64url(MD5("{expires}{path} {secret}"))`, `path`는 앞 경로를 뺀 `/firmware/...`
5. 요청을 조각(`SLICE_SIZE`, 기본 10MB)으로 나눠 조각마다 담당 파드의 조각 캐시에서 받아 이어 붙인다 (아래 "조각 캐시")
6. Origin이 403·404면 `404` (`origin_not_found`). 오류 응답은 캐시하지 않는다

모든 응답에 `X-Edge-ID`, 캐시를 거친 응답에 `X-Cache-Status`(`HIT`, `MISS`, `EXPIRED` 등)와 `X-Cache-Pod`(조각을 준 파드)를 붙인다. 두 값은 첫 조각의 값이다.

## 조각 캐시

같은 Edge의 파드들이 캐시를 나눠 가진다. 파일을 조각으로 나누고 조각마다 담당 파드를 하나 정해, Origin에서는 조각마다 한 번만 받고 한 파일의 요청은 여러 파드로 흩어진다.

nginx 한 프로세스에 블록이 둘 있고, 모든 파드가 두 역할을 같이 한다.

| 블록 | 포트 | 하는 일 |
| --- | --- | --- |
| 앞 블록 | 8080 | 서명·만료·차단 확인. 요청을 조각 요청으로 나누고(`slice`), 조각마다 `hash <경로><조각 범위> consistent`로 담당 파드를 골라 넘긴다. 캐시하지 않는다 |
| 조각 캐시 블록 | 8082 | 자기 몫의 조각만 저장한다. 없으면 Origin에 `Range`로 그 조각만 받아 저장한다. 캐시 키는 경로·캐시 세대·조각 범위다 |

- 파드 찾기: `EDGE_PEER_HOST`(Edge마다 둔 headless Service 이름)의 SRV 레코드 `_peer._tcp.<이름>`을 따라간다. 그래서 headless Service의 포트 이름이 `peer`여야 한다. A 레코드로 받으면 nginx가 한 이름의 주소들을 해시가 아니라 돌아가며 골라 파드마다 담당이 달라진다. SRV로 받으면 파드마다 이름이 달라 어느 파드에서 계산해도 담당이 같다.
- 파드 목록은 DNS 응답을 30초 동안 쓴다(`resolver valid=30s`). 파드가 늘거나 줄면 최대 30초 동안 파드마다 목록이 달라, 그동안 일부 조각을 Origin에서 한 번 더 받을 수 있다.
- 담당 파드가 죽었으면 1초 안에 다음 파드로 넘기고(`proxy_next_upstream error timeout`), 그 파드가 Origin에서 조각을 다시 받는다.
- 다른 파드를 아직 찾지 못했으면 자기 조각 캐시 블록으로 받는다. 막 뜬 파드는 Ready가 되어야 DNS에 나오므로, Edge에 파드가 하나뿐일 때 처음 최대 30초가 그렇다. 찾았는지는 3초마다 확인한다.
- `EDGE_PEER_HOST`가 비어 있으면 자기 캐시만 쓴다 (로컬 실행·시험).
- 8082는 Service·Ingress에 내놓지 않는다. 서명·차단 검사가 앞 블록에만 있다.
- 조각마다 Origin 응답의 `ETag`가 같아야 한다. 퍼지 직후 파드마다 처리 시점이 달라(주기 5초) 옛 조각과 새 조각이 섞이면 nginx가 그 응답을 중간에 끊고, 차량이 다시 받는다.

## 다운로드 차단

- `nginx/njs/edge.js`가 5초마다 서버의 `GET /api/v1/internal/cdn/blocklist`를 `X-Cdn-Token` 헤더로 부른다.
- 서버는 배포 중(ACTIVE)인 캠페인이 하나도 없는 파일의 경로를 준다. 캠페인을 멈추면 5초 안에 그 파일이 `410`이 되고, 재개하면 다시 받을 수 있다.
- 목록은 Pod 공유 메모리에 경로별로 두고, 다운로드 요청은 공유 메모리만 본다.
- 서버를 부르지 못하거나 응답이 틀리면 마지막으로 받은 목록을 그대로 쓴다. Pod가 막 떠서 아직 목록을 받지 못했으면 아무것도 막지 않는다.

## 캐시 퍼지

- 각 Pod는 새 캐시 세대로 시작하고 `EDGE_PURGE_URL`을 `after` 없이 호출해 서버의 시작 `lastId`를 받는다. 이 값이 공유 메모리에 저장되기 전에는 Origin에서 다운로드를 제공하며 캐시를 읽거나 저장하지 않는다 (`X-Cache-Status: BYPASS`). 이후 5초마다 `?after=<id>`를 붙여 새 기록을 조회한다. 모든 퍼지 목록 요청에는 `X-Cdn-Token`을 보낸다.
- 응답의 `paths`마다 그 경로의 조각 파일을 모두 지우고 새 캐시 키를 사용한다. 퍼지 전에 이미 시작된 다운로드가 나중에 파일을 저장해도 이후 요청은 새 키로 조회하며, 캐시가 비어 있으면 `MISS`로 Origin에서 받아 온다. 이전 키에 남은 파일은 NGINX 캐시 관리자가 정리한다.
- 같은 경로를 다시 받았을 때 파일이 이미 없으면 넘어간다. API 호출·응답 검증·파일 삭제가 실패하면 다음 주기에 재시도한다. 시작 ID를 받기 전에는 `after` 없이 다시 호출하고, 이후에는 마지막으로 처리한 `after`를 유지한다. 퍼지 API에 장애가 발생해도 Edge는 다운로드 요청을 계속 처리한다.

## 환경 변수

| 이름 | 필수 | 기본값 | 설명 |
| --- | --- | --- | --- |
| `EDGE_ID` | O | | 서버 `orbit.cdn.edges[].id` (예: `edge-seoul`) |
| `EDGE_PATH` | O | | 서버 `base-url` 끝 경로 (예: `seoul`) |
| `ORIGIN_ENDPOINT` | O | | S3 인터페이스 엔드포인트 주소 `https://호스트[:포트]`. 서버와 같은 값 (Vault `secret/orbit/k3s/orbit-server`) |
| `ORIGIN_BUCKET` | O | | 펌웨어 버킷. path-style `/<버킷>/firmware/...`로 읽는다 (서버 forcePathStyle과 같음) |
| `ORIGIN_CA_FILE` | | 시스템 CA | Origin 인증서 검증용 CA |
| `CDN_URL_SIGNING_KEY_ID`, `CDN_URL_SIGNING_SECRET` | O | | 서버와 같은 값 (Vault `secret/orbit/k3s/cdn-url-signing`) |
| `CDN_URL_SIGNING_PREVIOUS_KEY_ID`, `CDN_URL_SIGNING_PREVIOUS_SECRET` | | 비어 있음 | 비밀값 교체 중에만. 앞 키로 서명한 URL이 모두 만료되면 비운다 |
| `EDGE_BLOCKLIST_URL` | O | | 서버 차단 목록 주소 `https://…/api/v1/internal/cdn/blocklist` |
| `EDGE_PURGE_URL` | O | | 서버 퍼지 목록 HTTPS 주소 `https://…/api/v1/internal/cdn/purges` |
| `CDN_EDGE_TOKEN` | O | | 차단·퍼지 목록 요청에 쓰는 토큰, 32자 이상. 서버와 같은 값 (Vault `secret/orbit/k3s/cdn-edge`) |
| `EDGE_BLOCKLIST_CA_FILE` | | 시스템 CA | 차단·퍼지 목록 서버의 인증서 검증용 CA |
| `EDGE_RESOLVER` | | `/etc/resolv.conf` 첫 nameserver | 차단·퍼지 목록 주소의 이름을 풀 DNS 서버(IPv4) |
| `EDGE_PEER_HOST` | | 비어 있음 | 같은 Edge의 파드를 찾을 headless Service 이름 (예: `edge-seoul-peers.cdn.svc.cluster.local`). 포트 이름은 `peer`(8082) |
| `SLICE_SIZE` | | `10m` | 조각 크기 (`<숫자>k` 또는 `<숫자>m`, 1m 이상). 같은 Edge의 파드는 모두 같은 값이어야 한다 |
| `CACHE_MAX_SIZE` | | `20g` | Pod 캐시 최대 크기. Pod `ephemeral-storage`·emptyDir `sizeLimit`보다 작게 |
| `CACHE_INACTIVE` | | `7d` | 이 기간 요청이 없으면 캐시에서 지운다 |
| `CACHE_VALID` | | `7d` | `200`·`206` 응답을 캐시하는 기간 |

필수 값이 없거나 기동 검사에서 형식 오류를 발견하면 컨테이너가 뜨지 않는다 (`docker-entrypoint.d/05-orbit-edge-env.envsh`).

## 관측

- 접근 로그: 표준 출력에 JSON 한 줄. 차량 요청은 `block: edge` 한 줄, 조각 요청은 조각을 준 파드에 `block: peer` 한 줄이 남는다. 요청 수·응답 코드는 `block: edge` 줄로 센다. `edge_id`, `block`, `pod`, `path`(차량이 요청한 경로 `/<EDGE_PATH>/firmware/...`, 캐시·Origin으로 넘어간 요청도 같음), `kid`, `range`, `slice_range`(peer 줄의 조각 범위), `status`, `reason`, `cache`, `cache_pod`, `upstream_addr`, `upstream_status`, `upstream_response_time`, `request_time`, `bytes`. 서명 쿼리(`md5`, `expires`)는 남기지 않는다. edge 줄의 `cache`·`cache_pod`·`upstream_addr`는 첫 조각의 값이다.
- 파드 찾기: 표준 오류에 `{"event":"peer_probe","result":"ok"|"unreachable"}`. 상태가 바뀔 때만 남긴다. `unreachable`인 동안은 3초마다 nginx의 `no live upstreams` 오류 줄도 남는다.
- 차단 목록 동기화: 표준 오류에 `{"event":"blocklist_sync","edge_id":…,"result":…}`. 목록이 바뀌었을 때(`updated`, `blocklist_version`, `added`, `removed`), 처음 받았을 때, 실패 상태가 바뀌었을 때(`fetch_failed`, `http_<코드>`, `invalid_body`)만 남긴다.
- 퍼지 동기화는 표준 오류에 `purge_sync` 이벤트를 남긴다. `edge_id`, `result`, 실제 삭제 건수 `removed`를 기록한다. 파일을 지웠거나 동기화 상태가 바뀌었을 때 기록한다. `result`는 `ok`, `fetch_failed`, `http_<코드>`, `invalid_body`, `unlink_failed`, `store_failed`, `config_failed` 중 하나다.
- 지표: `127.0.0.1:8081/stub_status`. 같은 Pod의 nginx-prometheus-exporter가 읽는다.

## 시험

```bash
docker build -t orbit-cdn-edge:test .
tests/run.sh orbit-cdn-edge:test
```

가짜 Origin(TLS nginx, 차단·퍼지 목록도 제공)을 띄워 다운로드, 캐시, 서명, 차단·해제, 로그, stub_status, 기동 검사를 확인한다. 퍼지 시험은 기동 중 API 장애에도 Origin에서 다운로드할 수 있는지, 복구 후 서버가 준 ID부터 새 기록을 조회하는지, 퍼지한 파일이 `MISS`로 전환되어 새 본문을 받는지 확인한다. 잘못된 응답에서는 처리 ID를 유지하는지, 퍼지 전에 시작한 느린 응답이 뒤늦게 완료되어도 이후 요청이 새 파일을 받는지도 확인한다.

조각 캐시 시험은 Edge 컨테이너 3개와 SRV 레코드를 주는 DNS(CoreDNS)를 띄운다. 25MB 파일의 Origin 요청이 조각 수(3)와 같은지, 어느 파드로 받아도 SHA-256이 같은지, 조각 경계를 걸친 Range가 206인지, 파드 하나를 꺼도 받아지고 그 파드 몫만 다시 받는지, 퍼지 뒤 모든 조각을 새로 받는지 확인한다.

## 배포

orbit-server와 같다. `task/*` → `develop` → `main` PR. main 머지마다 `ghcr.io/orbit-cloud-labs/orbit-cdn-edge:sha-<7자리>`를 올리고,
`release:patch|minor|major` 라벨이 있으면 버전 태그를 붙인 뒤 orbit-gitops `cdn/base/kustomization.yaml`을 바꾸는 배포 PR(`release/orbit-cdn-edge-<버전>`)을 연다.
Manifest Checks를 통과하면 orbit-gitops 워크플로가 머지하고 Argo CD가 CDN Main·Sub에 배포한다.
퍼지 API를 지원하는 서버를 먼저 배포한다. `orbit-gitops`에서 `EDGE_PURGE_URL`을 새 이미지보다 먼저 또는 같은 롤아웃에 반영한다. URL이 빠져 있으면 새 Edge Pod의 기동 검사가 실패한다.
