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
5. 캐시 키는 `/firmware/...`(쿼리 없음). HIT면 바로, MISS면 Origin(S3 VPCE)에서 받아 저장한 뒤 준다
6. Origin이 403·404면 `404` (`origin_not_found`). 오류 응답은 캐시하지 않는다

모든 응답에 `X-Edge-ID`, 캐시를 거친 응답에 `X-Cache-Status`(`HIT`, `MISS`, `EXPIRED` 등)를 붙인다.

## 다운로드 차단

- `nginx/njs/edge.js`가 5초마다 서버의 `GET /api/v1/internal/cdn/blocklist`를 `X-Cdn-Token` 헤더로 부른다.
- 서버는 배포 중(ACTIVE)인 캠페인이 하나도 없는 파일의 경로를 준다. 캠페인을 멈추면 5초 안에 그 파일이 `410`이 되고, 재개하면 다시 받을 수 있다.
- 목록은 Pod 공유 메모리에 경로별로 두고, 다운로드 요청은 공유 메모리만 본다.
- 서버를 부르지 못하거나 응답이 틀리면 마지막으로 받은 목록을 그대로 쓴다. Pod가 막 떠서 아직 목록을 받지 못했으면 아무것도 막지 않는다.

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
| `CDN_EDGE_TOKEN` | O | | 차단 목록을 부를 때 보내는 토큰, 32자 이상. 서버와 같은 값 (Vault `secret/orbit/k3s/cdn-edge`) |
| `EDGE_BLOCKLIST_CA_FILE` | | 시스템 CA | 서버 인증서 검증용 CA |
| `EDGE_RESOLVER` | | `/etc/resolv.conf` 첫 nameserver | 차단 목록 주소의 이름을 풀 DNS 서버(IPv4) |
| `CACHE_MAX_SIZE` | | `20g` | Pod 캐시 최대 크기. Pod `ephemeral-storage`·emptyDir `sizeLimit`보다 작게 |
| `CACHE_INACTIVE` | | `7d` | 이 기간 요청이 없으면 캐시에서 지운다 |
| `CACHE_VALID` | | `7d` | `200` 응답을 캐시하는 기간 |

값이 없거나 형식이 틀리면 컨테이너가 뜨지 않는다 (`docker-entrypoint.d/05-orbit-edge-env.envsh`).

## 관측

- 접근 로그: 표준 출력에 JSON 한 줄. `edge_id`, `pod`, `path`(차량이 요청한 경로 `/<EDGE_PATH>/firmware/...`, 캐시·Origin으로 넘어간 요청도 같음), `kid`, `range`, `status`, `reason`, `cache`, `upstream_status`, `upstream_response_time`, `request_time`, `bytes`. 서명 쿼리(`md5`, `expires`)는 남기지 않는다.
- 차단 목록 동기화: 표준 오류에 `{"event":"blocklist_sync","edge_id":…,"result":…}`. 목록이 바뀌었을 때(`updated`, `blocklist_version`, `added`, `removed`), 처음 받았을 때, 실패 상태가 바뀌었을 때(`fetch_failed`, `http_<코드>`, `invalid_body`)만 남긴다.
- 지표: `127.0.0.1:8081/stub_status`. 같은 Pod의 nginx-prometheus-exporter가 읽는다.

## 시험

```bash
docker build -t orbit-cdn-edge:test .
tests/run.sh orbit-cdn-edge:test
```

가짜 Origin(TLS nginx, 차단 목록도 줌)을 띄워 healthz, MISS → HIT, sha256, Range, 이전 kid, 서명 틀림·모르는 kid·만료, 메서드, 없는 파일, 다른 앞 경로, 차단·해제·목록 실패 시 유지, 로그, stub_status, 기동 검사를 확인한다.

## 배포

orbit-server와 같다. `task/*` → `develop` → `main` PR. main 머지마다 `ghcr.io/orbit-cloud-labs/orbit-cdn-edge:sha-<7자리>`를 올리고,
`release:patch|minor|major` 라벨이 있으면 버전 태그를 붙인 뒤 orbit-gitops `cdn/base/kustomization.yaml`을 바꾸는 배포 PR(`release/orbit-cdn-edge-<버전>`)을 연다.
Manifest Checks를 통과하면 orbit-gitops 워크플로가 머지하고 Argo CD가 CDN Main·Sub에 배포한다.
