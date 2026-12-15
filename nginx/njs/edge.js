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
const MAX_KEYS = 100000;
const FIRMWARE_CACHE_PATH = '/var/cache/nginx/firmware';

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
    if (!data || !Number.isSafeInteger(data.lastId) || data.lastId < after || !Array.isArray(data.paths)) {
        return null;
    }
    const validPaths = data.paths.every(function (path) {
        return typeof path === 'string' && path.startsWith('/firmware/') && path.length > '/firmware/'.length;
    });
    return validPaths ? data : null;
}

function removeCachedFile(path) {
    const key = crypto.createHash('md5').update(path).digest('hex');
    // proxy_cache_key $edge_path, levels=1:2 (nginx/templates/edge.conf.template)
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

async function syncPurges() {
    const purge = ngx.shared.purge;
    // 컨테이너만 재시작하면 emptyDir 캐시는 남고 공유 메모리는 사라져 보관 중인 기록부터 다시 받는다.
    const after = Number(purge.get(LAST_PURGE_ID_KEY) || '0');
    const url = process.env.EDGE_PURGE_URL;
    const separator = url.includes('?') ? '&' : '?';
    let response;
    try {
        response = await ngx.fetch(url + separator + 'after=' + after, {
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

    let removed = 0;
    try {
        // 서버는 같은 lastId로도 경로를 내려줄 수 있으므로 매번 처리한다.
        list.paths.forEach(function (path) {
            if (removeCachedFile(path)) {
                removed++;
            }
        });
    } catch (e) {
        reportPurge(purge, 'unlink_failed', removed);
        return;
    }
    try {
        purge.set(LAST_PURGE_ID_KEY, String(list.lastId));
    } catch (e) {
        reportPurge(purge, 'store_failed', removed);
        return;
    }
    reportPurge(purge, 'ok', removed);
}

export default { syncBlocklist, blocked, syncPurges };
