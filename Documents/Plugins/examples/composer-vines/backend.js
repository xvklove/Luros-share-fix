// Composer Vines — reference plugin for ctx.native.
// A hand-drawn vine hugs the composer's glass card (ComposerView inset 10pt,
// outset 4pt), grows around its perimeter with leaves / tendrils / flowers,
// and re-grows when the composer resizes (keyboard, multiline, approval bar).
// All rotation / mirror / scale is baked into path points; layers attach to
// ComposerView.layer and never intercept touches.
'use strict';

var SPEED = 2.6;
var GAP = 4;
var CARD_INSET = 10;
var CANVAS_PAD = 20;

function rng(seed) {
    var t = (seed >>> 0) || 1;
    return function () {
        t += 0x6D2B79F5;
        var r = Math.imul(t ^ (t >>> 15), 1 | t);
        r ^= r + Math.imul(r ^ (r >>> 7), 61 | r);
        return ((r ^ (r >>> 14)) >>> 0) / 4294967296;
    };
}

function perimeter(x, y, w, h, r) {
    var pts = [];
    function push(a, b) { pts.push([a, b]); }
    function line(x0, y0, x1, y1) {
        var d = Math.hypot(x1 - x0, y1 - y0), n = Math.max(1, Math.ceil(d / 9));
        for (var i = 1; i <= n; i++) push(x0 + (x1 - x0) * i / n, y0 + (y1 - y0) * i / n);
    }
    function arc(cx, cy, a0, a1) {
        var n = Math.max(5, Math.ceil(Math.abs(a1 - a0) * r / 5));
        for (var i = 0; i <= n; i++) { var a = a0 + (a1 - a0) * i / n; push(cx + r * Math.cos(a), cy + r * Math.sin(a)); }
    }
    push(x, y + h - r);
    line(x, y + h - r, x, y + r); arc(x + r, y + r, Math.PI, Math.PI * 1.5);
    line(x + r, y, x + w - r, y); arc(x + w - r, y + r, -Math.PI / 2, 0);
    line(x + w, y + r, x + w, y + h - r); arc(x + w - r, y + h - r, 0, Math.PI / 2);
    line(x + w - r, y + h, x + r, y + h); arc(x + r, y + h - r, Math.PI / 2, Math.PI);
    var out = [];
    for (var i = 0; i < pts.length; i++) {
        var p = pts[i], q = out[out.length - 1];
        if (q && Math.abs(q[0] - p[0]) < 0.02 && Math.abs(q[1] - p[1]) < 0.02) continue;
        out.push(p);
    }
    return out;
}

function wobble(pts, cx, cy, amp, rand) {
    var n = pts.length, out = [], acc = 0, p1 = rand() * 6.283, p2 = rand() * 6.283;
    for (var i = 0; i < n; i++) {
        var p = pts[i], pr = pts[(i - 1 + n) % n], ne = pts[(i + 1) % n];
        var tx = ne[0] - pr[0], ty = ne[1] - pr[1], tl = Math.hypot(tx, ty) || 1;
        tx /= tl; ty /= tl;
        var ox = -ty, oy = tx;
        if (ox * (p[0] - cx) + oy * (p[1] - cy) < 0) { ox = -ox; oy = -oy; }
        acc += Math.hypot(p[0] - pr[0], p[1] - pr[1]);
        var d = amp * (Math.sin(acc * 0.115 + p1) * 0.62 + Math.sin(acc * 0.041 + p2) * 0.38);
        out.push([p[0] + ox * d, p[1] + oy * d]);
    }
    return out;
}

function stemCmds(p) {
    var n = p.length, c = [{ op: 'moveTo', args: [p[0][0], p[0][1]] }];
    for (var i = 0; i < n; i++) {
        var p0 = p[(i - 1 + n) % n], p1 = p[i], p2 = p[(i + 1) % n], p3 = p[(i + 2) % n];
        c.push({
            op: 'cubicTo',
            args: [
                p1[0] + (p2[0] - p0[0]) / 6, p1[1] + (p2[1] - p0[1]) / 6,
                p2[0] - (p3[0] - p1[0]) / 6, p2[1] - (p3[1] - p1[1]) / 6,
                p2[0], p2[1],
            ],
        });
    }
    c.push({ op: 'close', args: [] });
    return c;
}

function arcTable(p) {
    var s = [0];
    for (var i = 1; i <= p.length; i++) {
        var a = p[i - 1], b = p[i % p.length];
        s.push(s[i - 1] + Math.hypot(b[0] - a[0], b[1] - a[1]));
    }
    return s;
}

function frameAt(p, s, f, cx, cy) {
    var total = s[s.length - 1], target = f * total, i = 1;
    while (i < s.length - 1 && s[i] < target) i++;
    var a = p[(i - 1) % p.length], b = p[i % p.length];
    var t = (target - s[i - 1]) / ((s[i] - s[i - 1]) || 1);
    var x = a[0] + (b[0] - a[0]) * t, y = a[1] + (b[1] - a[1]) * t;
    var ang = Math.atan2(b[1] - a[1], b[0] - a[0]);
    var nx = -Math.sin(ang), ny = Math.cos(ang);
    if (nx * (x - cx) + ny * (y - cy) < 0) { nx = -nx; ny = -ny; }
    return { x: x, y: y, ang: ang, nx: nx, ny: ny };
}

function bake(pts, base, rot, k, side) {
    var c = Math.cos(rot), s = Math.sin(rot);
    return pts.map(function (p) {
        var lx = p[0] * k, ly = p[1] * k * (side < 0 ? -1 : 1);
        return [base[0] + lx * c - ly * s, base[1] + lx * s + ly * c];
    });
}

function cubicCmds(pts, close) {
    var c = [{ op: 'moveTo', args: pts[0] }];
    for (var i = 1; i + 2 < pts.length; i += 3) {
        c.push({ op: 'cubicTo', args: pts[i].concat(pts[i + 1], pts[i + 2]) });
    }
    if (close) c.push({ op: 'close', args: [] });
    return c;
}

function bbox(pts) {
    var minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity;
    pts.forEach(function (p) {
        minX = Math.min(minX, p[0]); minY = Math.min(minY, p[1]);
        maxX = Math.max(maxX, p[0]); maxY = Math.max(maxY, p[1]);
    });
    return { x: minX, y: minY, w: Math.max(1, maxX - minX), h: Math.max(1, maxY - minY) };
}

function shifted(pts, dx, dy) { return pts.map(function (p) { return [p[0] + dx, p[1] + dy]; }); }

var LEAF = [[0, 0], [3.2, -5.2], [10, -7.4], [15.2, -1.2], [10.4, 4.6], [3.4, 4.2], [0, 0]];
var VEIN = [[1.2, -0.2], [5, -1.2], [9, -1.6], [13.6, -1.1]];
var TENDRIL = [[0, 0], [5, -1.5], [9.5, -5], [11, -10.5], [12, -14.5], [9.6, -17], [7.4, -15.4], [5.4, -13.9], [6.6, -10.8], [9, -11.4]];
var LEAF_COLORS = ['#4fa564', '#63b873', '#3f9455'];

function ellipsePts(cx, cy, rx, ry, rot) {
    var k = 0.5523, pts = [], c = Math.cos(rot), s = Math.sin(rot);
    function add(x, y) { pts.push([cx + x * c - y * s, cy + x * s + y * c]); }
    add(rx, 0);
    add(rx, ry * k); add(rx * k, ry); add(0, ry);
    add(-rx * k, ry); add(-rx, ry * k); add(-rx, 0);
    add(-rx, -ry * k); add(-rx * k, -ry); add(0, -ry);
    add(rx * k, -ry); add(rx, -ry * k); add(rx, 0);
    return pts;
}

function flowerCmds(base, k, rand) {
    var cmds = [];
    for (var p = 0; p < 5; p++) {
        var rot = p * 72 * Math.PI / 180;
        var pts = ellipsePts(0, -4.1, 2.5, 4.1, rot).map(function (q) { return [q[0] * k, q[1] * k]; });
        cmds = cmds.concat(cubicCmds(shifted(pts, base[0], base[1]), true));
    }
    return cmds;
}

function circleCmds(base, r) {
    var pts = ellipsePts(0, 0, r, r, 0);
    return cubicCmds(shifted(pts, base[0], base[1]), true);
}

// A shape layer whose anchor sits at `base` so scale grows from the leaf base.
async function shapeAt(ctx, parent, worldPts, base, fill, stroke, lineWidth) {
    var box = bbox(worldPts);
    var layer = await ctx.native.create({ class: 'CAShapeLayer' });
    await ctx.native.set(layer.handle, 'bounds', { x: 0, y: 0, w: box.w, h: box.h }, 'rect');
    await ctx.native.set(layer.handle, 'anchorPoint', {
        x: (base[0] - box.x) / box.w, y: (base[1] - box.y) / box.h,
    }, 'point');
    await ctx.native.set(layer.handle, 'position', { x: base[0], y: base[1] }, 'point');
    await ctx.native.set(layer.handle, 'path', { commands: cubicCmds(shifted(worldPts, -box.x, -box.y), true) }, 'path');
    await ctx.native.set(layer.handle, 'fillColor', fill || 'clear', 'color');
    if (stroke) {
        await ctx.native.set(layer.handle, 'strokeColor', stroke, 'color');
        await ctx.native.set(layer.handle, 'lineWidth', lineWidth || 1);
    }
    await ctx.native.add(parent, layer.handle);
    return layer.handle;
}

async function build(ctx, composer, bounds) {
    var rand = rng(1234);
    var card = { x: CARD_INSET, y: CARD_INSET, w: bounds.w - CARD_INSET * 2, h: bounds.h - CARD_INSET * 2 };
    var vine = { x: card.x - GAP, y: card.y - GAP, w: card.w + GAP * 2, h: card.h + GAP * 2 };
    var canvas = { x: vine.x - CANVAS_PAD, y: vine.y - CANVAS_PAD, w: vine.w + CANVAS_PAD * 2, h: vine.h + CANVAS_PAD * 2 };
    var cx = CANVAS_PAD + vine.w / 2, cy = CANVAS_PAD + vine.h / 2;
    var r = Math.min(30, vine.w / 2, vine.h / 2);
    var pts = wobble(perimeter(CANVAS_PAD, CANVAS_PAD, vine.w, vine.h, r), cx, cy, 1.5, rand);
    var table = arcTable(pts);
    var total = table[table.length - 1];
    var stem = stemCmds(pts);

    var canvasLayer = await ctx.native.create({ class: 'CALayer' });
    await ctx.native.set(canvasLayer.handle, 'frame', canvas, 'rect');
    await ctx.native.add(composer, canvasLayer.handle);

    async function stemLayer(color, width, opacity) {
        var h = await ctx.native.create({ class: 'CAShapeLayer' });
        await ctx.native.set(h.handle, 'frame', { x: 0, y: 0, w: canvas.w, h: canvas.h }, 'rect');
        await ctx.native.set(h.handle, 'path', { commands: stem }, 'path');
        await ctx.native.set(h.handle, 'fillColor', 'clear', 'color');
        await ctx.native.set(h.handle, 'strokeColor', color, 'color');
        await ctx.native.set(h.handle, 'lineWidth', width);
        await ctx.native.set(h.handle, 'opacity', opacity);
        await ctx.native.add(canvasLayer.handle, h.handle);
        return h.handle;
    }
    await stemLayer('#123a20', 4.6, 0.15);
    var main = await stemLayer('#4a9d5b', 2, 1);
    await ctx.native.set(main, 'strokeEnd', 0);
    await ctx.native.animate({ handle: main, keyPath: 'strokeEnd', from: 0, to: 1, duration: SPEED, timing: 'easeOut', fill: 'both' });

    var count = Math.max(6, Math.round(total / 26));
    for (var i = 0; i < count; i++) {
        var f = (i + 0.5) / count;
        var fr = frameAt(pts, table, f, cx, cy);
        var side = i % 2 ? -1 : 1;
        var k = 0.7 + rand() * 0.5;
        var rot = fr.ang + side * (33 + rand() * 24) * Math.PI / 180;
        var base = [fr.x, fr.y];
        var world = shifted(bake(LEAF, [0, 0], rot, k, side), base[0], base[1]);
        var begin = f * SPEED * 0.92 + 0.1;
        var leaf = await shapeAt(ctx, canvasLayer.handle, world, base, LEAF_COLORS[i % 3], '#2b6b3c', 0.55);
        await ctx.native.set(leaf, 'opacity', 0);
        await ctx.native.animate({ handle: leaf, keyPath: 'opacity', from: 0, to: 1, duration: 0.5, begin: begin, fill: 'both' });
        await ctx.native.animate({ handle: leaf, keyPath: 'transform.scale', values: [0, 1.14, 1], keyTimes: [0, 0.6, 1], duration: 0.5, begin: begin, fill: 'both' });
        var veinWorld = shifted(bake(VEIN, [0, 0], rot, k, side), base[0], base[1]);
        var vein = await shapeAt(ctx, canvasLayer.handle, veinWorld, base, null, '#2b6b3c', 0.55);
        await ctx.native.set(vein, 'opacity', 0);
        await ctx.native.animate({ handle: vein, keyPath: 'opacity', from: 0, to: 1, duration: 0.5, begin: begin, fill: 'both' });
    }

    [0.045, 0.29, 0.54, 0.79].forEach(function (f, idx) {
        var fr = frameAt(pts, table, f, cx, cy);
        var side = idx % 2 ? -1 : 1;
        var rot = fr.ang + side * (52 + rand() * 20) * Math.PI / 180;
        var k = 0.75 + rand() * 0.45;
        var base = [fr.x, fr.y];
        var world = shifted(bake(TENDRIL, [0, 0], rot, k, side), base[0], base[1]);
        var h = shapeAt(ctx, canvasLayer.handle, world, base, null, '#63b873', 1.15);
        h.then(function (handle) {
            ctx.native.set(handle, 'opacity', 0);
            ctx.native.animate({ handle: handle, keyPath: 'opacity', from: 0, to: 1, duration: 0.55, begin: f * SPEED * 0.92 + 0.25, fill: 'both' });
        });
    });

    [0.17, 0.46, 0.75].forEach(function (f) {
        var fr = frameAt(pts, table, f, cx, cy);
        var base = [fr.x + fr.nx * 8.5, fr.y + fr.ny * 8.5];
        var k = 0.8 + rand() * 0.4;
        var petals = flowerCmds(base, k, rand);
        var box = bbox(petals.map(function (c) { return c.args; }).reduce(function (a, b) { return a.concat(b); }, []));
        var petalLayer = ctx.native.create({ class: 'CAShapeLayer' });
        petalLayer.then(function (h) {
            ctx.native.set(h.handle, 'frame', { x: 0, y: 0, w: canvas.w, h: canvas.h }, 'rect');
            ctx.native.set(h.handle, 'path', { commands: petals }, 'path');
            ctx.native.set(h.handle, 'fillColor', '#ffe3ee', 'color');
            ctx.native.set(h.handle, 'opacity', 0);
            ctx.native.add(canvasLayer.handle, h.handle);
            ctx.native.animate({ handle: h.handle, keyPath: 'opacity', from: 0, to: 1, duration: 0.5, begin: f * SPEED + 0.35, fill: 'both' });
        });
        var center = ctx.native.create({ class: 'CAShapeLayer' });
        center.then(function (h) {
            ctx.native.set(h.handle, 'frame', { x: 0, y: 0, w: canvas.w, h: canvas.h }, 'rect');
            ctx.native.set(h.handle, 'path', { commands: circleCmds(base, 1.9 * k) }, 'path');
            ctx.native.set(h.handle, 'fillColor', '#ffc94d', 'color');
            ctx.native.set(h.handle, 'opacity', 0);
            ctx.native.add(canvasLayer.handle, h.handle);
            ctx.native.animate({ handle: h.handle, keyPath: 'opacity', from: 0, to: 1, duration: 0.5, begin: f * SPEED + 0.35, fill: 'both' });
        });
        void box;
    });

    return canvasLayer.handle;
}

var state = { canvas: null, composer: null, sub: null, timer: null, building: false, dirty: false };

async function regrow(ctx) {
    if (state.building) { state.dirty = true; return; }
    state.building = true;
    state.dirty = false;
    try {
        var found = await ctx.native.query({ className: 'ComposerView' }, { limit: 1 });
        var composer = found.views && found.views[0];
        if (state.canvas !== null) {
            await ctx.native.remove(state.canvas, true);
            state.canvas = null;
        }
        if (!composer) return;
        state.composer = composer.handle;
        state.canvas = await build(ctx, composer.handle, composer.bounds);
        // Self-check without a screenshot: every stem and leaf should report a
        // non-empty path, and the canvas should name the composer's layer.
        var check = await ctx.native.layerTree({ handle: state.canvas, depth: 1 });
        var kids = (check.layer && check.layer.children) || [];
        var drawn = kids.filter(function (k) { return k.path && !k.path.empty; }).length;
        ctx.log.info('vines: ' + kids.length + ' layers on ' + (check.layer && check.layer.superlayer) + ', ' + drawn + ' with a path');
    } finally {
        state.building = false;
        if (state.dirty) {
            state.dirty = false;
            regrow(ctx).catch(function (e) { ctx.log.warn('vines: ' + e); });
        }
    }
}

module.exports = {
    activate(ctx) {
        (async function () {
            var granted = await ctx.native.requestGrant();
            if (!granted) return;
            await regrow(ctx);
            var layer = await ctx.native.invoke({ handle: state.composer, selector: 'layer', signature: 'o' });
            if (layer && layer.handle) {
                state.sub = await ctx.native.subscribe(
                    { handle: layer.handle, event: 'kvo', keyPath: 'bounds' },
                    function () {
                        if (state.timer) clearTimeout(state.timer);
                        state.timer = setTimeout(function () { regrow(ctx).catch(function (e) { ctx.log.warn('vines: ' + e); }); }, 120);
                    }
                );
            }
        })().catch(function (e) { ctx.log.warn('vines: ' + e); });
    },
    deactivate() {
        if (state.timer) clearTimeout(state.timer);
        // Revoking / disabling restores injected layers and observers automatically.
    },
};