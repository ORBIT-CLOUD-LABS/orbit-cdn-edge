<div align="center">

# orbit-cdn-edge

ORBIT의 CDN Edge 이미지입니다.<br>
공식 nginx(stable)에 Edge 설정을 추가했으며, CDN Main과 Sub 클러스터에 서울, 대전, 부산 Edge로 배포합니다.<br>
차량은 OTA Server가 발급한 서명 URL로 `https://cdn.orbit-labs.space/<edge>/firmware/...`에서 펌웨어를 다운로드합니다.

[요청 처리](#요청-처리) | [조각 캐시](#조각-캐시) | [다운로드 차단](#다운로드-차단) | [캐시 퍼지](#캐시-퍼지) | [환경 변수](#환경-변수) | [관측](#관측) | [테스트](#테스트) | [배포](#배포)

</div>

## 요청 처리

| 경로 | 응답 |
| --- | --- |
| `/<EDGE_PATH>/healthz` | `200`. OTA Server의 헬스체크와 파드 readiness에 사용합니다. |
| `/<EDGE_PATH>/firmware/...` | 아래 순서로 처리합니다. |
| 그 외 | `404` |

1. GET과 HEAD가 아닌 요청에는 `405`를 응답합니다.
2. 서버 차단 목록에 있는 경로에는 `410`(`reason: revoked`)을 응답합니다. 캐시에 파일이 있거나 서명이 잘못된 경우에도 차단이 우선합니다.
3. 등록되지 않은 `kid`에는 `403`(`unknown_kid`)을 응답합니다.
4. 서명이 일치하지 않으면 `403`(`signature`), 만료되었으면 `410`(`expired`)을 응답합니다. 서명은 서버의 `SecureLinkSigner`와 같은 `base64url(MD5("{expires}{path} {secret}"))`이며, `path`는 앞 경로를 제외한 `/firmware/...`입니다.
5. 요청을 조각(`SLICE_SIZE`, 기본 10MB)으로 나누고, 조각마다 담당 파드의 [조각 캐시](#조각-캐시)에서 받아 이어 붙입니다.
6. Origin이 403이나 404를 응답하면 `404`(`origin_not_found`)를 응답합니다. 오류 응답은 캐시하지 않습니다.

모든 응답에는 `X-Edge-ID`를, 캐시를 거친 응답에는 `X-Cache-Status`(`HIT`, `MISS`, `EXPIRED` 등)와 `X-Cache-Pod`(조각을 제공한 파드)를 추가합니다. 두 캐시 헤더는 첫 조각의 값입니다.

## 조각 캐시

같은 Edge의 파드들이 캐시를 나누어 저장합니다. 파일을 조각으로 나누고 조각마다 담당 파드를 하나 지정하므로, Origin에서는 조각마다 한 번만 다운로드하고 한 파일의 요청은 여러 파드로 분산됩니다.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/slice-cache-dark.svg">
  <img src="docs/images/slice-cache-light.svg" alt="첫 다운로드에서는 조각마다 담당 파드가 Origin에서 받아 저장하고, 이후에는 어느 파드가 요청을 받아도 담당 파드의 캐시를 사용하며, 담당 파드 중단 시 다른 파드가 그 조각을 이어받는 구조" width="880">
</picture>

숫자는 10MB 조각, 색은 조각의 담당 파드, 화살표는 요청 방향입니다. 조각 배치는 예시이며 실제 담당은 해시로 결정합니다.

nginx 프로세스 하나에 블록 두 개가 있으며, 모든 파드가 두 역할을 함께 수행합니다.

| 블록 | 포트 | 역할 |
| --- | --- | --- |
| 앞 블록 | 8080 | 서명, 만료, 차단 여부를 확인합니다. 요청을 조각 요청으로 나누고(`slice`), 조각마다 `hash <경로><조각 범위> consistent`로 담당 파드를 선택해 전달합니다. 캐시는 저장하지 않습니다. |
| 조각 캐시 블록 | 8082 | 담당하는 조각만 저장합니다. 캐시에 없으면 Origin에 `Range`로 해당 조각만 요청해 저장합니다. 캐시 키는 경로, 캐시 세대, 조각 범위로 구성합니다. |

- 파드 조회: `EDGE_PEER_HOST`(Edge마다 배치한 headless Service 이름)의 SRV 레코드 `_peer._tcp.<이름>`을 사용하므로, headless Service의 포트 이름은 `peer`여야 합니다. A 레코드를 사용하면 nginx가 한 이름의 주소들을 해시가 아닌 순환 방식으로 선택해 파드마다 담당이 달라집니다. SRV 레코드는 파드마다 이름이 다르므로 어느 파드에서 계산해도 담당이 같습니다.
- 파드 목록 갱신: DNS 응답을 30초 동안 사용합니다(`resolver valid=30s`). 파드 수가 변경되면 최대 30초 동안 파드마다 목록이 달라, 일부 조각을 Origin에서 한 번 더 다운로드할 수 있습니다.
- 담당 파드 장애: 1초 안에 다음 파드로 전환하고(`proxy_next_upstream error timeout`), 해당 파드가 Origin에서 조각을 다시 다운로드합니다.
- 다른 파드를 찾지 못한 경우: 자신의 조각 캐시 블록으로 처리합니다. 새 파드는 Ready 상태가 된 후 DNS에 등록되므로, Edge에 파드가 하나뿐이면 시작 후 최대 30초가 이에 해당합니다. 조회 결과는 3초마다 확인합니다.
- `EDGE_PEER_HOST`가 비어 있으면 자신의 캐시만 사용합니다. 로컬 실행과 테스트에 사용하는 방식입니다.
- 서명과 차단 검사는 앞 블록에만 있으므로, 8082 포트는 Service와 Ingress로 공개하지 않습니다.
- 한 파일의 조각은 Origin 응답의 `ETag`가 모두 같아야 합니다. 파드마다 퍼지 처리 시점이 달라(주기 5초) 이전 조각과 새 조각이 섞이면 nginx가 응답을 중단하고, 차량이 다시 다운로드합니다.

## 다운로드 차단

- `nginx/njs/edge.js`가 5초마다 서버의 `GET /api/v1/internal/cdn/blocklist`를 `X-Cdn-Token` 헤더로 호출합니다.
- 서버는 활성(ACTIVE) 캠페인이 하나도 없는 파일의 경로를 응답합니다. 캠페인을 중지하면 5초 안에 해당 파일의 응답이 `410`으로 바뀌고, 재개하면 다시 다운로드할 수 있습니다.
- 목록은 파드의 공유 메모리에 경로별로 저장하며, 다운로드 요청은 공유 메모리만 조회합니다.
- 서버 호출에 실패하거나 응답이 올바르지 않으면 마지막으로 받은 목록을 유지합니다. 시작 직후 목록을 받지 못한 파드는 차단을 적용하지 않습니다.

## 캐시 퍼지

- 각 파드는 새 캐시 세대로 시작하고, `EDGE_PURGE_URL`을 `after` 없이 호출해 서버의 시작 `lastId`를 받습니다. 이 값을 공유 메모리에 저장하기 전에는 Origin에서 다운로드를 제공하며, 캐시를 읽거나 저장하지 않습니다(`X-Cache-Status: BYPASS`). 이후 5초마다 `?after=<id>`를 추가해 새 기록을 조회합니다. 모든 퍼지 목록 요청에는 `X-Cdn-Token`을 포함합니다.
- 응답의 `paths`마다 해당 경로의 조각 파일을 모두 삭제하고 새 캐시 키를 사용합니다. 퍼지 전에 시작된 다운로드가 나중에 파일을 저장하더라도 이후 요청은 새 키로 조회하며, 캐시가 비어 있으면 `MISS`로 Origin에서 다운로드합니다. 이전 키에 남은 파일은 nginx 캐시 관리자가 정리합니다.
- 같은 경로를 다시 받았을 때 파일이 이미 없으면 다음 경로로 넘어갑니다. API 호출, 응답 검증, 파일 삭제에 실패하면 다음 주기에 재시도합니다. 시작 ID를 받기 전에는 `after` 없이 다시 호출하고, 이후에는 마지막으로 처리한 `after`를 유지합니다. 퍼지 API 장애 시에도 Edge는 다운로드 요청을 계속 처리합니다.

## 환경 변수

| 이름 | 필수 | 기본값 | 설명 |
| --- | --- | --- | --- |
| `EDGE_ID` | O | | 서버의 `orbit.cdn.edges[].id` (예: `edge-seoul`) |
| `EDGE_PATH` | O | | 서버의 `base-url` 끝 경로 (예: `seoul`) |
| `ORIGIN_ENDPOINT` | O | | S3 인터페이스 엔드포인트 주소 `https://호스트[:포트]`. 서버와 같은 값을 사용합니다(Vault `secret/orbit/k3s/orbit-server`). |
| `ORIGIN_BUCKET` | O | | 펌웨어 버킷. path-style `/<버킷>/firmware/...`로 읽습니다(서버의 forcePathStyle과 동일). |
| `ORIGIN_CA_FILE` | | 시스템 CA | Origin 인증서 검증용 CA |
| `CDN_URL_SIGNING_KEY_ID`, `CDN_URL_SIGNING_SECRET` | O | | 다운로드 URL 서명 키. 서버와 같은 값을 사용합니다(Vault `secret/orbit/k3s/cdn-url-signing`). |
| `CDN_URL_SIGNING_PREVIOUS_KEY_ID`, `CDN_URL_SIGNING_PREVIOUS_SECRET` | | 비어 있음 | 서명 키를 교체하는 동안에만 사용합니다. 이전 키로 서명한 URL이 모두 만료되면 비웁니다. |
| `EDGE_BLOCKLIST_URL` | O | | 서버 차단 목록 주소 `https://…/api/v1/internal/cdn/blocklist` |
| `EDGE_PURGE_URL` | O | | 서버 퍼지 목록 주소 `https://…/api/v1/internal/cdn/purges` |
| `CDN_EDGE_TOKEN` | O | | 차단 목록과 퍼지 목록 요청에 사용하는 32자 이상의 토큰. 서버와 같은 값을 사용합니다(Vault `secret/orbit/k3s/cdn-edge`). |
| `EDGE_BLOCKLIST_CA_FILE` | | 시스템 CA | 차단 목록과 퍼지 목록 서버의 인증서 검증용 CA |
| `EDGE_RESOLVER` | | `/etc/resolv.conf`의 첫 nameserver | 차단 목록과 퍼지 목록 주소를 조회할 DNS 서버(IPv4) |
| `EDGE_PEER_HOST` | | 비어 있음 | 같은 Edge의 파드를 조회할 headless Service 이름 (예: `edge-seoul-peers.cdn.svc.cluster.local`). 포트 이름은 `peer`(8082)입니다. |
| `SLICE_SIZE` | | `10m` | 조각 크기(`<숫자>k` 또는 `<숫자>m`, 1m 이상). 같은 Edge의 파드는 모두 같은 값을 사용해야 합니다. |
| `CACHE_MAX_SIZE` | | `20g` | 파드의 최대 캐시 크기. 파드의 `ephemeral-storage`와 emptyDir `sizeLimit`보다 작게 지정합니다. |
| `CACHE_INACTIVE` | | `7d` | 이 기간 동안 요청이 없으면 캐시에서 삭제합니다. |
| `CACHE_VALID` | | `7d` | `200`, `206` 응답을 캐시하는 기간 |

필수 값이 없거나 형식이 올바르지 않으면 컨테이너가 시작되지 않습니다. 검사는 `docker-entrypoint.d/05-orbit-edge-env.envsh`에서 수행합니다.

## 관측

- 접근 로그: 표준 출력에 요청마다 JSON 한 줄을 기록합니다. 차량 요청은 `block: edge`로, 조각 요청은 조각을 제공한 파드에 `block: peer`로 기록합니다. 요청 수와 응답 코드는 `block: edge`를 기준으로 집계합니다. 서명 쿼리(`md5`, `expires`)는 기록하지 않습니다.
  - 필드: `edge_id`, `block`, `pod`, `path`, `kid`, `range`, `slice_range`, `status`, `reason`, `cache`, `cache_pod`, `upstream_addr`, `upstream_status`, `upstream_response_time`, `request_time`, `bytes`
  - `path`는 캐시와 Origin으로 전달된 요청에서도 차량이 요청한 경로 `/<EDGE_PATH>/firmware/...`입니다. `slice_range`는 `peer` 로그의 조각 범위이며, `edge` 로그의 `cache`, `cache_pod`, `upstream_addr`는 첫 조각의 값입니다.
- 파드 조회: 상태가 바뀔 때만 표준 오류에 `{"event":"peer_probe","result":"ok"|"unreachable"}`를 기록합니다. `unreachable` 상태에서는 3초마다 nginx의 `no live upstreams` 오류도 기록됩니다.
- 차단 목록 동기화: 표준 오류에 `{"event":"blocklist_sync","edge_id":…,"result":…}`를 기록합니다. 목록 변경 시(`updated`, `blocklist_version`, `added`, `removed`), 첫 수신 시, 실패 상태 변경 시(`fetch_failed`, `http_<코드>`, `invalid_body`)에만 기록합니다.
- 퍼지 동기화: 파일을 삭제했거나 동기화 상태가 바뀌었을 때 표준 오류에 `purge_sync` 이벤트를 기록합니다. `edge_id`, `result`, 실제 삭제 건수 `removed`를 포함합니다. `result`는 `ok`, `fetch_failed`, `http_<코드>`, `invalid_body`, `unlink_failed`, `store_failed`, `config_failed` 중 하나입니다.
- 지표: `127.0.0.1:8081/stub_status`에서 제공하며, 같은 파드의 nginx-prometheus-exporter가 수집합니다.

## 테스트

```bash
docker build -t orbit-cdn-edge:test .
tests/run.sh orbit-cdn-edge:test
```

테스트용 Origin(TLS nginx, 차단 목록과 퍼지 목록 포함)을 실행해 다음 항목을 확인합니다.

| 대상 | 확인 내용 |
| --- | --- |
| 기본 동작 | 다운로드, 캐시, 서명, 차단과 해제, 로그, stub_status, 시작 시 환경 변수 검사 |
| 퍼지 | 시작 중 API 장애 시 Origin에서 다운로드, 복구 후 서버가 응답한 ID부터 조회, 퍼지한 파일의 `MISS` 전환과 새 본문 수신, 잘못된 응답에서 처리 ID 유지, 퍼지 전에 시작한 응답이 늦게 완료되어도 이후 요청은 새 파일 수신 |
| 조각 캐시 | Edge 컨테이너 3개와 SRV 레코드를 제공하는 DNS(CoreDNS)를 실행합니다. 25MB 파일의 Origin 요청 수가 조각 수(3)와 일치, 모든 파드에서 SHA-256 일치, 조각 경계를 포함한 Range의 `206` 응답, 파드 하나 종료 시 다운로드 유지와 해당 조각만 재요청, 퍼지 후 모든 조각 재수신 |

## 배포

1. 작업 브랜치(`task/*`)를 `develop`에 머지하고, `develop`에서 `main`으로 PR을 생성합니다.
2. `main` 머지 시 GitHub Actions가 이미지를 `ghcr.io/orbit-cloud-labs/orbit-cdn-edge:sha-<7자리>`로 발행합니다.
3. PR에 `release:patch`, `release:minor`, `release:major` 라벨이 있으면 버전 태그를 추가하고, `release/orbit-cdn-edge-<버전>` 브랜치로 [orbit-gitops](https://github.com/ORBIT-CLOUD-LABS/orbit-gitops)에 이미지 버전을 변경하는 배포 PR을 생성합니다.
4. 배포 PR이 검사를 통과하면 자동으로 머지되고, Argo CD가 CDN Main과 Sub 클러스터에 반영합니다.

퍼지 API를 지원하는 서버를 먼저 배포하고, `orbit-gitops`의 `EDGE_PURGE_URL`은 새 이미지보다 먼저 또는 함께 반영합니다. 값이 없으면 새 Edge 파드가 시작되지 않습니다.

전체 시스템은 [ORBIT 소개](https://github.com/ORBIT-CLOUD-LABS)에서 확인할 수 있습니다.
