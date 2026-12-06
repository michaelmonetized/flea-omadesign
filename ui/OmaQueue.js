.pragma library

var _nextToken = 1;
var _lanes = {
    "thumbnail-cached": { limit: 2, active: [], queue: [] },
    "preview": { limit: 1, active: [], queue: [] }
};

function _lane(mode) {
    if (_lanes[mode]) return _lanes[mode];
    _lanes[mode] = { limit: 1, active: [], queue: [] };
    return _lanes[mode];
}

function nextToken() {
    return _nextToken++;
}

function _pump(mode) {
    var lane = _lane(mode);
    while (lane.active.length < lane.limit && lane.queue.length > 0) {
        var job = lane.queue.shift();
        if (lane.active.indexOf(job.token) !== -1) continue;
        lane.active.push(job.token);
        try {
            job.startFn();
        } catch (err) {
            release(mode, job.token);
            throw err;
        }
    }
}

function enqueue(mode, token, startFn) {
    var lane = _lane(mode);
    if (lane.active.indexOf(token) !== -1) return;
    for (var i = 0; i < lane.queue.length; i++) {
        if (lane.queue[i].token === token) return;
    }
    lane.queue.push({ token: token, startFn: startFn });
    _pump(mode);
}

function release(mode, token) {
    if (!mode || !token) return;
    var lane = _lane(mode);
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
    return _lane(mode).active.length;
}

function queuedCount(mode) {
    return _lane(mode).queue.length;
}
