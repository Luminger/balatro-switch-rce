// gen_reference.cjs — emit reference vectors for the Lua port's host smoke
// test, computed from COPIES of the CivSwitchFS-kaiHEN slop-branch pure modules
// (test/fs_port/ref/{bytes,cache-plan,root-layout}.js; byte-identical to the
// audited tree — they are plain IIFE scripts, evaluated here in a fresh
// Function scope with no filesystem or network side effects).
// Run: node test/fs_port/gen_reference.cjs
const { writeFileSync, readFileSync } = require("node:fs");
const { URL } = require("node:url");
function loadModule(file, inject) {
    const path = __dirname + "/ref/" + file;
    const src = readFileSync(path, "utf8");
    const name = { "bytes.js": "AnalysisBytes", "cache-plan.js": "CachePlan",
                   "root-layout.js": "RootLayout" }[file];
    const paramNames = Object.keys(inject);
    const fn = new Function(...paramNames, src + "\n;return " + name + ";");
    return fn(...paramNames.map(k => inject[k]));
}
const AnalysisBytes = loadModule("bytes.js", {});
const CachePlan = loadModule("cache-plan.js", { AnalysisBytes });
const RootLayout = loadModule("root-layout.js", { AnalysisBytes });

const vectors = { encoder: [], lowerWindow: [], signedPlan: [],
                  nulWrites: null, pool: [], extLink: [], metaWindow: [],
                  domainCandidate: [] };

// 1. encodeSignedCacheOffset over realistic biases (target - readOffset) with
// bucketCount = 0x28000/0x4000 = 10 (and one 0x500000/0x4000 = 320 case).
const cases = [];
const bucketCount10 = 0x28000 / 0x4000;
const bucketCount320 = 0x500000 / 0x4000;
for (const target of [0x100000000, 0x12345678000, 0x7f00000000, 0x200000000]) {
    for (const readOffset of [0, 0x28000, 0x500000, 0x3d480000]) {
        const bias = target - readOffset;
        if (bias < 0 || bias >= 2 ** 39) continue;
        cases.push([bias, bucketCount10]);
    }
}
cases.push([0x7e7e7e7e00 - 0x28000, bucketCount320]);
for (const [bias, bucketCount] of cases) {
    const enc = CachePlan.encodeSignedCacheOffset(bias, bucketCount);
    vectors.encoder.push({
        bias, bucketCount,
        found: !!enc,
        bytes: enc ? enc.bytes.slice() : null,
        offset: enc ? enc.offset.toString() : null });
}

// 2. buildSignedCachePlan + buildLowerWindowPlan with plausible storages.
for (const [target, storageSize] of [[0x100000000, 0x8000000],
                                     [0x1ab23cd40, 0x4000000],
                                     [0x790000000, 0x8000000]]) {
    try {
        const plan = CachePlan.buildSignedCachePlan(target, storageSize, 0x28000);
        vectors.signedPlan.push({
            target, storageSize,
            readOffset: plan.readOffset, addressBias: plan.addressBias,
            base: plan.base.toString(), offset: plan.offset.toString(),
            bytes: plan.bytes.slice() });
    } catch (e) { /* no fit */ }
    try {
        const lw = CachePlan.buildLowerWindowPlan(target, storageSize, 0x28000,
            [target]);
        vectors.lowerWindow.push({
            target, storageSize,
            readOffset: lw.readOffset, addressBias: lw.addressBias,
            proposedStart: lw.lowerWindow.proposedStart,
            prefix: lw.lowerWindow.prefix,
            base: lw.base.toString(), offset: lw.offset.toString(),
            bytes: lw.bytes.slice() });
    } catch (e) { /* no fit */ }
}

// 3. nulWrites over the alias prefix (inline copy of helpers/wave.mjs logic).
function nulWrites(desired) {
    var last = -1;
    for (var i = desired.length - 1; i >= 0; i--) {
        if (desired[i] !== 0) { last = i; break; }
    }
    var ends = [last + 1];
    for (var end = last; end >= 0; end--) {
        if (desired[end] === 0) ends.push(end);
    }
    return ends.map(function(end) {
        var bytes = [];
        for (var i = 0; i < end; i++) bytes.push(desired[i] || 0x42);
        return { end: end, bytes: bytes };
    });
}
const CACHE_ALIAS_PREFIX = [
    0x00, 0x00, 0x40, 0x01, 0x00, 0x00, 0x00, 0x00,
    0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41, 0x41,
    0x01, 0x00 ];
vectors.nulWrites = nulWrites(CACHE_ALIAS_PREFIX);

// 4. RootLayout vectors.
const links = [
    { source: 0x180000000, value: 0x180100000 },
    { source: 0x180200000, value: 0x180000000 },
    { source: 0x190000000, value: 0x180000000 } ];
const pool = RootLayout.derivePoolBounds(links, 0x180200000,
                                         { controlSize: 0x4000 });
vectors.pool.push({ links, seed: 0x180200000,
    candidates: pool.candidates, first: pool.first ?? null });

for (const next of [0x180001234n, 0x200050000n, 0x1a0000000n]) {
    const mw = RootLayout.metadataWindowFromNext(next);
    vectors.metaWindow.push({ next: next.toString(),
        window: mw ? { address: mw.address, length: mw.length,
                       anchorOffset: mw.anchorOffset } : null });
}

// 5. parseExternalLink over synthetic 24-byte rows.
function extRow(next, prev, extent) {
    const b = new Array(24).fill(0);
    AnalysisBytes.writeU64LE(b, 0, next);
    AnalysisBytes.writeU64LE(b, 8, prev);
    AnalysisBytes.writeU64LE(b, 16, extent);
    return b;
}
const rows = [
    [0x180000000n, 0x180000000n, 0x100000n, 0x180000000],      // reciprocal
    [0x180000000n, 0x180000100n, 0x100000n, 0x180000000],      // not reciprocal
    [0x180000000n, 0x180000000n, 0x8000n, 0x180000000],        // extent too small
];
for (const [n, p, e, addr] of rows) {
    const parsed = RootLayout.parseExternalLink(extRow(n, p, e), 0, addr);
    vectors.extLink.push({
        next: n.toString(), prev: p.toString(), extent: e.toString(),
        addr, ok: !!parsed,
        parsedNext: parsed ? parsed.next.toString() : null });
}

// 6. makeDomainCandidate with the root-family deltas.
const dc = RootLayout.makeDomainCandidate(0x200001000, 0x3000028E0,
    0x300002938, 0x300000000,
    { domainVptrDelta: 0x58n, rootVptrDelta: 0x28E0n });
vectors.domainCandidate.push({ ok: !!dc, rootVptr: dc ? dc.rootVptr : null });

writeFileSync(__dirname + "/vectors.json",
              JSON.stringify(vectors, null, 1));
console.log("wrote vectors.json:",
    vectors.encoder.length, "encoder cases,",
    vectors.signedPlan.length, "signed plans,",
    vectors.lowerWindow.length, "lower-window plans,",
    vectors.nulWrites.length, "nulWrites steps");
