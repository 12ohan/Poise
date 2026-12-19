#!/usr/bin/env bash
# One-time sudo deep hardware audit for Apple Silicon DRAM bandwidth & power.
# Measures exact Apple Memory Controller (AMC Stats) per-client DRAM traffic
# (ANE, MCPU/PCPU, GPU, and Total DCS RD/WR), ANE/DRAM/GPU power (mW), and GPU throttles
# while Poise Mix-Fixer is running live.
#
# Usage:
#   sudo ./scripts/audit_ram_bw.sh [seconds]   # default: 15 seconds
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "Please run with sudo: sudo $0 ${1:-15}" >&2
    exit 1
fi

SAMPLES="${1:-15}"
LOG_DIR="${SUDO_USER:+/Users/$SUDO_USER}/Library/Logs/Poise"
[[ -z "${SUDO_USER:-}" ]] && LOG_DIR="$HOME/Library/Logs/Poise"
mkdir -p "$LOG_DIR"
OUT_LOG="$LOG_DIR/sudo_ram_bw_audit.txt"
PROBE_BIN="/tmp/poise_sudo_amc_probe"
PROBE_SRC="/tmp/poise_sudo_amc_probe.swift"

cat << 'SWIFT' > "$PROBE_SRC"
import Foundation

typealias CopyGroupFn = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
typealias MergeFn = @convention(c) (CFMutableDictionary, CFDictionary, CFTypeRef?) -> Void
typealias CreateSubFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?, UInt64, CFTypeRef?) -> UnsafeMutableRawPointer?
typealias CreateSamplesFn = @convention(c) (UnsafeMutableRawPointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
typealias CreateDeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
typealias GetStrFn = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
typealias GetIntFn = @convention(c) (CFDictionary, Int32) -> Int64
typealias GetFormatFn = @convention(c) (CFDictionary) -> UInt8

let h = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW)!
let copyGroup = unsafeBitCast(dlsym(h, "IOReportCopyChannelsInGroup"), to: CopyGroupFn.self)
let mergeCh = unsafeBitCast(dlsym(h, "IOReportMergeChannels"), to: MergeFn.self)
let createSub = unsafeBitCast(dlsym(h, "IOReportCreateSubscription"), to: CreateSubFn.self)
let createSamples = unsafeBitCast(dlsym(h, "IOReportCreateSamples"), to: CreateSamplesFn.self)
let createDelta = unsafeBitCast(dlsym(h, "IOReportCreateSamplesDelta"), to: CreateDeltaFn.self)
let getGroup = unsafeBitCast(dlsym(h, "IOReportChannelGetGroup"), to: GetStrFn.self)
let getName = unsafeBitCast(dlsym(h, "IOReportChannelGetChannelName"), to: GetStrFn.self)
let getUnit = unsafeBitCast(dlsym(h, "IOReportChannelGetUnitLabel"), to: GetStrFn.self)
let getInt = unsafeBitCast(dlsym(h, "IOReportSimpleGetIntegerValue"), to: GetIntFn.self)
let getFmt = unsafeBitCast(dlsym(h, "IOReportChannelGetFormat"), to: GetFormatFn.self)

func toMj(_ v: Int64, _ u: String) -> Double {
    switch u.trimmingCharacters(in: .whitespaces) {
    case "nJ": return Double(v) / 1e6
    case "uJ": return Double(v) / 1e3
    case "mJ": return Double(v)
    case "J":  return Double(v) * 1e3
    default:   return Double(v)
    }
}

let nSamples = (CommandLine.arguments.count > 1) ? (Int(CommandLine.arguments[1]) ?? 15) : 15
let amcRaw = copyGroup("AMC Stats" as CFString, "Perf Counters" as CFString, 0, 0, 0)!.takeRetainedValue()
let engRaw = copyGroup("Energy Model" as CFString, nil, 0, 0, 0)!.takeRetainedValue()
let gpuRaw = copyGroup("GPU Stats" as CFString, nil, 0, 0, 0)!.takeRetainedValue()

let merged = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, amcRaw)!
mergeCh(merged, engRaw, nil)
mergeCh(merged, gpuRaw, nil)

var sdOut: Unmanaged<CFMutableDictionary>? = nil
let sub = createSub(nil, merged, &sdOut, 0, nil)!
let sd = sdOut!.takeRetainedValue()

setbuf(stdout, nil)
var loggedUnitSanity = false

var prev = createSamples(sub, sd, nil)!.takeRetainedValue()
var prevT = CFAbsoluteTimeGetCurrent()

for tick in 1...nSamples {
    usleep(1_000_000)
    let curr = createSamples(sub, sd, nil)!.takeRetainedValue()
    let now = CFAbsoluteTimeGetCurrent()
    let dt = max(now - prevT, 1e-4)
    let delta = createDelta(prev, curr, nil)!.takeRetainedValue() as NSDictionary
    prev = curr
    prevT = now

    var aneBytes: Double = 0
    var cpuBytes: Double = 0
    var gpuBytes: Double = 0
    var totBytes: Double = 0
    var aneMj: Double = 0
    var dramMj: Double = 0
    var gpuMj: Double = 0
    var throt: Int64 = 0
    var seenDCSUnits = Set<String>()
    var matchedCPUChannels = 0

    if let arr = delta["IOReportChannels"] as? NSArray {
        for item in arr {
            guard let c = item as? NSDictionary else { continue }
            let grp = getGroup(c)?.takeUnretainedValue() as String? ?? ""
            let name = getName(c)?.takeUnretainedValue() as String? ?? ""
            let unit = (getUnit(c)?.takeUnretainedValue() as String? ?? "").trimmingCharacters(in: .whitespaces)
            let fmt = getFmt(c)
            guard fmt == 1 else { continue }
            let v = getInt(c, 0)
            if grp == "AMC Stats" {
                // ANE-6: Apple Silicon AMC DCS channels report unit "B" (bytes); treat "B" or "*byte*" as 1.0 (not 64.0!).
                let mult: Double = (unit == "B" || unit.lowercased().contains("byte")) ? 1.0 : 64.0
                let up = name.uppercased()
                if (up.contains("ANE ") || up.contains("ANEXL ")) && up.contains("DCS ") {
                    seenDCSUnits.insert("\(unit)->x\(Int(mult))")
                    aneBytes += Double(v) * mult
                } else if (up.contains("MCPU") || up.contains("PCPU")) && up.contains("DCS ") {
                    seenDCSUnits.insert("\(unit)->x\(Int(mult))")
                    matchedCPUChannels += 1
                    cpuBytes += Double(v) * mult
                } else if (up.contains("GFX ") || up.contains("GFXC ")) && up.contains("DCS ") {
                    seenDCSUnits.insert("\(unit)->x\(Int(mult))")
                    gpuBytes += Double(v) * mult
                } else if up == "TOTAL DCS RD" || up == "TOTAL DCS WR" {
                    seenDCSUnits.insert("\(unit)->x\(Int(mult))")
                    totBytes += Double(v) * mult
                }
            } else if grp == "Energy Model" {
                if name.hasPrefix("ANE") { aneMj += toMj(v, unit) }
                else if name.hasPrefix("DRAM") || name.hasPrefix("DCS") { dramMj += toMj(v, unit) }
                else if name == "GPU Energy" { gpuMj += toMj(v, unit) }
            } else if grp == "GPU Stats" && name.trimmingCharacters(in: .whitespaces) == "Throttle Counter Total" {
                throt += v
            }
        }
    }

    if !loggedUnitSanity {
        loggedUnitSanity = true
        let unitSummary = seenDCSUnits.sorted().joined(separator: ", ")
        print("AMC DCS unit sanity: [\(unitSummary)] (MCPU/PCPU channels matched: \(matchedCPUChannels))")
        print(String(format: "%-5s | %10s | %10s | %10s | %10s | %9s | %9s | %9s | %6s",
                     "Tick", "ANE DRAM", "CPU DRAM", "GPU DRAM", "TOT DRAM", "ANE mW", "DRAM mW", "GPU W", "Throt"))
        print(String(repeating: "-", count: 101))
    }

    let aneMBs = (aneBytes / dt) / (1024.0 * 1024.0)
    let cpuMBs = (cpuBytes / dt) / (1024.0 * 1024.0)
    let gpuGBs = (gpuBytes / dt) / (1024.0 * 1024.0 * 1024.0)
    let totGBs = (totBytes / dt) / (1024.0 * 1024.0 * 1024.0)
    print(String(format: "%2d/%2d | %7.2fMB/s | %7.2fMB/s | %7.2fGB/s | %7.2fGB/s | %7.0fmW | %7.0fmW | %7.2fW | %6lld",
                 tick, nSamples, aneMBs, cpuMBs, gpuGBs, totGBs, aneMj / dt, dramMj / dt, (gpuMj / dt) / 1000.0, throt))
}

Unmanaged<AnyObject>.fromOpaque(sub).release()
dlclose(h)
SWIFT

SDK_PATH="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
[[ ! -d "$SDK_PATH" ]] && SDK_PATH=$(xcrun --sdk macosx --show-sdk-path)
swiftc -O -sdk "$SDK_PATH" "$PROBE_SRC" -o "$PROBE_BIN"
echo "=== Poise Apple Silicon Sudo AMC Hardware RAM-Bandwidth Audit ($(date)) ===" | tee "$OUT_LOG"
"$PROBE_BIN" "$SAMPLES" | tee -a "$OUT_LOG"
rm -f "$PROBE_SRC" "$PROBE_BIN"
echo "Saved audit log -> $OUT_LOG"
