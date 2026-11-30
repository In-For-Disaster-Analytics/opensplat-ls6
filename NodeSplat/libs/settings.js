'use strict';
// Training levers. Integers only, so WebODM's and ClusterODX's canonical JSON of the settings agree.
// num_iterations and image_size are required; the others are optional and default to OpenSplat's values,
// which keeps an older WebODM able to submit. The object is echoed back exactly as received (WebODM
// compares the published manifest's settings with its own copy).
const LEVERS = Object.freeze({
    num_iterations: {min: 1, max: 30000, required: true},
    image_size: {min: 0, max: 4096, required: true, zero: true, minNonZero: 16},
    sh_degree: {min: 1, max: 3, default: 3},
    max_gaussians: {min: 0, max: 20000000, default: 5000000, zero: true, minNonZero: 100000},
    densify_until: {min: 0, max: 30000, default: 0, zero: true, minNonZero: 100},   // 0 = OpenSplat's default
    seed_points: {min: 10000, max: 2000000, default: 125000},
    validate: {min: 0, max: 1, default: 0}
});
function settings(value) {
    if (!value || typeof value !== 'object' || Object.keys(value).some(key => !LEVERS[key])) throw new Error('Invalid training settings');
    const out = {};
    for (const [key, rule] of Object.entries(LEVERS)) {
        const v = value[key];
        if (v === undefined) { if (rule.required) throw new Error('Invalid training settings'); continue; }
        if (!Number.isInteger(v) || v < rule.min || v > rule.max || (rule.zero && v > 0 && v < rule.minNonZero)) throw new Error('Invalid training settings');
        out[key] = v;
    }
    return out;
}
// Settings with OpenSplat defaults filled in: what preparation and the launcher actually run with.
function effective(value) {
    const out = {};
    for (const [key, rule] of Object.entries(LEVERS)) out[key] = value[key] !== undefined ? value[key] : rule.default;
    return out;
}
function trainingMatches(training, wanted) {
    return !!training && ['sh_degree', 'max_gaussians', 'densify_until', 'validate'].every(key => training[key] === wanted[key]);
}
module.exports = {LEVERS, settings, effective, trainingMatches};
