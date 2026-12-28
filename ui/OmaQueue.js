.pragma library

var _nextToken = 1;
var _lanes = {
    "thumbnail-cached": { limit: 2, active: [], queue: [], pumping: false },
    "preview": { limit: 1, active: [], queue: [], pumping: false }
};

function _isValidMode(mode) {
    return typeof mode === "string"
        && mode.length > 0
        && mode !== "__proto__"
        && mode !== "prototype"
        && !(mode in Object.prototype);
}

function _hasLane(mode) {
    return _isValidMode(mode) && Object.prototype.hasOwnProperty.call(_lanes, mode);
}

function _lane(mode) {
    if (_hasLane(mode)) return _lanes[mode];
    var created = { limit: 1, active: [], queue: [], pumping: false };
    _lanes[mode] = created;
    return created;
}

function nextToken() {
    return _nextToken++;
}

function _pump(mode) {
    if (!_hasLane(mode)) return;
    var lane = _lanes[mode];
    if (lane.pumping) return;
    lane.pumping = true;
    var firstErr = null;
    var hasErr = false;
    try {
        while (lane.active.length < lane.limit && lane.queue.length > 0) {
            var job = lane.queue.shift();
            if (lane.active.indexOf(job.token) !== -1) continue;
            lane.active.push(job.token);
            try {
                job.startFn();
            } catch (err) {
                release(mode, job.token);
                if (!hasErr) {
                    firstErr = err;
                    hasErr = true;
                }
            }
        }
    } finally {
        lane.pumping = false;
    }
    if (hasErr) throw firstErr;
}

function enqueue(mode, token, startFn) {
    if (!_isValidMode(mode)) return;
    if (typeof token !== "number" || !isFinite(token) || token <= 0) return;
    if (typeof startFn !== "function") return;
    var lane = _lane(mode);
    if (lane.active.indexOf(token) !== -1) return;
    for (var i = 0; i < lane.queue.length; i++) {
        if (lane.queue[i].token === token) return;
    }
    lane.queue.push({ token: token, startFn: startFn });
    _pump(mode);
}

function release(mode, token) {
    if (!_hasLane(mode)) return;
    if (typeof token !== "number" || !isFinite(token) || token <= 0) return;
    var lane = _lanes[mode];
    var changed = false;
    var activeIdx = lane.active.indexOf(token);
    if (activeIdx !== -1) {
        lane.active.splice(activeIdx, 1);
        changed = true;
    }
    for (var i = lane.queue.length - 1; i >= 0; i--) {
        if (lane.queue[i].token === token) {
            lane.queue.splice(i, 1);
        }
    }
    if (changed) _pump(mode);
}

function cancel(mode, token) {
    release(mode, token);
}

function activeCount(mode) {
    return _hasLane(mode) ? _lanes[mode].active.length : 0;
}

function queuedCount(mode) {
    return _hasLane(mode) ? _lanes[mode].queue.length : 0;
}
