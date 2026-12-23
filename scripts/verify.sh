#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO_ROOT"

BUILD_LOG="$(mktemp /tmp/poise_verify_build.XXXXXX.log)"
DSP_TMPDIR="$(mktemp -d /tmp/poise_verify_dsp.XXXXXX)"
cleanup() {
    rm -f "$BUILD_LOG"
    rm -rf "$DSP_TMPDIR"
}
trap cleanup EXIT

echo "=== [1/4] Strict-concurrency build (./build.sh) ==="
if ! grep -q -- '-strict-concurrency=complete' build.sh; then
    echo "VERIFY FAIL: build.sh no longer passes -strict-concurrency=complete" >&2
    exit 1
fi
if ! grep -q 'static let maxBands = 24' Sources/AudioEngine.swift; then
    echo "VERIFY FAIL: Sources/AudioEngine.swift missing 'static let maxBands = 24'" >&2
    exit 1
fi

set +e
./build.sh >"$BUILD_LOG" 2>&1
BUILD_RC=$?
set -e
cat "$BUILD_LOG"

if [[ "$BUILD_RC" -ne 0 ]]; then
    echo "VERIFY FAIL: ./build.sh exited with code $BUILD_RC" >&2
    exit "$BUILD_RC"
fi

if grep -En '(:[0-9]+:[0-9]+: warning:|^warning:)' "$BUILD_LOG"; then
    echo "VERIFY FAIL: compiler warning(s) detected during ./build.sh" >&2
    exit 1
fi

BIN_PATH="build/Poise.app/Contents/MacOS/Poise"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "VERIFY FAIL: expected executable not found at $BIN_PATH" >&2
    exit 1
fi
echo "[OK] Build succeeded with 0 errors and 0 compiler warnings."

echo ""
echo "=== [2/4] Pure-Swift DSP characterization check (incl. piecewise F-14 headroom) ==="
if [[ -z "${SDK_PATH:-}" ]]; then
    if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]]; then
        SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
    else
        SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
    fi
fi

python3 - "$DSP_TMPDIR" <<'PY'
import os, re, sys

td = sys.argv[1]

with open("Sources/MixFixerEngine.swift", encoding="utf-8") as f:
    mf = f.read()

m = re.search(
    r'(nonisolated\s+static\s+let\s+bandCount.*?static\s+let\s+bandSpecs:\s*\[BandSpec\]\s*=\s*\[.*?\n    \])',
    mf,
    re.S,
)
if not m:
    sys.exit("VERIFY FAIL: could not extract MixFixerEngine F-14 constants & bandSpecs block")

with open(os.path.join(td, "MixFixerMath.swift"), "w", encoding="utf-8") as out:
    out.write("import Foundation\n\nenum MixFixerMathCheck {\n")
    out.write(m.group(1))
    out.write("\n}\n")

with open("Sources/EQPreset.swift", encoding="utf-8") as f:
    eq_src = f.read()
with open("Sources/OutputProfile.swift", encoding="utf-8") as f:
    op_src = f.read()

if not re.search(r'\blet\s+xm5Baseline\s*:', eq_src) or not re.search(r'\bcase\s+xm5\b', op_src):
    sys.exit("VERIFY FAIL: missing xm5Baseline in EQPreset.swift or case xm5 in OutputProfile.swift")

with open(os.path.join(td, "BaselineAlias.swift"), "w", encoding="utf-8") as out:
    out.write("let verifyXM5Baseline: [EQBand] = xm5Baseline\n")
    out.write("let verifyXM5Profile: OutputProfile = .xm5\n")

with open(os.path.join(td, "main.swift"), "w", encoding="utf-8") as out:
    out.write(r'''
import Foundation

func runDSPCharacterization() -> Int {
var failures = 0
func expect(_ name: String, _ actual: Double, _ expected: Double, tol: Double = 1e-5) {
    if !actual.isFinite || abs(actual - expected) > tol {
        fputs(String(format: "DSP FAIL [%@]: got %.9f, expected %.9f (tol %.1e)\n", name, actual, expected, tol), stderr)
        failures += 1
    }
}
func expectCond(_ name: String, _ ok: Bool) {
    if !ok {
        fputs("DSP FAIL [\(name)]\n", stderr)
        failures += 1
    }
}

// 1. Constant-Q bandwidth & Apple RBJ prewarping
let qExpected: [(Float, Float, Double, Double, Double)] = [
    (0.70, 105,   48000, 1.916852951, 1.916792631),
    (2.46, 2448,  48000, 0.582496703, 0.572578967),
    (5.81, 6110,  48000, 0.248006910, 0.222399160),
    (0.70, 10000, 44100, 1.916852951, 1.331066847),
    (0.70, 10000, 48000, 1.916852951, 1.414470673),
    (2.46, 2448,  96000, 0.582496703, 0.580007732),
]
for (q, f, sr, expBW, expPW) in qExpected {
    let bw = EQPreset.constantQBandwidth(forQ: q)
    let pw = EQPreset.applePrewarpedBandwidth(constQBandwidth: bw, frequency: f, sampleRate: sr)
    expect("constQ(\(q))", Double(bw), expBW)
    expect("prewarp(\(q),\(Int(f)),\(Int(sr)))", Double(pw), expPW)
}

// 2. XM5 baseline & Desktop 2.1 baseline curve magnitudes
expectCond("XM5 baseline count == 10", verifyXM5Baseline.count == 10)
expectCond("OutputProfile XM5 matches baseline", verifyXM5Profile.baseline == verifyXM5Baseline)
expectCond("Desktop baseline count == 6", desktopSpeakerBaseline.count == 6)
expectCond("OutputProfile desktop matches baseline", OutputProfile.desktopSpeakers.baseline == desktopSpeakerBaseline)

let freqs: [Double] = [30, 63, 105, 173, 500, 1000, 2448, 3028, 6110, 10000, 16000]
let expXM5_48: [Double] = [
    -3.341924652, -3.338693292, -4.275058449, -5.805886817, 0.350813094,
     2.734563778,  5.961023308, -0.687904430, -1.698889381, 2.487264504, 4.722068188,
]
let expXM5_44: [Double] = [
    -3.341926511, -3.338702555, -4.275085757, -5.806027157, 0.350136558,
     2.734134624,  5.967450901, -0.707948146, -1.735465671, 2.485820424, 4.784595448,
]
let expDesk_48: [Double] = [
    -2.116406502, -2.406455853, -2.647665709, -3.202739340, 0.445614473,
     0.514434346,  2.157949804,  2.527280995,  0.846032385, 1.182450069, 1.959328956,
]
let gotXM5_48 = FrequencyResponse.responseDB(bands: verifyXM5Baseline, globalGainDB: 0, sampleRate: 48000, freqs: freqs)
let gotXM5_44 = FrequencyResponse.responseDB(bands: verifyXM5Baseline, globalGainDB: 0, sampleRate: 44100, freqs: freqs)
let gotDesk_48 = FrequencyResponse.responseDB(bands: desktopSpeakerBaseline, globalGainDB: 0, sampleRate: 48000, freqs: freqs)
for i in freqs.indices {
    expect("XM5_48@\(Int(freqs[i]))Hz", gotXM5_48[i], expXM5_48[i])
    expect("XM5_44@\(Int(freqs[i]))Hz", gotXM5_44[i], expXM5_44[i])
    expect("Desk_48@\(Int(freqs[i]))Hz", gotDesk_48[i], expDesk_48[i])
}

// 3. Headroom preamp offsets
let natXM5  = EQPreset.natural.resolved(baseline: verifyXM5Baseline)
let hhXM5   = EQPreset.hipHop.resolved(baseline: verifyXM5Baseline)
let trXM5   = EQPreset.trap.resolved(baseline: verifyXM5Baseline)
let natDesk = EQPreset.natural.resolved(baseline: desktopSpeakerBaseline)
let preampExpected: [(String, EQPreset, Double, Double)] = [
    ("flat",    EQPreset.flat,  0.000000000,  0.000000000),
    ("natXM5",  natXM5,        -7.740264893, -7.745344162),
    ("hhXM5",   hhXM5,         -7.742090225, -7.747164249),
    ("trXM5",   trXM5,         -7.732760906, -7.737862110),
    ("voice",   EQPreset.voice,-3.321706772, -3.333200455),
    ("natDesk", natDesk,       -4.027107239, -4.025990486),
]
for (name, preset, exp48, exp44) in preampExpected {
    expect("preamp(\(name),48k)", Double(preset.preampOffsetDB(sampleRate: 48000)), exp48)
    expect("preamp(\(name),44.1k)", Double(preset.preampOffsetDB(sampleRate: 44100)), exp44)
}

// 4. ISO 226:2023 LoudnessCompensation
let c80 = LoudnessCompensation.contourDB(phon: 80)
let c60 = LoudnessCompensation.contourDB(phon: 60)
expect("ISO226 c80[1kHz]", c80[17], 80.0, tol: 1e-9)
expect("ISO226 c60[63Hz]", c60[5], 85.802666091)
expect("ISO226 c60[1kHz]", c60[17], 60.0, tol: 1e-9)
expect("ISO226 c60[10kHz]", c60[27], 73.229691252)

let shelfExpected: [(Double, Double, Double)] = [
    (80.0, 0.000000000, 0.000000000),
    (70.0, 3.781307574, 1.040442241),
    (60.0, 6.000000000, 2.053415095),
    (50.0, 6.000000000, 3.000000000),
    (40.0, 6.000000000, 3.000000000),
]
for (phon, expLow, expHigh) in shelfExpected {
    let g = LoudnessCompensation.shelfGains(phon: phon, sampleRate: 48000)
    expect("shelfLow(\(Int(phon)))", g.low, expLow)
    expect("shelfHigh(\(Int(phon)))", g.high, expHigh)
}

// 5. Locked M/S v2 F-14 band-spec & exact piecewise headroom / loudness coupling (S3-04)
expectCond("MixFixer bandCount == 8", MixFixerMathCheck.bandCount == 8)
expectCond("MixFixer msBandCount == 16", MixFixerMathCheck.msBandCount == 16)
expectCond("MixFixer bandSpecs.count == 8", MixFixerMathCheck.bandSpecs.count == 8)
expect("MixFixer f14LowMidMaxBoostDB", Double(MixFixerMathCheck.f14LowMidMaxBoostDB), 3.5, tol: 1e-9)
expect("MixFixer f14HighMaxBoostDB", Double(MixFixerMathCheck.f14HighMaxBoostDB), 5.5, tol: 1e-9)
expect("MixFixer f14MinCutDB", Double(MixFixerMathCheck.f14MinCutDB), -8.0, tol: 1e-9)
expect("MixFixer f14SplitHz", MixFixerMathCheck.f14SplitHz, 2150.0, tol: 1e-9)
let expectedMFFreqs: [Float] = [50, 125, 280, 650, 1500, 3200, 6500, 11000]
expectCond("MixFixer center frequencies", MixFixerMathCheck.bandSpecs.map(\.freq) == expectedMFFreqs)

let f14Ceil100: (Double) -> Double = { FrequencyResponse.f14CeilingDB(at: $0, scale: 1.0) }
let f14Ceil060: (Double) -> Double = { FrequencyResponse.f14CeilingDB(at: $0, scale: 0.6) }

let preFlatF14_100 = EQPreset.preampOffsetDB(forBands: [], sampleRate: 48000, extraCeilingDB: f14Ceil100)
let preNatF14_100  = EQPreset.preampOffsetDB(forBands: natXM5.bands, sampleRate: 48000, extraCeilingDB: f14Ceil100)
let preNatF14_060  = EQPreset.preampOffsetDB(forBands: natXM5.bands, sampleRate: 48000, extraCeilingDB: f14Ceil060)
let preHHF14_060_44 = EQPreset.preampOffsetDB(forBands: hhXM5.bands, sampleRate: 44100, extraCeilingDB: f14Ceil060)
expect("preFlatF14_100 (exact -(5.5+1.5))", Double(preFlatF14_100), -7.000000000)
expect("preNatF14_100 (exact natXM5 - 5.5)", Double(preNatF14_100), -13.240264893)
expect("preNatF14_060 (exact natXM5 - 3.3)", Double(preNatF14_060), -11.040264893)
expect("F-14 headroom recovery 60% vs 100%", Double(preNatF14_060 - preNatF14_100), 2.200000000)
expect("preHHF14_060_44", Double(preHHF14_060_44), -11.047164249)

// Low-band peak (<= 2150 Hz) reserves exact +3.5 dB, NOT +5.5 dB.
let lowPeak = [EQBand(frequency: 500, gain: 8.0, bandwidth: 1.0, filterType: .parametric)]
let preLowBase = EQPreset.preampOffsetDB(forBands: lowPeak, sampleRate: 48000)
let preLowF14  = EQPreset.preampOffsetDB(forBands: lowPeak, sampleRate: 48000, extraCeilingDB: f14Ceil100)
expect("F-14 <=2150 Hz reserve == +3.5 dB", Double(preLowBase - preLowF14), 3.500000000, tol: 1e-4)

// Pure -8.0 dB cuts charge 0.0 boost headroom scale; +2.75 dB @ 6.5 kHz requires ~0.50 scale.
let pureCutBands = MixFixerMathCheck.bandSpecs.map {
    EQBand(frequency: $0.freq, gain: -8.0, bandwidth: $0.bandwidthOctaves, filterType: $0.filterType)
}
let cutScale = FrequencyResponse.requiredF14HeadroomScale(midBands: pureCutBands, sideBands: pureCutBands, sampleRate: 48000)
expect("F-14 pure -8 dB cut requiredScale == 0.0", Double(cutScale), 0.0, tol: 1e-6)

let applyNoMF = LoudnessCompensation.apply(
    to: natXM5, volumeDB: -25.0, sampleRate: 48000,
    trackLUFSOffsetDB: -2.0, postCeilingDB: -1.0
)
let applyF14_060 = LoudnessCompensation.apply(
    to: natXM5, volumeDB: -25.0, sampleRate: 48000,
    trackLUFSOffsetDB: -2.0, postCeilingDB: -1.0,
    extraHeadroomCeilingDB: f14Ceil060
)
let applyF14_100 = LoudnessCompensation.apply(
    to: natXM5, volumeDB: -25.0, sampleRate: 48000,
    trackLUFSOffsetDB: -2.0, postCeilingDB: -1.0,
    extraHeadroomCeilingDB: f14Ceil100
)
expect("applyNoMF.phon",    applyNoMF.phon,       70.120799077)
expect("applyNoMF.low",     applyNoMF.lowGainDB,   3.735987655)
expect("applyNoMF.high",    applyNoMF.highGainDB,  1.028073733)
expect("applyF14_060.phon", applyF14_060.phon,    66.809608372)
expect("applyF14_060.low",  applyF14_060.lowGainDB, 4.980536733)
expect("applyF14_060.high", applyF14_060.highGainDB, 1.366479250)
expect("applyF14_100.phon", applyF14_100.phon,    64.366074883)
expect("applyF14_100.low",  applyF14_100.lowGainDB, 5.890186886)
expect("applyF14_100.high", applyF14_100.highGainDB, 1.611933884)

if failures > 0 {
    fputs("VERIFY FAIL: \(failures) DSP characterization assertion(s) failed.\n", stderr)
    return 1
}
print("[OK] DSP characterization passed (prewarp, XM5/desktop curves, preamp, ISO 226 loudness, F-14 piecewise headroom).")
return 0
}

exit(Int32(runDSPCharacterization()))
''')
PY

DSP_SRCS=(
    "Sources/EQPreset.swift"
    "Sources/FrequencyResponse.swift"
    "Sources/LoudnessCompensation.swift"
    "Sources/OutputProfile.swift"
    "$DSP_TMPDIR/MixFixerMath.swift"
    "$DSP_TMPDIR/BaselineAlias.swift"
    "$DSP_TMPDIR/main.swift"
)
DSP_FRAMEWORKS=("-framework" "Foundation" "-framework" "AVFAudio")

swiftc \
    -O \
    -strict-concurrency=complete \
    -target arm64-apple-macos26.0 \
    -sdk "$SDK_PATH" \
    "${DSP_FRAMEWORKS[@]}" \
    -o "$DSP_TMPDIR/dsp_verify" \
    "${DSP_SRCS[@]}"

"$DSP_TMPDIR/dsp_verify"

echo ""
echo "=== [3/4] Slice 3 Locked M/S v2 unit tests & Swift-vs-Python M/S parity ==="
./scripts/test_locked_ms_v2.sh

echo ""
echo "=== [4/4] Graveyard regex scan ==="
python3 - "$BIN_PATH" <<'PY'
import os, re, subprocess, sys

bin_path = sys.argv[1]
pat_file = "scripts/graveyard_patterns.txt"
if not os.path.isfile(pat_file):
    sys.exit(f"VERIFY FAIL: missing {pat_file}")

patterns = []
with open(pat_file, encoding="utf-8") as f:
    for lineno, raw in enumerate(f, 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        try:
            patterns.append((line, re.compile(line)))
        except re.error as e:
            sys.exit(f"VERIFY FAIL: invalid regex in {pat_file}:{lineno} ({line!r}): {e}")

if not patterns:
    print("[OK] Graveyard scan: 0 active patterns (baseline).")
    sys.exit(0)

violations = []

def scan_text(label, text):
    for pat_str, rx in patterns:
        for m in rx.finditer(text):
            line_no = text.count("\n", 0, m.start()) + 1
            line_start = text.rfind("\n", 0, m.start()) + 1
            line_end = text.find("\n", m.end())
            if line_end == -1:
                line_end = len(text)
            snippet = text[line_start:line_end].strip()[:140]
            violations.append(f"  [{pat_str}] {label}:{line_no}: {snippet}")
            break  # one hit per pattern per file is enough

def scan_path_name(relpath):
    for pat_str, rx in patterns:
        if rx.search(relpath):
            violations.append(f"  [{pat_str}] PATH {relpath}")

# 1. Sources/
for root, _, files in os.walk("Sources"):
    for fn in sorted(files):
        rel = os.path.join(root, fn)
        scan_path_name(rel)
        try:
            txt = open(rel, encoding="utf-8", errors="replace").read()
        except OSError as e:
            sys.exit(f"VERIFY FAIL: could not read {rel}: {e}")
        scan_text(rel, txt)

# 2. Resources/ (filenames + text files)
TEXT_EXTS = {".txt", ".json", ".plist", ".md", ".xml", ".strings", ".yaml", ".yml", ".csv"}
for root, _, files in os.walk("Resources"):
    for fn in sorted(files):
        rel = os.path.join(root, fn)
        scan_path_name(rel)
        _, ext = os.path.splitext(fn)
        if ext.lower() in TEXT_EXTS:
            txt = open(rel, encoding="utf-8", errors="replace").read()
            scan_text(rel, txt)

# 3. build.sh
scan_text("build.sh", open("build.sh", encoding="utf-8", errors="replace").read())

# 4. Built binary: `strings` + UTF-8 printable runs (catches non-ASCII & symbol-table hits)
strings_out = subprocess.check_output(["strings", bin_path]).decode("utf-8", "replace")
scan_text(f"strings({bin_path})", strings_out)

raw_bin = open(bin_path, "rb").read()
utf8_runs = "\n".join(
    m.decode("utf-8", "ignore")
    for m in re.findall(
        rb'(?:[\x20-\x7e]|[\xc2-\xdf][\x80-\xbf]|[\xe0-\xf4][\x80-\xbf]{2}|[\xf0-\xf4][\x80-\xbf]{3}){4,}',
        raw_bin,
    )
)
scan_text(f"utf8-strings({bin_path})", utf8_runs)

if violations:
    print(f"VERIFY FAIL: {len(violations)} graveyard match(es) found:", file=sys.stderr)
    for v in violations:
        print(v, file=sys.stderr)
    sys.exit(1)

print(f"[OK] Graveyard scan passed ({len(patterns)} active patterns, 0 matches).")
PY

echo ""
echo "=== ALL VERIFY CHECKS PASSED ==="
