// CDN Edge 다운로드 차단. 설계: Obsidian 01 설계/14 CDN Edge 설계.md 3.2
//
// 서버가 DB로 계산한 차단 목록(배포 중인 캠페인이 없는 파일의 경로)을 5초마다 받아 Pod의 공유 메모리에 경로별 키로 둔다.
// 다운로드 요청은 공유 메모리만 보므로 요청마다 서버를 부르지 않는다.
// 서버를 부르지 못하면 마지막으로 받은 목록을 그대로 쓴다. 서버가 잠깐 죽어도 이미 발급된 URL로는 받을 수 있어야 하기 때문이다.

import crypto from 'crypto';
import fs from 'fs';

const dict = ngx.shared.blocklist;
const PATH_KEY = 'path:';
const LAST_RESULT_KEY = 'meta:last_result';
const LAST_PURGE_ID_KEY = 'meta:last_id';
const CACHE_GENERATION_KEY = 'meta:generation';
const DEFAULT_GENERATION_KEY = 'meta:default_generation';
const PEERS_READY_KEY = 'meta:peers_ready';
const MAX_KEYS = 100000;
const FIRMWARE_CACHE_PATH = '/var/cache/nginx/firmware';
// 조각 캐시 키는 경로 키 뒤에 조각 범위($slice_range, "bytes=<시작>-<끝>")가 붙는다 (edge.conf.template).
// 퍼지는 파일 크기를 모르므로 서버가 받는 가장 큰 펌웨어(요청 상한 1025MB)까지의 조각을 모두 지워 본다
const MAX_FIRMWARE_BYTES = 1025 * 1048576;

// error_log 수준이 warn이라 동기화 결과도 warn으로 남긴다. 5초마다 같은 줄이 쌓이지 않게
// 목록이 바뀌었을 때, 처음 받았을 때, 실패 상태가 바뀌었을 때(실패 시작, 다른 실패, 복구)만 남긴다
function report(result, fields) {
    const state = result === 'updated' || result === 'unchanged' ? 'ok' : result;
    const previous = dict.get(LAST_RESULT_KEY);
    dict.set(LAST_RESULT_KEY, state);
    if (result !== 'updated' && previous === state) {
        return;
    }
    const entry = Object.assign({ event: 'blocklist_sync', edge_id: process.env.EDGE_ID, result: result }, fields || {});
    ngx.log(ngx.WARN, JSON.stringify(entry));
}

function readBlockedPaths(body) {
    const data = body && body.data;
    if (!data || typeof data.version !== 'number' || !Array.isArray(data.blockedPaths)) {
        return null;
    }
    const paths = {};
    data.blockedPaths.forEach(function (path) {
        if (typeof path === 'string' && path.startsWith('/firmware/')) {
            paths[path] = true;
        }
    });
    return { version: data.version, paths: paths };
}

function apply(list) {
    let added = 0;
    let removed = 0;
    for (const path in list.paths) {
        if (!dict.has(PATH_KEY + path)) {
            dict.set(PATH_KEY + path, '1');
            added++;
        }
    }
    dict.keys(MAX_KEYS).forEach(function (key) {
        if (key.startsWith(PATH_KEY) && !list.paths[key.slice(PATH_KEY.length)]) {
            dict.delete(key);
            removed++;
        }
    });
    const fields = { blocklist_version: list.version, blocked: Object.keys(list.paths).length, added: added, removed: removed };
    report(added || removed ? 'updated' : 'unchanged', fields);
}

// js_periodic이 5초마다 부른다
async function syncBlocklist() {
    let response;
    try {
        response = await ngx.fetch(process.env.EDGE_BLOCKLIST_URL, {
            headers: { 'X-Cdn-Token': process.env.CDN_EDGE_TOKEN }
        });
    } catch (e) {
        report('fetch_failed', { error: String(e) });
        return;
    }
    if (response.status !== 200) {
        report('http_' + response.status);
        return;
    }
    let list = null;
    try {
        const body = await response.json();
        list = readBlockedPaths(body);
    } catch (e) {
        list = null;
    }
    if (!list) {
        report('invalid_body');
        return;
    }
    try {
        apply(list);
    } catch (e) {
        report('store_failed', { error: String(e) });
    }
}

// js_set $edge_blocked. 앞 경로를 뗀 경로($edge_path)가 목록에 있으면 '1'
function blocked(r) {
    return dict.has(PATH_KEY + r.variables.edge_path) ? '1' : '';
}

function reportPurge(purge, result, removed) {
    const previous = purge.get(LAST_RESULT_KEY);
    purge.set(LAST_RESULT_KEY, result);
    if (removed > 0 || previous !== result) {
        ngx.log(ngx.WARN, JSON.stringify({
            event: 'purge_sync', edge_id: process.env.EDGE_ID, result: result, removed: removed
        }));
    }
}

function readPurges(body, after) {
    const data = body && body.isSuccess === true && body.data;
    if (!data || !Number.isSafeInteger(data.lastId) || data.lastId < 0 || !Array.isArray(data.paths)) {
        return null;
    }
    if (after === undefined) {
        return data.paths.length === 0 ? data : null;
    }
    if (data.lastId < after || (data.lastId > after && data.paths.length === 0)) {
        return null;
    }
    const validPaths = data.paths.every(function (path) {
        return typeof path === 'string' && path.startsWith('/firmware/') && path.length > '/firmware/'.length;
    });
    return validPaths ? data : null;
}

// epoch와 조각 크기는 시작 스크립트가 계산해 설정 파일의 js_var로 넘긴다 (edge.conf.template).
// 시작 스크립트에서 export한 값은 nginx 프로세스까지 오지 않아 process.env로는 읽을 수 없다
function currentCacheKey(variables, path) {
    const generation = ngx.shared.cache_generations.get(path) || ngx.shared.purge.get(DEFAULT_GENERATION_KEY) || '0';
    return variables.edge_cache_epoch + ':' + generation + ':' + path;
}

function cacheKey(r) {
    return currentCacheKey(r.variables, r.variables.edge_path);
}

function cacheUnready() {
    return ngx.shared.purge.has(LAST_PURGE_ID_KEY) ? '0' : '1';
}

// 같은 Edge의 파드(edge_peers)를 찾았는지 3초마다 본다. 막 뜬 파드는 Ready가 되어야 DNS에 나오므로
// 그 전에 온 요청과, 다른 파드를 모두 잃었을 때의 요청은 자기 조각 캐시 블록으로 받는다
async function probePeers() {
    let ready = false;
    try {
        const reply = await ngx.fetch('http://127.0.0.1:8081/peer_probe');
        ready = reply.status === 204;
    } catch (e) {
        ready = false;
    }
    const state = ready ? '1' : '0';
    if (ngx.shared.purge.get(PEERS_READY_KEY) === state) {
        return;
    }
    ngx.shared.purge.set(PEERS_READY_KEY, state);
    ngx.log(ngx.WARN, JSON.stringify({ event: 'peer_probe', edge_id: process.env.EDGE_ID, result: ready ? 'ok' : 'unreachable' }));
}

function sliceUpstream() {
    return ngx.shared.purge.get(PEERS_READY_KEY) === '1' ? 'edge_peers' : 'edge_local';
}

// 경로의 조각 파일을 모두 지우고 지운 수를 돌려준다. 이 파드가 맡지 않은 조각은 파일이 없어 넘어간다
function removeCachedSlices(cacheKey, sliceBytes) {
    let removed = 0;
    for (let start = 0; start < MAX_FIRMWARE_BYTES; start += sliceBytes) {
        if (removeCachedFile(cacheKey + 'bytes=' + start + '-' + (start + sliceBytes - 1))) {
            removed++;
        }
    }
    return removed;
}

function removeCachedFile(cacheKey) {
    const key = crypto.createHash('md5').update(cacheKey).digest('hex');
    // levels=1:2 (nginx/templates/edge.conf.template)
    const file = FIRMWARE_CACHE_PATH + '/' + key.slice(-1) + '/' + key.slice(-3, -1) + '/' + key;
    try {
        fs.unlinkSync(file);
        return true;
    } catch (e) {
        if (e.code === 'ENOENT') {
            return false;
        }
        throw e;
    }
}

function updateCacheGeneration(path, generation) {
    const generations = ngx.shared.cache_generations;
    try {
        generations.set(path, generation);
    } catch (e) {
        if (e.name !== 'SharedMemoryError') {
            throw e;
        }
        // 공간이 다 차면 전체 기본 세대를 바꾼 뒤 경로별 상태를 비운다. 옛 키로 돌아가지 않는다.
        ngx.shared.purge.set(DEFAULT_GENERATION_KEY, String(generation));
        generations.clear();
    }
}

async function syncPurges(s) {
    const purge = ngx.shared.purge;
    const url = process.env.EDGE_PURGE_URL;
    // 새 캐시 세대는 비어 있으므로 서버에서 시작 위치만 받는다. 그 전에는 캐시를 사용하지 않는다.
    const lastId = purge.get(LAST_PURGE_ID_KEY);
    const after = lastId === undefined ? undefined : Number(lastId);
    const separator = url.includes('?') ? '&' : '?';
    const requestUrl = after === undefined ? url : url + separator + 'after=' + after;
    let response;
    try {
        response = await ngx.fetch(requestUrl, {
            headers: { 'X-Cdn-Token': process.env.CDN_EDGE_TOKEN }
        });
    } catch (e) {
        reportPurge(purge, 'fetch_failed', 0);
        return;
    }
    if (response.status !== 200) {
        reportPurge(purge, 'http_' + response.status, 0);
        return;
    }
    let list;
    try {
        list = readPurges(await response.json(), after);
    } catch (e) {
        list = null;
    }
    if (!list) {
        reportPurge(purge, 'invalid_body', 0);
        return;
    }

    const sliceBytes = Number(s.variables.edge_slice_bytes);
    if (!(sliceBytes > 0)) {
        reportPurge(purge, 'config_failed', 0);
        return;
    }
    let removed = 0;
    try {
        // 서버는 같은 lastId로도 경로를 내려줄 수 있으므로 매번 처리한다.
        if (list.paths.length > 0) {
            const generation = Number(purge.get(CACHE_GENERATION_KEY) || '0') + 1;
            purge.set(CACHE_GENERATION_KEY, String(generation));
            for (let i = 0; i < list.paths.length; i++) {
                const path = list.paths[i];
                const previousKey = currentCacheKey(s.variables, path);
                // 진행 중인 Origin 요청은 이전 키를 쓴다. 새 요청은 아래에서 바꾼 키로만 조회한다.
                let deleted;
                try {
                    deleted = removeCachedSlices(previousKey, sliceBytes);
                } catch (e) {
                    reportPurge(purge, 'unlink_failed', removed);
                    return;
                }
                updateCacheGeneration(path, generation);
                removed += deleted;
            }
        }
        purge.set(LAST_PURGE_ID_KEY, String(list.lastId));
    } catch (e) {
        reportPurge(purge, 'store_failed', removed);
        return;
    }
    reportPurge(purge, 'ok', removed);
}

export default { syncBlocklist, blocked, cacheKey, cacheUnready, syncPurges, probePeers, sliceUpstream };
