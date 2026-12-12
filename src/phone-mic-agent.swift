// Phone Mic agent: the executable of Phone Mic.app, started at login by a LaunchAgent (through
// `open -W`, KeepAlive; its label is PhoneMicAgentLabel in Info.plist).
//
// Every adb CONNECTION of an Android phone becomes its own Mac microphone, named "<phone> <transport>"
// ("Pixel 8a USB", "Pixel 2XL WIFI"). A phone on both USB and Wi-Fi has two mics and the user picks:
// there is no automatic USB preference, because USB streaming is unreliable on some phones (the
// Pixel 2 XL's cable drops) while it is fine for plain adb.
// Mics come from a fixed pool of generic drivers (slots 1..N, one PhoneMic<N>.driver each). For a new
// connection the agent takes a free slot, names its input after the connection (the driver's box
// name, kept in the driver's storage) and shows it (the box is "acquired"). Then it runs Homebrew's
// scrcpy as a child (audio only, the phone's microphone, raw PCM written as WAV to a FIFO), reads the
// PCM and plays it with an AUHAL output unit into the slot's hidden "Phone Mic feed <N>", which the
// driver loops back into the named input. One process for all connections. Every connection streams the whole time it is on adb: two scrcpy captures of
// one phone both get audio (tested 2026-12-07 on the Pixel 2 XL, three at once), so a phone on USB
// and Wi-Fi can feed both mics, and nothing needs to start on demand.
// When the pool is full, a further connection waits (shown in the menu) until a slot frees.
// Why a mic outlives its connection: hiding a device kills any recording from it (a recording app's capture
// stopped with "Device died" when a flaky USB cable dropped for 40 s, 2026-12-05). So a connection
// that goes away keeps its mic, silent, for graceSeconds, and one that returns within that reuses the
// slot. A shown mic is never renamed (its name is fixed by its connection); a slot is named only while
// hidden. The same goes for the agent itself: stopping or restarting it (every deploy) touches no
// CoreAudio and leaves the mics shown. SIGTERM only stops scrcpy; the next start reuses each shown box
// whose name matches a current connection and hides the others after graceSeconds (adoptShownBoxes).
// (The coreaudiod hangs of 2026-12-05 and 2026-12-07 were the driver calling back into coreaudiod
// from inside a property set; fixed in driver/build-driver.sh.)
// Noise mode, per phone (ro.serialno, kept in UserDefaults), chosen in the phone's menu: None (the
// plain mic, the default), Phone (Android's voice-communication source: the phone's own AEC/NS/AGC;
// switching to or from it restarts scrcpy) or RNNoise (xiph RNNoise, statically linked, run on the Mac:
// the FIFO reader thread averages L+R to mono, denoises 480-sample frames with one DenoiseState per
// stream and writes the result to both channels before the ring, so the realtime render callback is
// untouched; no VAD gate, the denoised output is used as is. It applies live, no restart).
// Wireless adb: utiliti on the phone switches it on and off. The adb server (a launchd job attributed to
// Phone Mic, which has Local Network allowed) does the mDNS discovery and `adb mdns services` lists
// what it found; the agent reads that list every poll (about 20 ms) and runs `adb connect` itself for a
// phone that is not connected yet (the server's own auto-connect did not work here). Discovery runs
// last in each poll, after the existing connections have their slots and streams, so it can never
// delay a stream (at app start the first stream used to wait about 6 s for two dns-sd browses).
// Never starts an adb server: every adb client the agent runs, and each scrcpy (which runs adb), has
// ADB_SERVER_SOCKET=tcp:127.0.0.1:5037, so a missing server is a failed call, not a new server.
// Menu bar icon: the main thread runs NSApplication and draws an NSStatusItem (template images from
// Resources: idle/dimmed, live, paused, needs attention) with a menu of the mics. The poll loop runs
// on its own thread, which owns every Slot; after each iteration it hands the main thread an immutable
// Snapshot, and the UI reads only that (no CoreAudio or adb calls from the UI). Menu actions only
// enqueue a Command, which the poll thread applies at the start of its next iteration (send() also
// wakes its sleep). Mute is per mic (phone and transport), a mic button on each mic's row in the menu (a
// custom-view item; the click only enqueues a Command). Every mic starts muted, and a muted mic does
// not stream (no scrcpy runs for it); an unmute is kept in UserDefaults (unmutedKey), so it survives
// agent restarts and reconnects. When a mic first appears for a connection, a notification says so,
// with an Unmute button. Problems (adb server down, a
// driver not loaded, a connection waiting for a slot) show as the attention icon; a notification goes
// out once per episode for adb down or a driver not loaded once it has lasted alertAfterSeconds.
// Polls adb every 3 s (a short-lived adb client each time). CoreAudio is touched when a slot is shown
// or hidden, when a stream starts or stops, and when a device-list listener fires: never polled in a
// tight loop, which once hung coreaudiod.
// The driver keeps the box's acquired state and name in its own storage, so after a coreaudiod restart
// or a reboot each box returns as it was. The one gap: a storage write is queued, so one lost when
// coreaudiod is force-killed right after a slot is named leaves the old name until the slot is hidden.
import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import Synchronization
import UserNotifications

// ---- configuration ----------------------------------------------------------------------------
// Read from the app's Info.plist, so one build can be installed under another set of names (log
// folder, LaunchAgent labels) without a recompile. The defaults are what `make install` sets.
// PhoneMicUSBLoggerLabel has no default: the USB drop logger is an optional extra script outside this
// repo, and the menu offers its switch only when the key is set.
func plistString(_ key: String) -> String? {
    guard let v = Bundle.main.object(forInfoDictionaryKey: key) as? String, !v.isEmpty else { return nil }
    return v
}
func plistPath(_ key: String, _ fallback: String) -> String {
    NSString(string: plistString(key) ?? fallback).expandingTildeInPath
}
/// Logs: phone-mic.log (this agent) and adb-server.log (the adb server job) live here.
let logDir = plistPath("PhoneMicLogDir", "~/Library/Logs/PhoneMic")
/// The single-instance lock file, and the USB drop logger's on flag, live here.
let supportDir = plistPath("PhoneMicSupportDir", "~/Library/Application Support/PhoneMic")
/// LaunchAgent label of this app's own job.
let agentLabel = plistString("PhoneMicAgentLabel") ?? "net.aioue.phonemic"
/// LaunchAgent label of the adb server job (see adbServerUp below).
let adbServerLabel = plistString("PhoneMicAdbServerLabel") ?? "net.aioue.phonemic.adb-server"
/// LaunchAgent label of the optional USB drop logger; nil hides its menu item.
let usbLoggerLabel = plistString("PhoneMicUSBLoggerLabel")
/// `~` form of logDir for text shown to the user.
let logDirShown = logDir.hasPrefix(NSHomeDirectory()) ? "~" + logDir.dropFirst(NSHomeDirectory().count) : logDir

let adbPath = "/opt/homebrew/bin/adb"
let scrcpyPath = "/opt/homebrew/bin/scrcpy"
// Why ADB_SERVER_SOCKET and why 127.0.0.1, not localhost or the default: an adb client forks its own
// server whenever it finds none on a "local" server socket (the default, or a host of "localhost"
// or empty). With an explicit tcp:127.0.0.1 address adb treats the server as remote and fails with
// "cannot start server on remote host" instead. adbServerUp() is checked once per poll, but a poll
// makes many adb calls over several seconds, and the launchd server (adbServerLabel) can go
// away in between (`adb kill-server`, a reinstall); without this the next call would fork a server
// owned by Phone Mic. scrcpy runs `adb start-server` itself at startup, so it needs it too. Set
// before any Process is created, so every child (adb, scrcpy) inherits it.
let adbServerSocket = "tcp:127.0.0.1:5037"
setenv("ADB_SERVER_SOCKET", adbServerSocket, 1)
// scrcpy runs adb by name from PATH, and a LaunchServices-started app's PATH has no /opt/homebrew/bin
// ("Command not found: [adb], [start-server]"); ADB is scrcpy's documented override.
setenv("ADB", adbPath, 1)
// scrcpy's SDL would otherwise set its process's activation policy to "regular", which puts a
// "scrcpy" icon in the Dock for every stream; this hint keeps it a background process.
setenv("SDL_MAC_BACKGROUND_APP", "1", 1)

/// Whether an adb server is listening on 127.0.0.1:5037. The server is the LaunchAgent
/// adbServerLabel; an adb client that started one itself would make it belong to Phone Mic
/// (and macOS would ask whether Phone Mic may use a removable volume, again after every rebuild).
/// ADB_SERVER_SOCKET (above) stops clients doing that. Without a server every adb call now fails and
/// every phone would look gone, so the main loop waits while this is false.
func adbServerUp() -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = in_port_t(5037).bigEndian
    a.sin_addr.s_addr = inet_addr("127.0.0.1")
    return withUnsafePointer(to: &a) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
        }
    }
}
let pollSeconds = 3.0
// Minimum gap between `adb connect` attempts to one phone. `adb mdns services` is read every poll
// (cheap), but a phone advertised that is not paired or not reachable would otherwise be tried, with a
// 5 s timeout blocking the poll thread, every 3 s. A changed ip:port (Wireless debugging picks a new
// port per toggle) is tried at once.
let connectRetrySeconds = 20.0
// Between restarts of a scrcpy that exited (phone asleep, adb hiccup), so a phone that refuses the
// capture is not hammered every poll.
// scrcpy 5.0.1 could also crash (SIGSEGV) in a start-up race: when the phone answered before the
// recorder thread had allocated its output context, the demuxer thread added the audio stream to a
// NULL context (avformat_new_stream from sc_recorder_audio_packet_sink_open; 2 of 3 agent restarts
// with a warm phone, 2026-12-07; https://github.com/Genymobile/scrcpy/issues/7181). Nothing had
// streamed yet, so the agent retried such a crash after 1.5 s instead. scrcpy 5.1 opens the recorder's output before the demuxers start (PR #7180,
// commit c5048670df), so that retry is gone: two scrcpy started at once on one phone over Wi-Fi,
// with 8 busy threads, crashed 6 times in 17 starts with 5.0.1 and 0 times in 40 with 5.1
// (2026-12-12). With 5.0.1 a crash now waits this long.
let restartBackoffSeconds = 10.0
// A running scrcpy that has delivered no audio this long is restarted. Normal delivery is every
// ~20 ms and Wi-Fi's first audio took 3.4 s, so 20 s is clearly stuck. Since scrcpy 5.1 the phone's
// side also gives up when a send to the Mac blocks for 10 s (a half-open USB or Wi-Fi link) and
// scrcpy exits, which the backoff above handles; this still covers a capture that stalls on the phone.
let stalledAfterSeconds = 20.0
// How long a vanished connection keeps its mic. Long enough for a USB re-plug, a cable glitch or a
// Wi-Fi reconnect, without a dead phone lingering for long.
let graceSeconds = 60.0
// Set in Info.plist (PhoneMicSlots): how many PhoneMic<N>.driver slots are installed.
let slotCount = (Bundle.main.object(forInfoDictionaryKey: "PhoneMicSlots") as? Int) ?? 4
// The FIFOs scrcpy writes into, one per stream. Emptied at start: a FIFO left by a killed agent is
// only a name, but it should not pile up.
let fifoDir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-mic")
// Built by the build from scrcpy-recorder-priority.c into Resources; nil outside the bundle.
let recorderPriorityLib = Bundle.main.path(forResource: "scrcpy-recorder-priority", ofType: "dylib")

// ---- the log file ---------------------------------------------------------------------------
// The agent owns <logDir>/phone-mic.log: it opens the file itself and dup2s it onto
// fds 1 and 2, so its own lines and every scrcpy it starts (Process hands the children fds 1 and 2)
// land in it. Not launchd's StandardOutPath or `open --stdout`: a launchd-opened file cannot be rotated from inside, and an outside rotation (newsyslog renames; the
// macOS one has no copytruncate) would leave this long-running process writing to the renamed file.
// Rotation: the first log line of a new local day, or a file past logMaxBytes, shifts
// phone-mic.log -> .1 -> .2 (the old .2 is dropped) and reopens, so at most three files and three days
// are kept. A scrcpy that was already running keeps writing to the file it inherited (now .1 or .2)
// until its next restart (restarts are routine: a stalled stream, a noise-mode change, a deploy);
// that is only its occasional message, the agent's own lines are what fill the log.
let logPath = logDir + "/phone-mic.log"
// Old files kept beside the current one: today plus the two previous days.
let logOldFiles = 2
// Size cap on top of the daily rotation. A normal day is about 0.2 MB (1.3 MB over six days, measured
// 2026-12-12); 10 MB is 50 times that, so only a runaway (a scrcpy start/crash loop) reaches it, and
// the three-file worst case stays near 30 MB.
let logMaxBytes: off_t = 10 << 20
let logLock = NSLock()
let logDayFormat = DateFormatter()
logDayFormat.dateFormat = "yyyy-MM-dd"
let logStampFormat = DateFormatter()
logStampFormat.dateFormat = "yyyy-MM-dd HH:mm:ss"
// Local day of the file's content, so a file left by yesterday's run is rotated at the first line.
var logDay = ""

/// Opens the log (append) and makes it fds 1 and 2. If it cannot be opened they stay as they were.
func attachLogFile() {
    let fd = open(logPath, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    guard fd >= 0 else { return }
    dup2(fd, 1); dup2(fd, 2)
    close(fd)
}

/// Shifts the old logs up one and starts a new file. Caller holds logLock.
func rotateLog() {
    for i in stride(from: logOldFiles, through: 1, by: -1) {
        let from = i == 1 ? logPath : "\(logPath).\(i - 1)"
        rename(from, "\(logPath).\(i)")  // replaces the target; fails harmlessly if `from` is missing
    }
    attachLogFile()
}

/// Called once at start, after the single-instance lock.
func startLogFile() {
    try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
    var st = stat()
    if stat(logPath, &st) == 0 {
        logDay = logDayFormat.string(from: Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)))
    }
    attachLogFile()
}

func log(_ s: String) {
    let now = Date()
    logLock.lock(); defer { logLock.unlock() }
    let day = logDayFormat.string(from: now)
    var st = stat()
    let hasFile = stat(logPath, &st) == 0 && st.st_size > 0
    if logDay.isEmpty { logDay = day }
    if hasFile && (day != logDay || st.st_size >= logMaxBytes) { rotateLog() }
    logDay = day
    print("\(logStampFormat.string(from: now)) \(s)")
    fflush(stdout)
}

// ---- the adb server's log --------------------------------------------------------------------
// The adb server job (adbServerLabel) writes <logDir>/adb-server.log through launchd's
// StandardOutPath. adb cannot reopen it, so it can only rotate when the server restarts, and
// restarting the server drops every phone for a few seconds (and any other adb user on this Mac).
// So Phone Mic never restarts it on its own schedule, only at a moment the user chose that has no
// mic streaming: muting every phone from the menu, or Quit. Even then only when the file is due:
// begun on an earlier day, or past adbLogMaxBytes. launchd creates a new file when it starts the
// server again; the old ones shift to .1 and .2 (three days, like phone-mic.log).
let adbLogPath = logDir + "/adb-server.log"
// About 1 MB a day (6.6 MB over the week before 2026-12-12, mostly usb_osx.cpp errors); 10 MB means
// a runaway, so the next chance is taken even on the same day.
let adbLogMaxBytes: off_t = 10 << 20
let adbJob = "gui/\(getuid())/\(adbServerLabel)"

func adbLogDue() -> Bool {
    var st = stat()
    guard stat(adbLogPath, &st) == 0, st.st_size > 0 else { return false }
    let born = Date(timeIntervalSince1970: TimeInterval(st.st_birthtimespec.tv_sec))
    return !Calendar.current.isDateInToday(born) || st.st_size >= adbLogMaxBytes
}

/// Rotates adb-server.log and restarts the adb server, if the log is due. Blocks for the launchctl
/// call (well under a second); not on the main thread.
func rotateAdbLogIfDue(_ why: String) {
    guard adbLogDue() else { return }
    for i in stride(from: logOldFiles, through: 1, by: -1) {
        rename(i == 1 ? adbLogPath : "\(adbLogPath).\(i - 1)", "\(adbLogPath).\(i)")
    }
    // -k: kill and start again, so launchd opens StandardOutPath afresh.
    let r = run("/bin/launchctl", ["kickstart", "-k", adbJob], stderr: true)
    log("adb-server.log rotated and the adb server restarted (\(why)); launchctl exit \(r.code)")
}

// Children running now (short commands from run() and each stream's scrcpy), stopped on SIGTERM: a
// command in flight when the agent was stopped otherwise outlived it (Process gives each child its own
// process group), and a scrcpy left running would hold its phone's capture.
var children = Set<pid_t>()
let childLock = NSLock()

/// Runs a command and returns its output. On timeout the command is stopped and the output so far
/// is still returned.
@discardableResult
func run(_ path: String, _ args: [String], timeout: TimeInterval = 10, stderr: Bool = false) -> (code: Int32, out: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("phone-mic-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: tmp.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: tmp) }
    guard let h = try? FileHandle(forWritingTo: tmp) else { return (127, "") }
    p.standardOutput = h
    p.standardError = stderr ? h : FileHandle.nullDevice
    do { try p.run() } catch { return (127, "") }
    let pid = p.processIdentifier
    childLock.lock(); children.insert(pid); childLock.unlock()
    defer { childLock.lock(); children.remove(pid); childLock.unlock() }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning && Date() < deadline { usleep(50_000) }
    var code: Int32 = 124
    if p.isRunning {
        p.terminate(); p.waitUntilExit()
        // Makes a stalled poll diagnosable.
        log("timeout: \(path) \(args.prefix(4).joined(separator: " ")) after \(Int(timeout)) s")
    } else { code = p.terminationStatus }
    try? h.close()
    let out = (try? String(contentsOf: tmp, encoding: .utf8)) ?? ""
    return (code, out)
}

/// SIGTERMs processes and waits for them to exit, then SIGKILLs what is left. Waiting matters: a
/// scrcpy still running would hold the phone's capture when the next one starts.
func terminateAndWait(_ pids: [pid_t], seconds: Double = 3) {
    for p in pids where p > 0 { kill(p, SIGTERM) }
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline && pids.contains(where: { $0 > 0 && kill($0, 0) == 0 }) { usleep(50_000) }
    for p in pids where p > 0 && kill(p, 0) == 0 { kill(p, SIGKILL) }
}

// ---- the PhoneMic drivers' boxes and devices ------------------------------------------------

func addr(_ sel: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

/// The object for a UID: a box (kAudioHardwarePropertyTranslateUIDToBox) or a device
/// (kAudioHardwarePropertyTranslateUIDToDevice; it finds hidden devices too, so the hidden feed is
/// looked up this way). nil when there is none (driver not loaded, box not acquired).
func translate(_ uid: String, _ sel: AudioObjectPropertySelector) -> AudioObjectID? {
    var a = addr(sel)
    var obj = AudioObjectID(0)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var cf = uid as CFString
    let r = withUnsafeMutablePointer(to: &cf) {
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a,
                                   UInt32(MemoryLayout<CFString>.size), $0, &size, &obj)
    }
    return r == 0 && obj != kAudioObjectUnknown ? obj : nil
}

/// Shows a slot's devices under `name`, or hides them (name nil). Hiding a box ends any recording from
/// its mic, so this is called only for a slot that is hidden (to name and show it) or whose grace has
/// run out (to hide it); never to rename a shown mic, and never on the agent's way out or at start: an
/// agent restart must leave the boxes as they are. The name is set while the box is not acquired:
/// setting it on a shown box ended the recording. False when the driver is not loaded (yet).
@discardableResult
func publish(_ boxUID: String, _ name: String?) -> Bool {
    guard let box = translate(boxUID, kAudioHardwarePropertyTranslateUIDToBox) else { return false }
    var off = UInt32(0)
    var a = addr(kAudioBoxPropertyAcquired)
    AudioObjectSetPropertyData(box, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
    guard let name else { return true }
    var cf = name as CFString
    var n = addr(kAudioObjectPropertyName)
    _ = withUnsafePointer(to: &cf) {
        AudioObjectSetPropertyData(box, &n, 0, nil, UInt32(MemoryLayout<CFString>.size), $0)
    }
    var on = UInt32(1)
    AudioObjectSetPropertyData(box, &a, 0, nil, UInt32(MemoryLayout<UInt32>.size), &on)
    return true
}

/// A box's current state, read once per slot at start: nil when the driver is not loaded. The name is
/// only meaningful while the box is shown (a hidden box keeps whatever name it last had).
func boxState(_ uid: String) -> (shown: Bool, name: String)? {
    guard let box = translate(uid, kAudioHardwarePropertyTranslateUIDToBox) else { return nil }
    var acq = UInt32(0)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var a = addr(kAudioBoxPropertyAcquired)
    guard AudioObjectGetPropertyData(box, &a, 0, nil, &size, &acq) == 0 else { return nil }
    var name = ""
    var cf: Unmanaged<CFString>?
    var nsize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var n = addr(kAudioObjectPropertyName)
    if AudioObjectGetPropertyData(box, &n, 0, nil, &nsize, &cf) == 0, let cf { name = cf.takeRetainedValue() as String }
    return (acq != 0, name)
}

// Set by CoreAudio listeners (callbacks, not polling) and read by the poll thread, which then checks
// each stream's feed device once: the device list changes when a box is shown or hidden, and
// coreaudiod announces a restart, after which every output unit must be rebuilt (object IDs may be
// reused, so an unchanged ID does not prove the unit still works).
let devicesChanged = Atomic<Bool>(false)
let audioServiceRestarted = Atomic<Bool>(false)

// ---- adb -----------------------------------------------------------------------------------

/// One adb connection of a phone. key identifies the mic: the same phone on the same transport is
/// the same mic even when its adb serial changes (a Wi-Fi port changes on every toggle).
struct Connection: Equatable {
    let serial: String  // adb serial: USB serial number, ip:port, or an mDNS service name
    let usb: Bool
    let hw: String      // ro.serialno: the same phone on USB and Wi-Fi
    var key: String { "\(hw) \(usb ? "usb" : "wifi")" }
}

var hwCache: [String: String] = [:]  // adb serial -> ro.serialno

/// nil when the lookup fails. Only the first lookup per adb serial can fail (a new USB device, or a
/// Wi-Fi ip:port that is new, as its port changes on every toggle): the result is cached after that,
/// so a connection already streaming is never affected by a later failure.
func hwSerial(_ serial: String) -> String? {
    if let h = hwCache[serial] { return h }
    let h = run(adbPath, ["-s", serial, "shell", "getprop", "ro.serialno"]).out
        .trimmingCharacters(in: .whitespacesAndNewlines)
    // A failed lookup (phone just connecting, offline, timeout) is not cached, and the entry is
    // skipped for this poll. Falling back to the adb serial instead would make a Wi-Fi entry
    // impossible to match with its phone, so it would get a mic named after the serial. Skipping a
    // connection for one poll (3 s) costs only a late start.
    if h.isEmpty { return nil }
    hwCache[serial] = h
    return h
}

/// One entry per phone and transport. adb can list one phone twice over Wi-Fi (as ip:port and as
/// its mDNS name, in no stable order): the serial a slot already streams from wins, else the first.
func connections(inUse: Set<String> = []) -> [Connection] {
    let all: [Connection] = run(adbPath, ["devices", "-l"]).out.split(separator: "\n").dropFirst().compactMap { line in
        let f = line.split(separator: " ", omittingEmptySubsequences: true)
        guard f.count >= 2, f[1] == "device" else { return nil }
        let serial = String(f[0])
        let usb = f.contains { $0.hasPrefix("usb:") }
        guard let hw = hwSerial(serial) else { return nil }
        return Connection(serial: serial, usb: usb, hw: hw)
    }
    var best: [String: Connection] = [:]
    for c in all where best[c.key] == nil || inUse.contains(c.serial) { best[c.key] = c }
    return all.filter { best[$0.key] == $0 }
}

/// A wireless adb service the adb server discovered.
struct AdbService { let instance: String, type: String, target: String }  // target: "ip:port"

/// `adb mdns services`: tab-separated "instance  type  ip:port", under a header line. Answers in about
/// 20 ms from the server's own discovery, so no browse has to be waited out.
func adbServices() -> [AdbService] {
    run(adbPath, ["mdns", "services"], timeout: 5).out.split(separator: "\n").compactMap { line in
        let f = line.split(separator: "\t").map(String.init)
        guard f.count >= 3 else { return nil }
        return AdbService(instance: f[0], type: f[1], target: f[2])
    }
}

/// "adb-<serialno>" or "adb-<serialno>-<id>" (both types seen); serial numbers have no dash.
func serialOf(instance: String) -> String? {
    let parts = instance.split(separator: "-")
    guard parts.count >= 2, parts[0] == "adb" else { return nil }
    return String(parts[1])
}

var lastConnectTry: [String: (target: String, at: Date)] = [:]  // by serial; poll thread only

/// Connects to phones advertising wireless adb, skipping phones already on adb over Wi-Fi (a phone
/// on USB is still connected over Wi-Fi: each transport is its own mic).
/// _adb-tls-connect is Android's Wireless debugging, what utiliti's Wi-Fi switch turns on: its port
/// changes on every toggle, and the Mac must have paired with the phone once (`adb pair`). _adb._tcp
/// is classic `adb tcpip 5555` (until the phone reboots). TLS is tried first; a phone that connected
/// is not tried again. A phone sleeping on Wi-Fi answers mDNS slowly, so it may take a few rounds.
/// Returns whether it ran `adb connect`, so the caller polls again to give the new connection a slot.
func connectAdvertisedPhones(knownWifi: Set<String>) -> Bool {
    var connected = false
    var tried = knownWifi
    let services = adbServices()
    for type in ["_adb-tls-connect._tcp", "_adb._tcp"] {
        for svc in services where svc.type == type {
            guard let serial = serialOf(instance: svc.instance), !tried.contains(serial) else { continue }
            tried.insert(serial)
            if let last = lastConnectTry[serial], last.target == svc.target,
               Date().timeIntervalSince(last.at) < connectRetrySeconds { continue }
            lastConnectTry[serial] = (svc.target, Date())
            // Connect by the IPv4 address adb lists, so the adb serial is stable and two phones never share a name.
            guard let colon = svc.target.lastIndex(of: ":"), ipv4(String(svc.target[..<colon])) != nil else { continue }
            log("wireless adb advertised by \(svc.instance): connecting \(svc.target)")
            run(adbPath, ["connect", svc.target], timeout: 5)
            connected = true
        }
    }
    return connected
}

func ipv4(_ host: String) -> String? {
    var hints = addrinfo(ai_flags: 0, ai_family: AF_INET, ai_socktype: SOCK_STREAM, ai_protocol: 0,
                         ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &res) == 0, let ai = res else { return nil }
    defer { freeaddrinfo(res) }
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    let sin = ai.pointee.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
    var a = sin.sin_addr
    return inet_ntop(AF_INET, &a, &buf, socklen_t(buf.count)).map { String(cString: $0) }
}

var nameCache: [String: String] = [:]  // ro.serialno -> device name

/// The phone's name. Cached per phone (hw) for the agent's lifetime: a connection that returns then
/// gets its mic at once. Uncached, the two adb shell calls here stalled a fresh USB connection by
/// about 30 s (2026-12-05 21:30, 2026-12-07 02:04), while the same on an established link took under a
/// second. Tradeoff: a phone renamed on the handset keeps its old name until the agent restarts. nil
/// when the lookup fails (not cached; the connection waits a poll rather than get a serial as name).
func displayName(_ c: Connection) -> String? {
    if let n = nameCache[c.hw] { return n }
    var n = run(adbPath, ["-s", c.serial, "shell", "settings", "get", "global", "device_name"]).out
        .trimmingCharacters(in: .whitespacesAndNewlines)
    if n.isEmpty || n == "null" {
        n = run(adbPath, ["-s", c.serial, "shell", "getprop", "ro.product.model"]).out
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    if n.isEmpty { return nil }
    nameCache[c.hw] = n
    return n
}

/// The mic name: first word, then the rest without spaces, then the transport. "Pixel 2 XL" on USB
/// -> "Pixel 2XL USB". Short for narrow device pickers, and stable, so apps that remember a mic by
/// name still find it.
func micName(_ phone: String, usb: Bool) -> String {
    let words = phone.split(separator: " ")
    let short = words.count > 1 ? "\(words[0]) \(words.dropFirst().joined())" : phone
    return "\(short) \(usb ? "USB" : "WIFI")"
}

// How the app shows a mic name. The CoreAudio device keeps the plain name ("Pixel 2XL WIFI"): other
// apps list it, and renaming a shown device means hiding it, which ends a recording. In Phone Mic's
// own menu the transport word becomes a symbol: SF Symbols' wifi at full strength, and for USB the
// USB trident drawn here (usbTrident), as SF Symbols has no USB logo. Notification text cannot hold
// images, so a notification says it in words and carries the symbol as an image (transportTile). VoiceOver and tooltips get words too.
func splitMicName(_ name: String) -> (base: String, usb: Bool?) {
    if name.hasSuffix(" USB") { return (String(name.dropLast(4)), true) }
    if name.hasSuffix(" WIFI") { return (String(name.dropLast(5)), false) }
    return (name, nil)
}

/// In words, for notifications, tooltips and VoiceOver: "Pixel 2XL Wi-Fi".
func textName(_ name: String) -> String {
    let (base, usb) = splitMicName(name)
    guard let usb else { return name }
    return "\(base) \(usb ? "USB" : "Wi-Fi")"
}

/// The USB trident, horizontal as on cables: a filled circle at the left, a stem to an arrowhead at the
/// right, a branch up ending in a circle and one down ending in a square. h: the height in points
/// (cap height plus a little, so it sits with the text like the wifi symbol).
func usbTrident(height h: CGFloat, color: NSColor) -> NSImage {
    let w = h * 1.9
    return NSImage(size: NSSize(width: w, height: h), flipped: false) { _ in
        let lw = h * 0.11, mid = h / 2, base = h * 0.32, end = h * 0.2
        color.setStroke(); color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 0, y: mid - base / 2, width: base, height: base)).fill()
        let stem = NSBezierPath(); stem.lineWidth = lw
        stem.move(to: NSPoint(x: base * 0.8, y: mid)); stem.line(to: NSPoint(x: w - h * 0.28, y: mid)); stem.stroke()
        let head = NSBezierPath()
        head.move(to: NSPoint(x: w, y: mid)); head.line(to: NSPoint(x: w - h * 0.32, y: mid + h * 0.17))
        head.line(to: NSPoint(x: w - h * 0.32, y: mid - h * 0.17)); head.close(); head.fill()
        let up = NSBezierPath(); up.lineWidth = lw; up.lineJoinStyle = .round
        up.move(to: NSPoint(x: w * 0.32, y: mid)); up.line(to: NSPoint(x: w * 0.47, y: h * 0.86))
        up.line(to: NSPoint(x: w * 0.62, y: h * 0.86)); up.stroke()
        NSBezierPath(ovalIn: NSRect(x: w * 0.62, y: h * 0.86 - end / 2, width: end, height: end)).fill()
        let down = NSBezierPath(); down.lineWidth = lw; down.lineJoinStyle = .round
        down.move(to: NSPoint(x: w * 0.42, y: mid)); down.line(to: NSPoint(x: w * 0.55, y: h * 0.14))
        down.line(to: NSPoint(x: w * 0.7, y: h * 0.14)); down.stroke()
        NSBezierPath(rect: NSRect(x: w * 0.7, y: h * 0.14 - end / 2, width: end, height: end)).fill()
        return true
    }
}

/// For the menu: the base name, then the transport symbol in the text colour.
func menuName(_ name: String, font: NSFont, color: NSColor) -> NSMutableAttributedString {
    let (base, usb) = splitMicName(name)
    let t = NSMutableAttributedString(string: base, attributes: [.font: font, .foregroundColor: color])
    guard let usb else { return t }
    let cfg = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    let symbol = usb ? usbTrident(height: font.capHeight * 1.15, color: color)
        : NSImage(systemSymbolName: "wifi", accessibilityDescription: "Wi-Fi")?.withSymbolConfiguration(cfg)
    guard let img = symbol else {
        t.append(NSAttributedString(string: usb ? " USB" : " WIFI", attributes: [.font: font, .foregroundColor: color]))
        return t
    }
    let a = NSTextAttachment()
    a.image = img
    // Sit on the text's baseline like a capital letter: centred on the cap height.
    a.bounds = NSRect(x: 0, y: (font.capHeight - img.size.height) / 2, width: img.size.width, height: img.size.height)
    t.append(NSAttributedString(string: " ", attributes: [.font: font]))
    t.append(NSAttributedString(attachment: a))
    return t
}

// ---- streaming: scrcpy -> FIFO -> ring buffer -> AUHAL -> the slot's feed ----------------------

// scrcpy's raw audio: 16-bit little-endian PCM, 48 kHz, stereo (checked against the WAV header).
let sampleRate = 48000
let channels = 2

/// A single-producer single-consumer ring of interleaved Int16 frames: the FIFO reader thread pushes,
/// the output unit's render callback pulls. Lock-free (atomics only) because the render callback
/// runs on CoreAudio's real-time thread, where a lock could stall the device.
final class Ring {
    let capacity: Int          // frames
    let buf: UnsafeMutablePointer<Int16>
    let head = Atomic<Int>(0)  // frames written, ever (producer)
    let tail = Atomic<Int>(0)  // frames released, ever (consumer): read, less the kernel's history
    let underruns = Atomic<Int>(0)
    let trims = Atomic<Int>(0)
    var primed = false         // consumer only: set once prefill has built up after the start
    // Latency budget, the delay this buffer adds. scrcpy's WAV writer delivers 4096 bytes (21 ms)
    // about every 20 ms, but the phones pause now and then: the worst gaps measured (2026-12-07, 30 s
    // runs) were 81 ms on the Pixel 2 XL over USB and up to ~170 ms over Wi-Fi, and the agent's own
    // readers saw up to ~130 ms on both at once. With 60 ms the agent logged 1-3 dropouts a minute
    // per mic; 100 ms rides out most pauses. When the buffer runs dry anyway, only the missing frames are silence: the audio
    // is not re-buffered (that would add 100 ms more silence), and what arrives late plays late, so
    // the buffer grows by the length of the pause and rides out the next one like it. That growth
    // lasts while the drift correction (below) remembers the pause, 4-5 minutes; then it plays out.
    let prefill = sampleRate * 100 / 1000
    // Above 400 ms (a burst after a long stall) the oldest audio is dropped back to the cushion
    // below. A safety net now: the drift correction holds the fill near its target, so the phone's
    // clock no longer takes it this high. Before that correction, both phones delivered about 48,010
    // frames/s (~200 ppm fast, so ~10 frames/s accumulate), the fill reached 400 ms in about 25
    // minutes, and the trim dropped up to ~300 ms at once, an audible skip (the Pixel 8a over Wi-Fi
    // trimmed 21 minutes into a stream with no underruns, 2026-12-12). Well above prefill so the
    // bunches after a Wi-Fi pause are played, not dropped.
    let maxFill = sampleRate * 400 / 1000
    // How much a trim keeps (and, as its longest over a few minutes, the drift correction's target):
    // the longest pause between reads in the last 30-60 s (set by the reader), at least prefill and
    // at most maxFill less 50 ms. Trimming to prefill threw away the cushion a
    // jittery link had built up: the Pixel 2 XL on Wi-Fi stalls ~220 ms about every 1.3 s (its ping
    // shows the same, with one stream or three, so it is the phone's Wi-Fi, not the capture), and after
    // each trim the next stall ran the ring dry. Replaying recorded arrival traces (2026-12-07):
    // 25.7 -> 3.5 short callbacks a minute for that phone alone, 65 -> 25.5 with three captures. In
    // the agent its mic went from 33 to 14.5 short callbacks a minute at the same trim rate (~1.3 a
    // minute). USB and the Pixel 8a over Wi-Fi never trimmed, so their latency is unchanged. A link
    // that pauses little aims at prefill, so on USB the correction holds the latency near 100 ms.
    let cushion = Atomic<Int>(0)  // frames
    let maxTrimTarget = sampleRate * 350 / 1000

    // ---- clock-drift correction ----
    // pull() plays slightly faster or slower than 48 kHz so the fill stays near a target instead of
    // creeping up with the phone's clock. It resamples: the read position has a fraction (`frac`)
    // and moves 1 + ppm/1e6 frames per output frame, and each output sample is interpolated from the
    // frames around it with a windowed-sinc kernel (below). With the read position on a whole frame
    // and a rate of 0, every frame plays as it is, bit for bit, as before the correction.
    // The rate is set once a window from the median of that window's fills (one per callback), not
    // from the instantaneous fill: the fill is a sawtooth (21 ms arrivals), and a stall pulls it down
    // until the burst after it refills it. The median ignores stalls that cover under half the window.
    // A windowed minimum counts every stall as missing buffer: with the Pixel 2 XL's 220 ms stall
    // every 1.3 s it never sees the steady level and pushes the fill up by the stall (simulated with
    // the Ring itself, 2026-12-12: 19-29 trims an hour on that pattern, none with the median).
    // Outside the margin the rate is proportional to the error beyond it; inside, it is 0.
    // Window: 2 s, about 190 callbacks of 512 frames and 94 arrivals. Short against the loop's time
    // constant (1000 / 40 ppm per ms = 25 s), so the correction lags little.
    let driftWindow = sampleRate * 2
    // Target: the longest cushion of the last 4-5 minutes (one bucket a minute), at least prefill and
    // at most maxTrimTarget. A longer memory than the trim's, for the reason the trim keeps a cushion:
    // a link that paused long will again. With the cushion itself (30-60 s) the correction played out
    // the growth an underrun had left before the next long pause, and Wi-Fi had more dropouts than
    // without the correction. Simulated, Wi-Fi pauses like the Pixel 8a's and a phone 200 ppm fast
    // (2026-12-12): 1.8 short callbacks a minute with the cushion, 0.37 with 5 minutes, 0.52 with
    // no correction, at mean fills of 202, 250 and 290 ms.
    let heldMinutes = 5
    // Margin: +-10 ms. The fill is sampled once a callback (10.7 ms) against 21 ms arrivals, so a
    // window's median can sit anywhere within about +-5 ms of the sawtooth's middle, wandering as
    // the two clocks beat; the margin keeps that from steering the rate.
    let driftMargin = sampleRate * 10 / 1000
    // Gain: 40 ppm per ms of error beyond the margin. The rate reaches its limit 25 ms past the
    // margin, and a phone 200 ppm fast settles 5 ms past it (15 ms above the target).
    let driftGain = 40.0 * 1000 / Double(sampleRate)  // ppm per frame
    // Limit: +-1000 ppm (0.1 %), five times the phones' measured 200 ppm. Against a phone 200 ppm
    // fast it plays out 100 ms above the target in about 2 minutes, and the most a trim leaves
    // (350 ms less prefill) in about 5. A 1 kHz tone moves by at most 1 Hz.
    let maxDriftPPM = 1000.0
    // Kernel: a Kaiser-windowed sinc (beta 8), 32 frames wide, tabulated at 256 fractions and
    // interpolated linearly between them. Simulated at 200 ppm (2026-12-12), its error against an
    // ideal band-limited resampler was -87 to -95 dBFS for -6 dBFS tones from 1 to 20 kHz and
    // -101 dBFS for speech, about 16-bit rounding (-101 dBFS); linear interpolation left -65 dBFS at
    // 1 kHz and -25.5 at 10 kHz, a 4-point cubic -97 and -36. Its zeros fall on whole frames, so at a
    // fraction of 0 it is a single 1 and the frame plays unchanged. Half its width (16 frames,
    // 0.33 ms) is held back from the producer as history: `tail` trails the read position by it.
    let taps = 32
    let phases = 256
    let kernelBeta = 8.0
    let msFrames = sampleRate / 1000
    let histBins: Int
    let kernel: UnsafeMutablePointer<Float>  // (phases + 1) rows of `taps`
    // Consumer only (the real-time thread).
    var readPos = 0                          // frames read, ever
    var frac = 0.0                           // read position past readPos, in frames: 0 <= frac < 1
    var ppm = 0.0                            // the correction now: + plays faster
    var ppmGoal = 0.0                        // what the last window asked for; ppm moves to it
    let coef: UnsafeMutablePointer<Float>    // one output frame's kernel
    let index: UnsafeMutablePointer<Int>     // and where in buf its frames are
    let hist: UnsafeMutablePointer<Int32>    // this window's fills, one per callback, in 1 ms bins
    var winFrames = 0, winCount = 0, winSum = 0, winMin = Int.max, winMax = 0
    let held: UnsafeMutablePointer<Int>      // longest cushion in each of the last heldMinutes minutes
    var heldBucket = 0, heldWindows = 0
    // For the stats line, set at the end of each window: the rate and target now, and the fill since
    // the poll thread last took it (it swaps the fill figures back to these starting values).
    let ratePPM = Atomic<Int>(0)
    let targetFill = Atomic<Int>(0)  // frames
    let fillMin = Atomic<Int>(Int.max), fillMax = Atomic<Int>(0)  // frames
    let fillSum = Atomic<Int>(0), fillCount = Atomic<Int>(0)      // frames, callbacks

    init(seconds: Int = 1) {
        capacity = sampleRate * seconds
        buf = .allocate(capacity: capacity * channels)
        histBins = capacity / msFrames + 1
        hist = .allocate(capacity: histBins)
        hist.initialize(repeating: 0, count: histBins)
        held = .allocate(capacity: heldMinutes)
        held.initialize(repeating: 0, count: heldMinutes)
        coef = .allocate(capacity: taps)
        coef.initialize(repeating: 0, count: taps)
        index = .allocate(capacity: taps)
        index.initialize(repeating: 0, count: taps)
        // Row p is the kernel for a fraction p / phases: tap j weighs frame k - taps/2 + 1 + j, where
        // k is the whole frame the output sample falls after. Each row sums to 1.
        kernel = .allocate(capacity: (phases + 1) * taps)
        func bessel0(_ x: Double) -> Double {
            var sum = 1.0, term = 1.0, k = 1.0
            while term > 1e-12 * sum { term *= (x / (2 * k)) * (x / (2 * k)); sum += term; k += 1 }
            return sum
        }
        let half = Double(taps / 2)
        for p in 0...phases {
            let row = kernel + p * taps
            var sum = 0.0
            for j in 0..<taps {
                let x = Double(j - taps / 2 + 1) - Double(p) / Double(phases)
                let sinc = x == 0 ? 1 : x == x.rounded() ? 0 : sin(Double.pi * x) / (Double.pi * x)
                let r = x / half
                let w = abs(r) >= 1 ? 0 : bessel0(kernelBeta * (1 - r * r).squareRoot()) / bessel0(kernelBeta)
                row[j] = Float(sinc * w)
                sum += sinc * w
            }
            for j in 0..<taps { row[j] = Float(Double(row[j]) / sum) }
        }
    }
    deinit { buf.deallocate(); hist.deallocate(); held.deallocate(); coef.deallocate(); index.deallocate(); kernel.deallocate() }

    /// Producer. When the ring is full (output not running yet) the new frames are dropped.
    func push(_ src: UnsafePointer<Int16>, frames n: Int) {
        let h = head.load(ordering: .relaxed)
        let t = tail.load(ordering: .acquiring)
        let m = min(n, capacity - (h - t))
        guard m > 0 else { return }
        let start = h % capacity
        let first = min(m, capacity - start)
        (buf + start * channels).update(from: src, count: first * channels)
        if m > first { buf.update(from: src + first * channels, count: (m - first) * channels) }
        head.store(h + m, ordering: .releasing)
    }

    /// Consumer (real-time thread). Fills `n` frames, with silence where there is no audio. Nothing
    /// here allocates, locks or logs: arithmetic on memory allocated in init, and atomics.
    func pull(into dst: UnsafeMutablePointer<Int16>, frames n: Int) {
        var r = readPos
        let h = head.load(ordering: .acquiring)
        var avail = h - r
        if !primed {
            guard avail >= prefill else { dst.update(repeating: 0, count: n * channels); return }
            primed = true
        }
        if avail > maxFill {
            let keep = min(max(prefill, cushion.load(ordering: .relaxed)), maxTrimTarget)
            r = h - keep
            avail = keep
            trims.wrappingAdd(1, ordering: .relaxed)
            frac = 0  // the jump starts the read position on a whole frame
        }
        track(fill: avail, frames: n)
        // A new rate is reached over about a window, not in a step, so a tone glides rather than
        // jumps in pitch.
        ppm += (ppmGoal - ppm) * Double(n) / Double(driftWindow)
        let step = 1 + ppm * 1e-6
        let f = frac
        let end = f + Double(n) * step
        let used = Int(end)                        // whole frames the read position moves past
        let kLast = Int(f + Double(n - 1) * step)  // the frame the last output sample falls after
        if used <= avail && kLast < avail {
            // The kernel reaches taps/2 frames past k. A frame past the newest (not written yet) is
            // taken as the newest, and one before the stream's first as the first: only when the
            // ring is all but dry, and at the start.
            let newest = h - 1
            // Locals, so the loop touches no property of self (no exclusivity checks, and the
            // compiler can keep them in registers).
            let buf = self.buf, kernel = self.kernel, coef = self.coef, index = self.index
            let cap = capacity, nt = taps, np = phases
            let rAt = r % cap  // where frame r is in buf; one division a callback, not one a frame
            for i in 0..<n {
                let p = f + Double(i) * step
                let k = Int(p)
                let q = Float(p - Double(k)) * Float(np)
                let row = min(Int(q), np - 1)
                let w = q - Float(row)
                let lo = kernel + row * nt, hi = lo + nt
                let first = r + k - nt / 2 + 1
                var base = rAt + k - nt / 2 + 1  // first's place in buf: k is at most n + 1 past r
                if base < 0 { base += cap } else if base >= cap { base -= cap }
                if channels == 2 && first >= 0 && first + nt - 1 <= newest && base + nt <= cap {
                    // The usual case: stereo, the frames in one run of buf. Eight frames at a time
                    // in SIMD registers: a plain loop does not vectorise (Swift keeps a float sum in
                    // order). A 512-frame callback took 40-44 us with this and 72 us without (median
                    // on the output thread, M1, 2026-12-12; a plain copy takes 1.5 us).
                    let src = UnsafeRawPointer(buf + base * 2), k0 = UnsafeRawPointer(lo), k1 = UnsafeRawPointer(hi)
                    let w8 = SIMD8<Float>(repeating: w)
                    var left = SIMD8<Float>(), right = SIMD8<Float>()
                    for b in stride(from: 0, to: nt, by: 8) {
                        let a = k0.loadUnaligned(fromByteOffset: b * 4, as: SIMD8<Float>.self)
                        let z = k1.loadUnaligned(fromByteOffset: b * 4, as: SIMD8<Float>.self)
                        let c8 = a + w8 * (z - a)
                        let x = SIMD16<Float>(src.loadUnaligned(fromByteOffset: b * 4, as: SIMD16<Int16>.self))
                        left += c8 * x.evenHalf
                        right += c8 * x.oddHalf
                    }
                    dst[2 * i] = Int16(clamping: Int(left.sum().rounded()))
                    dst[2 * i + 1] = Int16(clamping: Int(right.sum().rounded()))
                } else {
                    // Across the end of buf, or with frames to clamp.
                    for j in 0..<nt {
                        coef[j] = lo[j] + w * (hi[j] - lo[j])
                        var at = base + (min(max(first + j, 0), newest) - first)
                        if at >= cap { at -= cap }
                        index[j] = at * channels
                    }
                    for c in 0..<channels {
                        var y: Float = 0
                        for j in 0..<nt { y += coef[j] * Float(buf[index[j] + c]) }
                        dst[i * channels + c] = Int16(clamping: Int(y.rounded()))
                    }
                }
            }
            frac = end - Double(used)
            r += used
        } else {
            // Not enough audio: what there is plays as it is, then silence, as before the
            // correction. The read position restarts on a whole frame, a shift of under one frame
            // at what is a dropout anyway.
            let m = min(n, avail)
            let start = r % capacity
            let first = min(m, capacity - start)
            dst.update(from: buf + start * channels, count: first * channels)
            if m > first { (dst + first * channels).update(from: buf, count: (m - first) * channels) }
            if m < n {
                (dst + m * channels).update(repeating: 0, count: (n - m) * channels)
                underruns.wrappingAdd(1, ordering: .relaxed)
            }
            frac = 0
            r += m
        }
        readPos = r
        tail.store(max(0, r - taps / 2), ordering: .releasing)
    }

    /// Consumer: adds one callback's fill to the window. At the end of a window, sets the rate goal
    /// from the window's median fill and publishes the figures for the stats line.
    @inline(__always) private func track(fill: Int, frames n: Int) {
        hist[min(fill / msFrames, histBins - 1)] += 1
        winCount += 1
        winSum += fill
        winMin = min(winMin, fill)
        winMax = max(winMax, fill)
        winFrames += n
        guard winFrames >= driftWindow else { return }
        var below = 0, bin = 0
        while (below + Int(hist[bin])) * 2 < winCount { below += Int(hist[bin]); bin += 1 }
        let median = bin * msFrames + msFrames / 2
        held[heldBucket] = max(held[heldBucket], cushion.load(ordering: .relaxed))
        var longest = 0
        for b in 0..<heldMinutes { longest = max(longest, held[b]) }
        heldWindows += 1
        if heldWindows * driftWindow >= 60 * sampleRate {  // a minute: start the next bucket
            heldWindows = 0
            heldBucket = (heldBucket + 1) % heldMinutes
            held[heldBucket] = 0
        }
        let goal = min(max(prefill, longest), maxTrimTarget)
        let err = median - goal
        ppmGoal = err > driftMargin ? min(maxDriftPPM, Double(err - driftMargin) * driftGain)
            : err < -driftMargin ? max(-maxDriftPPM, Double(err + driftMargin) * driftGain) : 0
        ratePPM.store(Int(ppm.rounded()), ordering: .relaxed)
        targetFill.store(goal, ordering: .relaxed)
        // Compare-exchange for the extremes, as for Streamer.maxGap: the poll thread may reset them
        // between a load and a store.
        var lo = fillMin.load(ordering: .relaxed)
        while winMin < lo {
            let (ok, seen) = fillMin.compareExchange(expected: lo, desired: winMin, ordering: .relaxed)
            if ok { break }
            lo = seen
        }
        var hi = fillMax.load(ordering: .relaxed)
        while winMax > hi {
            let (ok, seen) = fillMax.compareExchange(expected: hi, desired: winMax, ordering: .relaxed)
            if ok { break }
            hi = seen
        }
        fillSum.wrappingAdd(winSum, ordering: .relaxed)
        fillCount.wrappingAdd(winCount, ordering: .relaxed)
        hist.update(repeating: 0, count: histBins)
        winFrames = 0; winCount = 0; winSum = 0; winMin = Int.max; winMax = 0
    }
}

let renderProc: AURenderCallback = { refCon, _, _, _, frames, ioData in
    let ring = Unmanaged<Ring>.fromOpaque(refCon).takeUnretainedValue()
    guard let abl = UnsafeMutableAudioBufferListPointer(ioData), let b = abl.first, let p = b.mData else { return noErr }
    ring.pull(into: p.assumingMemoryBound(to: Int16.self), frames: Int(frames))
    return noErr
}

/// An AUHAL output unit playing `ring` into `device`. It converts our 48 kHz Int16 stereo to whatever
/// the feed runs at. nil (logged) on failure.
func makeOutput(device: AudioObjectID, ring: Ring, label: String) -> AudioUnit? {
    var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                         componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    guard let comp = AudioComponentFindNext(nil, &desc) else { log("\(label): no HAL output unit"); return nil }
    var unit: AudioUnit?
    guard AudioComponentInstanceNew(comp, &unit) == noErr, let u = unit else { log("\(label): cannot create the output unit"); return nil }
    var dev = device
    var asbd = AudioStreamBasicDescription(mSampleRate: Float64(sampleRate), mFormatID: kAudioFormatLinearPCM,
                                           mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                           mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1,
                                           mBytesPerFrame: UInt32(2 * channels), mChannelsPerFrame: UInt32(channels),
                                           mBitsPerChannel: 16, mReserved: 0)
    var cb = AURenderCallbackStruct(inputProc: renderProc, inputProcRefCon: Unmanaged.passUnretained(ring).toOpaque())
    let steps: [(String, () -> OSStatus)] = [
        ("device", { AudioUnitSetProperty(u, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioObjectID>.size)) }),
        ("format", { AudioUnitSetProperty(u, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) }),
        ("callback", { AudioUnitSetProperty(u, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size)) }),
        ("initialize", { AudioUnitInitialize(u) }),
        ("start", { AudioOutputUnitStart(u) }),
    ]
    for (what, step) in steps {
        let r = step()
        if r != noErr {
            log("\(label): output unit \(what) failed (\(r))")
            AudioUnitUninitialize(u)
            AudioComponentInstanceDispose(u)
            return nil
        }
    }
    return u
}

func disposeOutput(_ u: AudioUnit) {
    AudioOutputUnitStop(u)
    AudioUnitUninitialize(u)
    AudioComponentInstanceDispose(u)
}

/// One connection's stream: scrcpy writing WAV into a FIFO, a thread reading it into the ring, and an
/// output unit playing the ring into the slot's feed. Created and stopped by the poll thread.
final class Streamer {
    let label: String
    let feedUID: String
    let ring = Ring()
    let fifo: URL
    let process = Process()
    var unit: AudioUnit?
    var unitDevice: AudioObjectID = 0
    let readerDone = DispatchSemaphore(value: 0)
    let stopping = Atomic<Bool>(false)
    var fd: Int32 = -1  // the FIFO, read-write (see start)
    let startedAt = DispatchTime.now().uptimeNanoseconds
    let lastData = Atomic<UInt64>(0)  // uptime ns of the last PCM read; 0 before the first
    let maxGap = Atomic<UInt64>(0)    // longest pause between reads (ns) since the poll thread last took it
    var reportedUnderruns = 0, reportedTrims = 0  // poll thread only

    // RNNoise on the Mac: read by the FIFO reader thread, set by the poll thread, so a mode change
    // between None and RNNoise needs no restart.
    let denoise: Atomic<Bool>

    init(slot: Int, conn c: Connection, feedUID: String, noise: NoiseMode) {
        label = "slot \(slot)"
        denoise = Atomic(noise == .rnnoise)
        self.feedUID = feedUID
        fifo = fifoDir.appendingPathComponent("slot\(slot)-\(UUID().uuidString.prefix(8)).wav")
        process.executableURL = URL(fileURLWithPath: scrcpyPath)
        // --no-video --no-window: audio only. --no-audio-playback --record=<fifo> --record-format=wav:
        // scrcpy hands us the PCM instead of playing it. Chosen over SDL's disk driver
        // (SDL_AUDIO_DRIVER=disk into the FIFO, keeping playback), which also worked: --record passes
        // the phone's packets straight through (s16, 4096-byte writes about every 21 ms), while the
        // disk driver adds scrcpy's playback buffer (--audio-buffer, 50 ms) and resampling and writes
        // silence on its own clock. Same CPU (about 7% of a core for scrcpy on USB).
        // --audio-codec=raw: needed for WAV (scrcpy records packets as they come, without re-encoding)
        // and spares the phone an encoder (the Pixel 2 XL's software Opus encoder took 57% of a core).
        // That is 1.5 Mbit/s also over Wi-Fi, which the LAN carries easily.
        // --no-control: nothing is sent to the phone, so scrcpy needs no control socket.
        // --audio-source: the plain mic, or Android's voice-communication source (the phone's echo
        // cancellation, noise suppression and gain control) in the Phone noise mode.
        process.arguments = ["-s", c.serial, "--no-video", "--no-window", "--no-control", "--no-audio-playback",
                             "--audio-codec=raw", "--audio-source=\(noise == .phone ? "mic-voice-communication" : "mic")",
                             "--record=\(fifo.path)", "--record-format=wav"]
        // Keeps scrcpy's recorder thread, the one writing the FIFO, at normal priority instead of the
        // lowest; at the lowest every stream paused 100-300 ms at once whenever the Mac was busy (why
        // and the measurements: scrcpy-recorder-priority.c). For scrcpy only, not the agent's other
        // children. Without the library (run outside the bundle) scrcpy runs as before.
        if let lib = recorderPriorityLib {
            var env = ProcessInfo.processInfo.environment
            env["DYLD_INSERT_LIBRARIES"] = lib
            process.environment = env
        }
        // scrcpy's own messages go to the agent's log (fds 1 and 2 are the log file, see attachLogFile;
        // a file rotated since scrcpy started keeps receiving that scrcpy's output).
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
    }

    var running: Bool { process.isRunning }

    /// Seconds since PCM last arrived; nil before the first.
    var silentFor: Double? {
        let t = lastData.load(ordering: .relaxed)
        return t == 0 ? nil : Double(DispatchTime.now().uptimeNanoseconds - t) / 1e9
    }

    func start() -> Bool {
        try? FileManager.default.createDirectory(at: fifoDir, withIntermediateDirectories: true)
        guard mkfifo(fifo.path, 0o600) == 0 else { log("\(label): mkfifo failed (\(errno))"); return false }
        // Opened here, read-write and before scrcpy starts, so scrcpy's open of the FIFO returns at
        // once as it would for a plain file. A blocking open let scrcpy 5.0.1 crash: its demuxer
        // added the audio stream before the recorder had its output open (SIGSEGV in
        // avformat_new_stream from sc_recorder_audio_packet_sink_open, both streams at one agent
        // start, 2026-12-07 07:14). scrcpy 5.1 opens the FIFO on its main thread before it starts
        // the demuxers, so an open that blocked there would stall scrcpy's start; opening it here
        // first still avoids that. Read-write means read() never sees end of file, so the reader
        // polls with a timeout and stops on `stopping`.
        fd = open(fifo.path, O_RDWR | O_NONBLOCK)
        guard fd >= 0 else { log("\(label): cannot open the FIFO (\(errno))"); unlink(fifo.path); return false }
        let reader = Thread { [self] in read() }
        reader.name = "phone-mic-\(label)"
        reader.qualityOfService = .userInteractive
        reader.start()
        do { try process.run() } catch {
            log("\(label): cannot start scrcpy: \(error)")
            stopReader()
            return false
        }
        childLock.lock(); children.insert(process.processIdentifier); childLock.unlock()
        ensureOutput()
        return true
    }

    /// (Re)binds the output unit to the feed: at start, and when the poll thread hears that devices
    /// changed or coreaudiod restarted. One UID lookup per call. The feed may not exist yet right after
    /// its box is shown (the driver announces the device asynchronously); the next device-list change
    /// or poll retries.
    func ensureOutput(force: Bool = false) {
        let dev = translate(feedUID, kAudioHardwarePropertyTranslateUIDToDevice)
        if !force, let dev, dev == unitDevice, unit != nil { return }
        if let u = unit { disposeOutput(u); unit = nil; unitDevice = 0 }
        guard let dev else { return }
        unit = makeOutput(device: dev, ring: ring, label: label)
        if unit != nil { unitDevice = dev }
    }

    func stop() {
        if let u = unit { disposeOutput(u); unit = nil }
        let pid = process.isRunning ? process.processIdentifier : 0
        if pid > 0 { terminateAndWait([pid]) }
        childLock.lock(); children.remove(process.processIdentifier); childLock.unlock()
        stopReader()
    }

    private func stopReader() {
        stopping.store(true, ordering: .relaxed)
        // The reader wakes at least every 250 ms to check `stopping`. If it does not stop, the fd and
        // the FIFO are left alone (it may still be reading them); the stream is gone either way.
        if readerDone.wait(timeout: .now() + 2) == .timedOut { log("\(label): FIFO reader did not stop"); return }
        close(fd)
        unlink(fifo.path)
    }

    /// The reader thread: waits for data, skips the WAV header, then pushes whole frames into the
    /// ring until stopped.
    private func read() {
        defer { readerDone.signal() }
        var chunk = [UInt8](repeating: 0, count: 16384)
        var header = [UInt8]()
        var pending = [UInt8]()  // bytes of a frame split across reads
        // RNNoise (see denoiseFrames). The state exists only while the mode is on; destroyed here, on
        // the thread that uses it, whenever the mode goes off and when the reader ends.
        var dn: OpaquePointer?
        var mono = [Float]()      // mono samples not yet a whole 480-sample frame
        var denoised = [Int16]()  // stereo output of the frames just processed
        defer { if let dn { rnnoise_destroy(dn) } }
        var inData = false
        let frameBytes = 2 * channels
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        // Longest pause in the current and the previous 30 s window, for Ring.cushion.
        var winMax: UInt64 = 0, prevWinMax: UInt64 = 0, winStart: UInt64 = 0
        while !stopping.load(ordering: .relaxed) {
            if poll(&pfd, 1, 250) <= 0 { continue }
            let r = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if r < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard r > 0 else { return }
            var bytes = ArraySlice(chunk[0..<r])
            if !inData {
                header.append(contentsOf: bytes)
                switch parseWAVHeader(header) {
                case .needMore:
                    if header.count > 65536 { log("\(label): no WAV data chunk from scrcpy"); return }
                    continue
                case .bad(let why):
                    log("\(label): unexpected audio from scrcpy: \(why)")
                    return
                case .data(let offset):
                    inData = true
                    bytes = ArraySlice(header[offset...])
                    header = []
                }
            }
            if lastData.load(ordering: .relaxed) == 0 {
                log("\(label): first audio \(String(format: "%.2f", Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1e9)) s after scrcpy started")
            }
            let now = DispatchTime.now().uptimeNanoseconds, prev = lastData.load(ordering: .relaxed)
            if prev > 0 {
                // Compare-exchange, not load-then-store: a plain store could overwrite the poll thread's
                // reset with a smaller value, and the figure must be the true maximum of the interval.
                var cur = maxGap.load(ordering: .relaxed)
                while now - prev > cur {
                    let (ok, seen) = maxGap.compareExchange(expected: cur, desired: now - prev, ordering: .relaxed)
                    if ok { break }
                    cur = seen
                }
            }
            if now - winStart > 30_000_000_000 { prevWinMax = winMax; winMax = 0; winStart = now }
            if prev > 0 { winMax = max(winMax, now - prev) }
            ring.cushion.store(Int(max(winMax, prevWinMax) * UInt64(sampleRate) / 1_000_000_000), ordering: .relaxed)
            lastData.store(now, ordering: .relaxed)
            pending.append(contentsOf: bytes)
            let whole = pending.count / frameBytes * frameBytes
            guard whole > 0 else { continue }
            if denoise.load(ordering: .relaxed) {
                if dn == nil { dn = rnnoise_create(nil); log("\(label): RNNoise on") }
                pending.withUnsafeBytes { raw in
                    denoiseFrames(dn, raw.baseAddress!.assumingMemoryBound(to: Int16.self), frames: whole / frameBytes,
                                  mono: &mono, out: &denoised)
                }
                if !denoised.isEmpty {
                    denoised.withUnsafeBufferPointer { ring.push($0.baseAddress!, frames: $0.count / channels) }
                }
            } else {
                if let d = dn { rnnoise_destroy(d); dn = nil; mono.removeAll(keepingCapacity: true); log("\(label): RNNoise off") }
                pending.withUnsafeBytes { raw in
                    ring.push(raw.baseAddress!.assumingMemoryBound(to: Int16.self), frames: whole / frameBytes)
                }
            }
            pending.removeFirst(whole)
        }
    }
}

/// RNNoise's frame: 10 ms at 48 kHz.
let rnnoiseFrame = 480

/// Averages `frames` interleaved stereo frames to mono floats (RNNoise expects int16-scale samples,
/// not +-1), appends them to `mono`, runs every whole 480-sample frame through RNNoise and leaves the
/// result in `out` as stereo Int16, both channels equal. The remainder stays in `mono` for the next
/// call, so output arrives in multiples of 480 frames (at most 10 ms of extra delay). RNNoise's
/// voice-activity output is ignored: no gating, the denoised signal is used as is.
func denoiseFrames(_ st: OpaquePointer?, _ src: UnsafePointer<Int16>, frames n: Int, mono: inout [Float], out: inout [Int16]) {
    out.removeAll(keepingCapacity: true)
    for i in 0..<n { mono.append((Float(src[2 * i]) + Float(src[2 * i + 1])) * 0.5) }
    var done = 0
    var res = [Float](repeating: 0, count: rnnoiseFrame)
    while mono.count - done >= rnnoiseFrame {
        mono.withUnsafeBufferPointer { _ = rnnoise_process_frame(st, &res, $0.baseAddress! + done) }
        done += rnnoiseFrame
        for v in res {
            let s = Int16(max(-32768, min(32767, v.rounded())))
            out.append(s); out.append(s)
        }
    }
    mono.removeFirst(done)
}

enum WAVHeader { case needMore, bad(String), data(Int) }

/// Walks the RIFF chunks up to "data" (scrcpy writes a LIST chunk before it, so the PCM does not start
/// at byte 44). Sizes in the RIFF and data headers are placeholders on a FIFO and are ignored.
func parseWAVHeader(_ h: [UInt8]) -> WAVHeader {
    guard h.count >= 12 else { return .needMore }
    guard h[0..<4].elementsEqual("RIFF".utf8), h[8..<12].elementsEqual("WAVE".utf8) else { return .bad("not WAV") }
    func u32(_ i: Int) -> Int { Int(h[i]) | Int(h[i + 1]) << 8 | Int(h[i + 2]) << 16 | Int(h[i + 3]) << 24 }
    func u16(_ i: Int) -> Int { Int(h[i]) | Int(h[i + 1]) << 8 }
    var off = 12
    while true {
        guard h.count >= off + 8 else { return .needMore }
        let id = String(decoding: h[off..<off + 4], as: UTF8.self)
        let size = u32(off + 4)
        if id == "data" { return .data(off + 8) }
        guard h.count >= off + 8 + size else { return .needMore }
        if id == "fmt " {
            let format = u16(off + 8), ch = u16(off + 10), rate = u32(off + 12), bits = u16(off + 22)
            guard format == 1, ch == channels, rate == sampleRate, bits == 16 else {
                return .bad("format \(format), \(ch) ch, \(rate) Hz, \(bits) bit (want PCM, \(channels) ch, \(sampleRate) Hz, 16 bit)")
            }
        }
        off += 8 + size + (size & 1)
    }
}

// ---- slots ---------------------------------------------------------------------------------

final class Slot {
    let n: Int
    var boxUID: String { "PhoneMic\(n)_UID" }     // kBox_UID of PhoneMic<n>.driver, also its input's UID
    var feedUID: String { "PhoneMic\(n)_2_UID" }  // its hidden output, "Phone Mic feed <n>"
    var key: String?      // Connection.key of the connection holding the slot, also while it is away.
                          // nil with a micName: a box shown at agent start that no connection has claimed yet
    var hw: String?       // ro.serialno of that phone
    var conn: Connection? // the connection now; nil while it is away
    var micName: String?  // the mic's shown name; nil when hidden
    var goneSince: Date?  // when the connection went away, or the agent found the box shown at start
    var stream: Streamer?
    var lastStart = Date.distantPast
    init(n: Int) { self.n = n }

    func startStream(noise: NoiseMode) {
        guard let c = conn else { return }
        lastStart = Date()
        let s = Streamer(slot: n, conn: c, feedUID: feedUID, noise: noise)
        guard s.start() else { return }
        stream = s
        log("slot \(n): streaming \"\(micName ?? "")\" from \(c.serial) (scrcpy pid \(s.process.processIdentifier), noise mode \(noise.title))")
    }

    func stopStream() {
        stream?.stop()
        stream = nil
    }
}

let slots = (1...max(1, min(slotCount, 9))).map { Slot(n: $0) }

/// Boxes still shown from before this start (agent restart, deploy): the connection whose mic name
/// matches takes the box over without hiding it; otherwise grace expiry hides it. Reads the box state
/// once, at start; never writes.
func adoptShownBoxes() {
    for s in slots {
        guard let st = boxState(s.boxUID), st.shown else { continue }
        s.micName = st.name
        s.goneSince = Date()
        log("slot \(s.n): mic \"\(st.name)\" is shown; kept for \(Int(graceSeconds)) s for its connection")
    }
}

// ---- state shared with the menu bar icon -------------------------------------------------------

/// What the menu bar icon shows, built by the poll thread after every iteration and handed to the main
/// thread whole: the UI never reads a Slot, and never calls CoreAudio or adb.
/// How a phone's audio is cleaned up, chosen per phone (ro.serialno) in the menu.
enum NoiseMode: String, CaseIterable {
    case none, phone, rnnoise
    var title: String {
        switch self {
        case .none: return "None"
        case .phone: return "Phone"
        case .rnnoise: return "RNNoise"
        }
    }
    /// Phone changes scrcpy's audio source, so a switch to or from it restarts scrcpy; None and
    /// RNNoise differ only in the Mac-side processing, which the reader thread switches live.
    var usesPhoneSource: Bool { self == .phone }
    /// A phone with no saved choice gets RNNoise: it runs on the Mac, so it works the same on every
    /// phone, and adds at most 10 ms.
    static let defaultMode = NoiseMode.rnnoise
}

struct SlotInfo {
    let n: Int
    let name: String
    let key: String?          // nil for a box shown at start that no connection has claimed
    let hw: String?
    let present: Bool         // the connection is on adb
    let live: Bool            // audio arrived in the last few seconds
    let muted: Bool
    let noise: NoiseMode
    let goneSince: Date?
}

struct WaitingMic {
    let key: String
    let hw: String
    let name: String
}

struct Snapshot {
    var slots: [SlotInfo] = []
    var waiting: [WaitingMic] = []  // connections with no free slot
    var adbDown = false
    var driverDown: [Int] = []      // slots whose PhoneMic<N>.driver is not loaded

    var present: [SlotInfo] { slots.filter(\.present) }
    var liveCount: Int { slots.filter { $0.present && $0.live && !$0.muted }.count }
    var allMuted: Bool { !present.isEmpty && present.allSatisfy(\.muted) }
    var problems: [String] {
        var l: [String] = []
        if adbDown { l.append("adb server not running \u{2014} check \(adbServerLabel)") }
        for n in driverDown { l.append("PhoneMic\(n) driver not loaded") }
        return l
    }
    var needsAttention: Bool { !problems.isEmpty || !waiting.isEmpty }
    /// The first problem, for the tooltip.
    var attentionText: String {
        if let g = problems.first { return g }
        if let w = waiting.first { return "no free slot for \(textName(w.name))" }
        return ""
    }
    var summary: String {
        let live = liveCount
        if live > 0 { return live == 1 ? "1 mic live" : "\(live) mics live" }
        if allMuted { return "Muted" }
        return present.isEmpty ? "No phones" : "Starting\u{2026}"
    }
}

// ---- commands from the menu ----------------------------------------------------------------------

/// Menu actions run on the main thread but only enqueue a command: the poll thread owns every Slot,
/// and applies the queue at the start of its next iteration (no cross-thread Slot mutation).
enum Command {
    case mute(String), unmute(String)  // Connection.key
    case muteAll, unmuteAll
    case setNoise(String, NoiseMode)  // ro.serialno
}
var pendingCommands: [Command] = []
let commandLock = NSLock()
// Signalled by send() and the CoreAudio listeners so the poll thread's sleep ends early.
let wake = DispatchSemaphore(value: 0)

func send(_ c: Command) {
    commandLock.lock(); pendingCommands.append(c); commandLock.unlock()
    wake.signal()
}

// ---- notifications -------------------------------------------------------------------------------

// A condition must last this long before it is worth a notification: the adb-server job restarts in a
// few seconds (`adb kill-server`, a reinstall) and the driver may not be loaded yet at login.
let alertAfterSeconds = 30.0
// Shorter than alertAfterSeconds: the icon and menu may show what is not yet worth a notification.
let showAfterSeconds = 10.0
// A stream counts as live while PCM arrived this recently (scrcpy writes every ~21 ms).
let liveWithinSeconds = 3.0

/// Posts a notification when the user allowed them (asked once at start); otherwise only logs.
/// Only for something the user can act on: a problem, or a new mic (which starts muted). Never for a
/// disconnect, or a connection back within graceSeconds. With `unmuteKey`, the notification has an
/// Unmute button for that mic (Connection.key).
/// The transport symbol on a light grey rounded tile, as a PNG for a notification attachment (macOS
/// shows it as a thumbnail at the banner's right). A new file each time: the notification system moves
/// the file into its own store. nil if it cannot be written.
func transportTile(usb: Bool) -> URL? {
    let px = 256
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                     bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor(white: 0.9, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: px, height: px), xRadius: 48, yRadius: 48).fill()
    let ink = NSColor(white: 0.15, alpha: 1)
    let img = usb ? usbTrident(height: 70, color: ink)
        : NSImage(systemSymbolName: "wifi", accessibilityDescription: nil)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 110, weight: .semibold).applying(.init(paletteColors: [ink])))
    if let img {
        let s = img.size
        img.draw(in: NSRect(x: (CGFloat(px) - s.width) / 2, y: (CGFloat(px) - s.height) / 2, width: s.width, height: s.height))
    }
    NSGraphicsContext.restoreGraphicsState()
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("phone-mic-\(UUID().uuidString).png")
    guard let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil else { return nil }
    return url
}

func notify(_ title: String, _ body: String, unmuteKey: String? = nil, image: URL? = nil) {
    log("notification: \(title): \(body)")
    guard Bundle.main.bundleIdentifier != nil else { return }
    let center = UNUserNotificationCenter.current()
    center.getNotificationSettings { st in
        guard st.authorizationStatus == .authorized || st.authorizationStatus == .provisional else { return }
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        if let k = unmuteKey { c.categoryIdentifier = newMicCategory; c.userInfo = ["key": k] }
        if let image, let a = try? UNNotificationAttachment(identifier: "transport", url: image) { c.attachments = [a] }
        center.add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }
}

let newMicCategory = "newMic", unmuteAction = "unmute"

// ---- menu bar icon (main thread only) --------------------------------------------------------------

/// Latest snapshot, for a controller created after the first publish. Main thread only.
var latestSnapshot: Snapshot?

func symbolImage(_ name: String, _ description: String) -> NSImage? {
    let i = NSImage(systemSymbolName: name, accessibilityDescription: description)
    i?.isTemplate = true
    return i
}

/// A menu bar image from Resources (tray-<state>.png and @2x, drawn by icon/render-icons.swift): a
/// phone with a mic, as a template so macOS tints it like every other menu bar icon. Falls back to an
/// SF Symbol when run outside the bundle.
func trayImage(_ state: String) -> NSImage? {
    guard let i = Bundle.main.image(forResource: "tray-\(state)") else { return symbolImage("mic", "Phone Mic") }
    i.size = NSSize(width: 18, height: 18)  // the size render-icons.swift draws at (the standard menu bar glyph)
    i.isTemplate = true
    i.accessibilityDescription = "Phone Mic"
    return i
}

/// What a mic's row shows; built from a SlotInfo, or flipped in place by a click before the next
/// snapshot confirms it.
struct MicRowState {
    var status: String
    var muted: Bool
    var live: Bool
    var canToggle: Bool  // present on adb with a key; an away mic's toggle is shown but disabled

    init(_ p: SlotInfo) {
        muted = p.muted; live = p.live && p.present; canToggle = p.key != nil && p.present
        if !p.present {
            let left = max(0, Int(ceil(graceSeconds - Date().timeIntervalSince(p.goneSince ?? Date()))))
            status = "Away \u{2014} mic kept \(left) s"
        } else if p.muted {
            status = "Muted"
        } else {
            status = p.live ? "Live" : "Starting\u{2026}"
        }
    }

    mutating func toggle() {
        muted.toggle()
        live = false
        status = muted ? "Muted" : "Starting\u{2026}"
    }
}

/// The round mute toggle that leads a mic's row, in the style of the Control Center and Wi-Fi menu
/// toggles: a filled circle, green with a white mic while unmuted (the old green "live" dot), grey with
/// a crossed-out mic while muted. Hover and press darken it so it reads as a button; its tooltip and
/// accessibility label say what a click will do. Drawn by hand because a bordered NSButton cannot
/// take this shape in a menu.
final class MuteToggle: NSButton {
    var muted = true { didSet { needsDisplay = true } }
    var dimmed = false { didSet { needsDisplay = true } }  // unmuted but not streaming yet
    private var hovering = false { didSet { needsDisplay = true } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { hovering = true }
    override func mouseExited(with e: NSEvent) { hovering = false }

    override func draw(_ r: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5))
        let fill: NSColor = muted ? .quaternaryLabelColor : .systemGreen
        fill.withAlphaComponent(fill.alphaComponent * (dimmed ? 0.55 : 1)).setFill()
        circle.fill()
        if isEnabled && (hovering || isHighlighted) {
            // labelColor is black in light mode and white in dark, so this darkens or lightens to suit.
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.25 : 0.12).setFill()
            circle.fill()
        }
        let glyph: NSColor = muted ? .labelColor : .white
        let cfg = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [glyph]))
        guard let img = NSImage(systemSymbolName: muted ? "mic.slash.fill" : "mic.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg) else { return }
        let sz = img.size
        img.draw(in: NSRect(x: (bounds.width - sz.width) / 2, y: (bounds.height - sz.height) / 2, width: sz.width, height: sz.height),
                 from: .zero, operation: .sourceOver, fraction: isEnabled ? 1 : 0.5, respectFlipped: true, hints: nil)
    }
}

/// The menu's first row: "Phone Mic — <summary>" in a disabled item's grey, and the app's version in
/// small grey text at the right edge. A custom view, because a menu item's own title cannot
/// right-align part of itself: the menu's width is set by its widest row, and the view takes that
/// width through its autoresizing mask.
final class MenuHeaderView: NSView {
    static let height: CGFloat = 22
    let label = NSTextField(labelWithString: ""), versionLabel = NSTextField(labelWithString: "")

    init(title: String, version: String?) {
        let font = NSFont.menuFont(ofSize: 0), small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        versionLabel.font = small
        versionLabel.textColor = .tertiaryLabelColor
        versionLabel.stringValue = version.map { "v\($0)" } ?? ""
        versionLabel.sizeToFit()
        let vw = versionLabel.frame.width
        // Wide enough for the longest summary seen at build time; the menu widens to its widest row.
        let tw = ceil(NSAttributedString(string: title, attributes: [.font: font]).size().width)
        let h = Self.height
        // 14 matches the left edge of the other rows' content (MicRowView's toggle); 12 at the right.
        let w = 14 + tw + 4 + (vw > 0 ? 16 + vw : 0) + 12
        super.init(frame: NSRect(x: 0, y: 0, width: w, height: h))
        autoresizingMask = [.width]
        label.font = font
        label.textColor = .disabledControlTextColor
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = title
        label.sizeToFit()
        let lh = label.frame.height
        label.frame = NSRect(x: 14, y: floor((h - lh) / 2), width: w - 14 - 12 - (vw > 0 ? 16 + vw : 0), height: lh)
        label.autoresizingMask = [.width]
        addSubview(label)
        if vw > 0 {
            // Both fields are sized to fit, so each baseline sits its font's descender above the field's
            // bottom: this puts the version's baseline on the title's.
            versionLabel.frame = NSRect(x: w - 12 - vw, y: label.frame.minY - font.descender + small.descender,
                                        width: vw, height: versionLabel.frame.height)
            versionLabel.autoresizingMask = [.minXMargin]
            addSubview(versionLabel)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        update(title)
    }
    required init?(coder: NSCoder) { nil }

    func update(_ title: String) {
        label.stringValue = title
        setAccessibilityLabel(versionLabel.stringValue.isEmpty ? title : "\(title), \(versionLabel.stringValue)")
    }
}

/// A mic's menu row as a custom view, so a click on the row or its toggle mutes or unmutes in place:
/// the toggle, then the name and status, then a chevron. Its submenu (set on the item) still opens on hover; a custom view
/// gets no arrow or highlight from AppKit, so the view draws both. A click flips the row at once and
/// keeps the menu open, like other menu toggles; the handler only enqueues a Command (main thread, no
/// CoreAudio or adb), and the snapshot that follows confirms the state through update(_:).
final class MicRowView: NSView {
    static let height: CGFloat = 30, toggleSize: CGFloat = 24
    let label = NSTextField(labelWithString: ""), chevron = NSImageView()
    let toggle = MuteToggle()
    let name: String
    private(set) var state: MicRowState
    let onToggle: (Bool) -> Void  // the new muted value
    private var shownHighlight = false

    init(name: String, state: MicRowState, hasSubmenu: Bool, onToggle: @escaping (Bool) -> Void) {
        self.name = name; self.state = state; self.onToggle = onToggle
        let font = NSFont.menuFont(ofSize: 0)
        // Wide enough for the longest status, so the row does not change width when it flips.
        let textW = ["Away \u{2014} mic kept 00 s", state.status].map { status -> CGFloat in
            let t = menuName(name, font: font, color: .labelColor)
            t.append(NSAttributedString(string: "   \(status)", attributes: [.font: font]))
            return ceil(t.size().width)
        }.max() ?? 0
        let h = Self.height, t = Self.toggleSize
        super.init(frame: NSRect(x: 0, y: 0, width: max(240, 14 + t + 8 + textW + 12 + 26), height: h))
        autoresizingMask = [.width]
        toggle.isBordered = false
        toggle.title = ""
        toggle.setButtonType(.momentaryChange)
        toggle.target = self
        toggle.action = #selector(clicked)
        toggle.frame = NSRect(x: 14, y: (h - t) / 2, width: t, height: t)
        addSubview(toggle)
        label.font = font
        label.frame = NSRect(x: 14 + t + 8, y: (h - 18) / 2, width: textW + 4, height: 18)
        addSubview(label)
        if hasSubmenu {
            chevron.image = symbolImage("chevron.right", "Options")
            chevron.frame = NSRect(x: frame.width - 22, y: (h - 14) / 2, width: 12, height: 14)
            chevron.autoresizingMask = [.minXMargin]
            addSubview(chevron)
        }
        update(state)
    }
    required init?(coder: NSCoder) { nil }

    // A click anywhere on the row toggles too, not just on the circle: the row is one big target.
    // The menu sends a custom view the mouse-up; hovering still opens the submenu.
    override func mouseUp(with e: NSEvent) { clicked() }

    @objc func clicked() {
        guard state.canToggle else { return }
        var s = state
        s.toggle()
        update(s)
        onToggle(s.muted)
    }

    func update(_ s: MicRowState) {
        state = s
        toggle.muted = s.muted
        toggle.dimmed = !s.muted && !s.live
        toggle.isEnabled = s.canToggle
        let verb = s.muted ? "Unmute" : "Mute"
        toggle.toolTip = s.canToggle ? "\(verb) \(textName(name))" : nil
        toolTip = toggle.toolTip  // the whole row toggles, so it says what a click does too
        toggle.setAccessibilityLabel(s.canToggle ? "\(verb) \(textName(name))" : "\(textName(name)), \(s.status)")
        updateText()
    }

    func updateText() {
        let hi = enclosingMenuItem?.isHighlighted ?? false
        shownHighlight = hi
        let font = NSFont.menuFont(ofSize: 0)
        let t = menuName(name, font: font, color: hi ? .selectedMenuItemTextColor : .labelColor)
        t.append(NSAttributedString(string: "   \(state.status)", attributes: [.font: font, .foregroundColor: hi ? NSColor.selectedMenuItemTextColor : NSColor.secondaryLabelColor]))
        label.attributedStringValue = t
        chevron.contentTintColor = hi ? .selectedMenuItemTextColor : .secondaryLabelColor
    }

    override func draw(_ r: NSRect) {
        let hi = enclosingMenuItem?.isHighlighted ?? false
        if hi {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 4, yRadius: 4).fill()
        }
        if hi != shownHighlight { updateText() }
        super.draw(r)
    }
}

/// A plain menu row that does something when clicked and also has a submenu, which AppKit does not
/// offer (an item with a submenu ignores clicks). Used for Open log, whose submenu holds the USB
/// drop logging switch. Same drawing as MicRowView: a custom view gets no highlight or arrow.
final class ActionRowView: NSView {
    let label = NSTextField(labelWithString: ""), chevron = NSImageView()
    let title: String
    let onClick: () -> Void
    private var shownHighlight = false

    init(title: String, onClick: @escaping () -> Void) {
        self.title = title; self.onClick = onClick
        let font = NSFont.menuFont(ofSize: 0)
        let textW = ceil(NSAttributedString(string: title, attributes: [.font: font]).size().width)
        super.init(frame: NSRect(x: 0, y: 0, width: max(240, 14 + textW + 12 + 26), height: 22))
        autoresizingMask = [.width]
        label.font = font
        label.frame = NSRect(x: 14, y: 2, width: textW + 4, height: 18)
        addSubview(label)
        chevron.image = symbolImage("chevron.right", "Options")
        chevron.frame = NSRect(x: frame.width - 22, y: 4, width: 12, height: 14)
        chevron.autoresizingMask = [.minXMargin]
        addSubview(chevron)
        updateText()
    }
    required init?(coder: NSCoder) { nil }

    override func mouseUp(with e: NSEvent) {
        enclosingMenuItem?.menu?.cancelTracking()
        onClick()
    }

    func updateText() {
        let hi = enclosingMenuItem?.isHighlighted ?? false
        shownHighlight = hi
        label.attributedStringValue = NSAttributedString(string: title, attributes: [
            .font: NSFont.menuFont(ofSize: 0), .foregroundColor: hi ? NSColor.selectedMenuItemTextColor : NSColor.labelColor])
        chevron.contentTintColor = hi ? .selectedMenuItemTextColor : .secondaryLabelColor
    }

    override func draw(_ r: NSRect) {
        let hi = enclosingMenuItem?.isHighlighted ?? false
        if hi {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 4, yRadius: 4).fill()
        }
        if hi != shownHighlight { updateText() }
        super.draw(r)
    }
}

// The optional USB drop logger's on switch, off by default: the logger script reads this flag at start.
let usbLoggerOnFlag = supportDir + "/usb-drop-logger.on"

/// Empties every log in logDir and deletes the rotated copies. Truncated, not
/// deleted: the running jobs (this agent, the USB drop logger, the adb server through launchd) hold
/// their file open in append mode, so after truncation their next line starts the empty file again,
/// where a deleted file would keep receiving writes unseen. Returns how many files it touched.
@discardableResult
func clearLogs() -> Int {
    let fm = FileManager.default
    var n = 0
    for name in (try? fm.contentsOfDirectory(atPath: logDir)) ?? [] {
        let path = "\(logDir)/\(name)"
        if name.hasSuffix(".log") {
            if truncate(path, 0) == 0 { n += 1 }
        } else if name.range(of: #"\.log\.\d+(\.gz|\.bz2)?$"#, options: .regularExpression) != nil {
            if (try? fm.removeItem(atPath: path)) != nil { n += 1 }
        }
    }
    return n
}

final class MenuBarController: NSObject, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let menu = NSMenu()
    var snap = Snapshot()
    let live = trayImage("live"), paused = trayImage("paused"), attention = trayImage("attention")
    // While the menu is open, apply() refreshes these in place: a row's toggle keeps the menu open, so
    // the header and Mute all / Unmute all must follow the next snapshot.
    var menuOpen = false
    var headerItem: NSMenuItem?, headerView: MenuHeaderView?, allItem: NSMenuItem?
    var rowViews: [String: MicRowView] = [:]  // by Connection.key

    override init() {
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        apply(latestSnapshot ?? Snapshot())
    }

    func apply(_ s: Snapshot) {
        snap = s
        guard let b = item.button else { return }
        let text: String
        if s.needsAttention {
            b.image = attention
            b.appearsDisabled = false
            text = "Phone Mic needs attention: \(s.attentionText)"
        } else if s.liveCount > 0 {
            b.image = live
            b.appearsDisabled = false
            text = "Phone Mic: \(s.summary)"
        } else if s.allMuted {
            b.image = paused
            b.appearsDisabled = false
            text = "Phone Mic: muted"
        } else {
            b.image = live
            b.appearsDisabled = true  // idle: the live glyph, dimmed
            text = "Phone Mic: \(s.summary)"
        }
        b.toolTip = text
        b.setAccessibilityLabel(text)
        if menuOpen { refreshOpenMenu(s) }
    }

    func menuWillOpen(_ menu: NSMenu) { menuOpen = true }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    /// Updates the open menu from a new snapshot without rebuilding it (rebuilding while it tracks
    /// would drop the hovered item and any open submenu). Mics that appeared or left since it opened
    /// show on the next open.
    func refreshOpenMenu(_ s: Snapshot) {
        let title = "Phone Mic \u{2014} \(s.summary)"
        headerItem?.title = title
        headerView?.update(title)
        if let a = allItem { setAllItem(a, s) }
        for p in s.slots { if let k = p.key { rowViews[k]?.update(MicRowState(p)) } }
    }

    func setAllItem(_ m: NSMenuItem, _ s: Snapshot) {
        m.title = s.allMuted ? "Unmute all" : "Mute all"
        m.action = s.allMuted ? #selector(unmuteAll) : #selector(muteAll)
        m.isEnabled = !s.present.isEmpty
    }

    // Rebuilt on every open, from the latest snapshot, so the grace countdowns are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = snap
        func plain(_ title: String, _ symbol: String? = nil) -> NSMenuItem {
            let m = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            m.isEnabled = false
            if let symbol { m.image = symbolImage(symbol, title) }
            return m
        }
        func action(_ title: String, _ sel: Selector, _ object: Any? = nil) -> NSMenuItem {
            let m = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            m.target = self
            m.representedObject = object
            return m
        }
        rowViews = [:]
        let header = plain("Phone Mic \u{2014} \(s.summary)")
        let hv = MenuHeaderView(title: header.title, version: plistString("CFBundleShortVersionString"))
        header.view = hv
        headerItem = header
        headerView = hv
        menu.addItem(header)
        for g in s.problems { menu.addItem(plain(g, "exclamationmark.triangle")) }
        if !s.slots.isEmpty || !s.waiting.isEmpty { menu.addItem(.separator()) }
        for p in s.slots { menu.addItem(row(p)) }
        for w in s.waiting {
            let m = rowItem(w.name, "Waiting for a free slot", "circle.dotted")
            m.submenu = submenu([action("Copy serial", #selector(copySerial(_:)), w.hw)])
            menu.addItem(m)
        }
        menu.addItem(.separator())
        let all = action("Mute all", #selector(muteAll))
        setAllItem(all, s)
        allItem = all
        menu.addItem(all)
        menu.addItem(.separator())
        menu.addItem(action("Sound Input settings\u{2026}", #selector(openSoundInput)))
        // Open log: click opens it; its submenu holds the USB drop logging switch and Clear logs.
        let logItem = NSMenuItem(title: "Open log", action: nil, keyEquivalent: "")
        var logItems: [NSMenuItem] = []
        if usbLoggerLabel != nil {
            let usb = action("Enhanced USB drop logging", #selector(toggleUSBLogging))
            usb.state = FileManager.default.fileExists(atPath: usbLoggerOnFlag) ? .on : .off
            usb.toolTip = "Streams USB, disk and sleep events to usb-drop-logger.log, to explain an external drive dropping out"
            logItems += [usb, .separator()]
        }
        logItems.append(action("Clear logs\u{2026}", #selector(confirmClearLogs)))
        logItem.submenu = submenu(logItems)
        logItem.view = ActionRowView(title: "Open log") { [weak self] in self?.openLog() }
        menu.addItem(logItem)
        // No Restart item: Quit, then reopening the app, does the same; a deploy restarts it too.
        let quit = action("Quit", #selector(quitAgent))
        quit.keyEquivalent = "q"  // the standard Quit shortcut, while the menu is open
        menu.addItem(quit)
    }

    func submenu(_ items: [NSMenuItem]) -> NSMenu? {
        guard !items.isEmpty else { return nil }
        let m = NSMenu()
        m.autoenablesItems = false
        items.forEach(m.addItem)
        return m
    }

    /// Name, then the status in the secondary colour.
    func rowItem(_ name: String, _ status: String, _ symbol: String) -> NSMenuItem {
        let font = NSFont.menuFont(ofSize: 0)
        let t = menuName(name, font: font, color: .labelColor)
        t.append(NSAttributedString(string: "   \(status)", attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
        let m = NSMenuItem(title: "\(textName(name))   \(status)", action: nil, keyEquivalent: "")
        m.attributedTitle = t
        m.image = symbolImage(symbol, status)
        return m
    }

    /// One mic's row: a custom-view item (mute toggle, name and status, chevron) whose submenu holds
    /// the noise mode and Copy serial. The toggle only enqueues a Command.
    func row(_ p: SlotInfo) -> NSMenuItem {
        let state = MicRowState(p)
        let m = NSMenuItem(title: "\(textName(p.name))   \(state.status)", action: nil, keyEquivalent: "")
        var subs: [NSMenuItem] = []
        func add(_ title: String, _ sel: Selector, _ object: Any, on: Bool = false) {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            i.target = self
            i.representedObject = object
            i.state = on ? .on : .off
            subs.append(i)
        }
        if let hw = p.hw {
            subs.append(NSMenuItem.sectionHeader(title: "Noise cancellation"))
            for mode in NoiseMode.allCases {
                add(mode.title, #selector(setNoise(_:)), [hw, mode.rawValue], on: p.noise == mode)
            }
            subs.append(.separator())
            add("Copy serial", #selector(copySerial(_:)), hw)
        }
        m.submenu = submenu(subs)
        let key = p.key
        let v = MicRowView(name: p.name, state: state, hasSubmenu: m.submenu != nil) { muted in
            if let key { send(muted ? .mute(key) : .unmute(key)) }
        }
        m.view = v
        if let key { rowViews[key] = v }
        return m
    }

    @objc func setNoise(_ i: NSMenuItem) {
        if let a = i.representedObject as? [String], a.count == 2, let mode = NoiseMode(rawValue: a[1]) { send(.setNoise(a[0], mode)) }
    }
    @objc func muteAll() { send(.muteAll) }
    @objc func unmuteAll() { send(.unmuteAll) }
    @objc func copySerial(_ i: NSMenuItem) {
        guard let hw = i.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hw, forType: .string)
    }
    @objc func openSoundInput() {
        for u in ["x-apple.systempreferences:com.apple.Sound-Settings.extension?input",
                  "x-apple.systempreferences:com.apple.Sound-Settings.extension"] {
            if let url = URL(string: u), NSWorkspace.shared.open(url) { return }
        }
    }
    @objc func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
    }
    @objc func toggleUSBLogging() {
        let fm = FileManager.default
        let turnOn = !fm.fileExists(atPath: usbLoggerOnFlag)
        if turnOn { fm.createFile(atPath: usbLoggerOnFlag, contents: nil) }
        else { try? fm.removeItem(atPath: usbLoggerOnFlag) }
        log("enhanced USB drop logging turned \(turnOn ? "on" : "off") from the menu")
        // The job reads the flag at start; -k restarts it now (off: it then only sleeps).
        guard let label = usbLoggerLabel else { return }
        DispatchQueue.global().async {
            run("/bin/launchctl", ["kickstart", "-k", "gui/\(getuid())/\(label)"], stderr: true)
        }
    }
    @objc func confirmClearLogs() {
        // Irreversible, so it asks first. An accessory app must come forward for the alert to show.
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Clear all logs?"
        a.informativeText = "Empties every log in \(logDirShown) (Phone Mic, adb and any other job that logs there) and deletes the older copies. This cannot be undone."
        a.addButton(withTitle: "Clear Logs")
        a.addButton(withTitle: "Cancel")
        a.buttons[0].hasDestructiveAction = true
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let n = clearLogs()
        log("logs cleared from the menu (\(n) files)")
    }
    @objc func quitAgent() {
        // Stays quit until the next login or deploy (or opening the app, which then runs outside
        // launchd): bootout unloads the job, so KeepAlive does not start it again; the plist stays in
        // ~/Library/LaunchAgents. bootout stops the job's `open -W`, not this app (LaunchServices
        // started it), so the SIGTERM after it ends the app; its handler stops scrcpy. The mics stay
        // shown and silent, and the next start adopts them. Off the main thread: launchctl and the
        // adb restart block. Not `launchctl kickstart -k` or `kill` alone: kickstart kills only the
        // job's `open`, and the new `open` finds this app still running and waits on it; a bare
        // SIGTERM ends the app, but KeepAlive starts it again after ThrottleInterval.
        log("quit requested from the menu")
        DispatchQueue.global().async {
            rotateAdbLogIfDue("Phone Mic quit")
            run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(agentLabel)"], stderr: true)
            kill(getpid(), SIGTERM)
        }
    }

    // An accessory app counts as foreground, where macOS shows no banner unless the delegate asks.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner])
    }

    // The Unmute button of a new mic's notification. Only enqueues a Command, like the menu.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        if response.actionIdentifier == unmuteAction, let k = response.notification.request.content.userInfo["key"] as? String {
            send(.unmute(k))
        }
        done()
    }
}

var controller: MenuBarController?

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        let c = MenuBarController()
        controller = c
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = c
        center.setNotificationCategories([UNNotificationCategory(
            identifier: newMicCategory, actions: [UNNotificationAction(identifier: unmuteAction, title: "Unmute")],
            intentIdentifiers: [])])
        // Once at start; macOS remembers the answer. When denied, notify() only logs.
        center.requestAuthorization(options: [.alert]) { granted, err in
            log("notifications \(granted ? "allowed" : "not allowed")\(err.map { " (\($0))" } ?? "")")
        }
    }
}

// ---- poll thread -----------------------------------------------------------------------------------
// Everything below up to "main" runs on one background thread, which owns every Slot and all the state
// here. The main thread only draws the menu bar icon (see the header).

var warned = Set<String>()
// Connection keys ("<ro.serialno> usb|wifi") of mics the user unmuted; every other mic is muted, so a
// phone that connects streams nothing until the user says so. Kept in UserDefaults: agent restarts
// (every deploy) must not cut a mic that is in use, and a phone that reconnects keeps its choice. A
// muted mic stays shown (hiding it would kill any recording from it) and silent; no scrcpy runs for it.
let unmutedKey = "unmuted"
var unmuted = Set(UserDefaults.standard.stringArray(forKey: unmutedKey) ?? [])
func isMuted(_ key: String) -> Bool { !unmuted.contains(key) }
func saveUnmuted() { UserDefaults.standard.set(unmuted.sorted(), forKey: unmutedKey) }
// Problems, as state; each is cleared when its condition clears.
var adbDownSince: Date?
var driverDownSince: [Int: Date] = [:]  // slot -> since when its driver was not loaded
var waitingMics: [String: WaitingMic] = [:]  // Connection.key -> connection with no free slot
var notified = Set<String>()  // alerts already sent in the current episode
var lastStatsLog = Date()
let statsEverySeconds = 60.0

// The noise mode per phone, by ro.serialno, kept across restarts: noiseModeKey holds the mode's raw
// value.
let noiseModeKey = "noiseMode"
func noiseMode(_ hw: String) -> NoiseMode {
    (UserDefaults.standard.dictionary(forKey: noiseModeKey)?[hw] as? String).flatMap(NoiseMode.init) ?? NoiseMode.defaultMode
}
/// Applies what the menu asked for. Called at the start of every iteration.
func drainCommands() {
    commandLock.lock(); let cmds = pendingCommands; pendingCommands = []; commandLock.unlock()
    var mutedNow = false
    func mute(_ key: String) {
        guard unmuted.remove(key) != nil else { return }
        mutedNow = true
        saveUnmuted()
        for s in slots where s.key == key { log("slot \(s.n): \"\(s.micName ?? key)\" muted from the menu"); s.stopStream() }
    }
    func unmute(_ key: String) {
        guard unmuted.insert(key).inserted else { return }
        saveUnmuted()
        // The poll that follows starts the stream again.
        for s in slots where s.key == key { log("slot \(s.n): \"\(s.micName ?? key)\" unmuted from the menu"); s.lastStart = .distantPast }
    }
    for c in cmds {
        switch c {
        case .mute(let k): mute(k)
        case .unmute(let k): unmute(k)
        case .muteAll: for k in slots.compactMap({ $0.conn != nil ? $0.key : nil }) { mute(k) }
        case .unmuteAll: for k in slots.compactMap({ $0.conn != nil ? $0.key : nil }) { unmute(k) }
        case .setNoise(let hw, let mode):
            let old = noiseMode(hw)
            guard mode != old else { break }
            var d = UserDefaults.standard.dictionary(forKey: noiseModeKey) ?? [:]
            d[hw] = mode.rawValue
            UserDefaults.standard.set(d, forKey: noiseModeKey)
            if mode.usesPhoneSource != old.usesPhoneSource {
                log("noise mode \(mode.title) for \(hw) (was \(old.title)); restarting its streams")
                // Restarted by the stream step of this poll, with the new audio source.
                for s in slots where s.hw == hw && s.stream != nil { s.stopStream(); s.lastStart = .distantPast }
            } else {
                log("noise mode \(mode.title) for \(hw) (was \(old.title)); applied to its running streams")
                for s in slots where s.hw == hw { s.stream?.denoise.store(mode == .rnnoise, ordering: .relaxed) }
            }
        }
    }
    // The user just muted the last streaming phone: nothing streams, so this is a chance to rotate
    // the adb server's log (see "the adb server's log"). Not at start, where every phone is muted by
    // default but nobody chose that moment.
    if mutedNow && slots.allSatisfy({ $0.conn == nil || ($0.key.map(isMuted) ?? true) }) {
        rotateAdbLogIfDue("all phones muted from the menu")
    }
}

func buildSnapshot() -> Snapshot {
    var snap = Snapshot()
    snap.slots = slots.filter { $0.micName != nil || $0.conn != nil }.map { s in
        let live = s.stream.map { $0.running && ($0.silentFor ?? .infinity) < liveWithinSeconds } ?? false
        return SlotInfo(n: s.n, name: s.micName ?? "", key: s.key, hw: s.hw, present: s.conn != nil, live: live,
                        muted: s.key.map(isMuted) ?? false,
                        noise: s.hw.map(noiseMode) ?? NoiseMode.defaultMode, goneSince: s.goneSince)
    }
    snap.waiting = waitingMics.values.sorted { $0.name < $1.name }
    // Shown only once a condition has lasted showAfterSeconds, so an adb-server restart (a few seconds)
    // or the driver loading late at login does not flash the attention icon.
    let now = Date()
    snap.adbDown = adbDownSince.map { now.timeIntervalSince($0) >= showAfterSeconds } ?? false
    snap.driverDown = driverDownSince.filter { now.timeIntervalSince($0.value) >= showAfterSeconds }.keys.sorted()
    return snap
}

/// Notifications for what needs the user: once per episode, and a new episode only after the condition
/// cleared (`notified` keeps a key only while its condition holds).
func evaluateAlerts() {
    let now = Date()
    var due: [String: (String, String)] = [:]
    if let t = adbDownSince, now.timeIntervalSince(t) > alertAfterSeconds {
        due["adb"] = ("Phone Mic: adb server down", "adb is not listening on 127.0.0.1:5037. Check the LaunchAgent \(adbServerLabel).")
    }
    for (n, t) in driverDownSince where now.timeIntervalSince(t) > alertAfterSeconds {
        due["driver-\(n)"] = ("Phone Mic: driver not loaded", "PhoneMic\(n).driver is not loaded by coreaudiod, so a phone cannot get its mic.")
    }
    for (k, v) in due where notified.insert(k).inserted { notify(v.0, v.1) }
    notified = notified.filter { due[$0] != nil }
}

/// Sleeps until the next poll, or until a menu action or a CoreAudio listener calls wake.
func waitForNextPoll() {
    _ = wake.wait(timeout: .now() + pollSeconds)
    // Several signals at once; one iteration handles them all.
    while wake.wait(timeout: .now()) == .success {}
}

func warnOnce(_ key: String, _ msg: String) { if warned.insert(key).inserted { log(msg) } }

/// One poll.
func pollOnce() {
    // No server (the adb-server job restarting, or not loaded): wait rather than start one. Slots are
    // left as they are; a connection that really left is handled once the server is back.
    guard adbServerUp() else {
        adbDownSince = adbDownSince ?? Date()
        warnOnce("no-adb-server", "no adb server on 127.0.0.1:5037 (LaunchAgent \(adbServerLabel)); waiting")
        return
    }
    adbDownSince = nil
    if warned.remove("no-adb-server") != nil { log("adb server is back") }
    var waitingNow: [String: WaitingMic] = [:]
    var driverNow: [Int: Date] = [:]
    let inUse = Set(slots.compactMap { $0.conn?.serial })
    let conns = connections(inUse: inUse)
    let byKey = Dictionary(conns.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })

    // Connections that left: the stream stops, the slot and its mic stay for the grace period. The
    // same phone and transport under a new adb serial (Wi-Fi reconnect) keeps its mic and restarts.
    for s in slots {
        guard let c = s.conn else { continue }
        if let now = byKey[c.key] {
            guard now != c else { continue }
            log("slot \(s.n): \(c.serial) -> \(now.serial)")
            s.stopStream()
            s.conn = now
            s.lastStart = .distantPast
            continue
        }
        s.stopStream()
        s.conn = nil
        s.goneSince = Date()
        log("slot \(s.n): \(c.serial) gone; mic \"\(s.micName ?? "")\" kept for \(Int(graceSeconds)) s")
    }
    // Mics away longer than the grace period are hidden (adopted boxes too: key nil, micName set).
    // Before the assignment below, so a waiting connection gets the freed slot in the same poll.
    for s in slots where s.conn == nil && s.micName != nil {
        guard let t = s.goneSince, Date().timeIntervalSince(t) >= graceSeconds else { continue }
        publish(s.boxUID, nil)
        log("slot \(s.n): away \(Int(graceSeconds)) s; mic \"\(s.micName ?? "")\" hidden")
        s.key = nil
        s.hw = nil
        s.micName = nil
        s.goneSince = nil
    }
    // Connections without a slot: one coming back gets the slot it holds; one whose mic name matches a
    // box shown at agent start takes that box; a new one gets a free (hidden) slot, named and shown
    // now, and otherwise waits. Never a slot in its grace period: taking it would hide and rename a mic
    // that something may be recording from.
    for c in conns where !slots.contains(where: { $0.conn?.key == c.key }) {
        if let held = slots.first(where: { $0.key == c.key }) {
            held.conn = c
            held.goneSince = nil
            held.lastStart = .distantPast
            log("slot \(held.n): \(c.serial) back; mic \"\(held.micName ?? "")\" kept")
            continue
        }
        guard let phone = displayName(c) else { continue }
        let name = micName(phone, usb: c.usb)
        if let adopted = slots.first(where: { $0.key == nil && $0.micName == name }) {
            adopted.key = c.key
            adopted.hw = c.hw
            adopted.conn = c
            adopted.goneSince = nil
            log("slot \(adopted.n): mic \"\(name)\" taken over by \(c.serial)")
            continue
        }
        guard let free = slots.first(where: { $0.key == nil && $0.micName == nil }) else {
            waitingNow[c.key] = WaitingMic(key: c.key, hw: c.hw, name: name)
            warnOnce("full-\(c.key)", "no free slot for \"\(name)\" (\(slots.count) slots; PhoneMicSlots in Info.plist); waiting for one")
            continue
        }
        // At login, or right after a driver is (re)installed, coreaudiod may not have loaded it yet.
        guard publish(free.boxUID, name) else {
            driverNow[free.n] = driverDownSince[free.n] ?? Date()
            warnOnce("driver-\(free.n)", "slot \(free.n): PhoneMic\(free.n).driver not loaded; retrying")
            continue
        }
        warned.remove("driver-\(free.n)")
        warned.remove("full-\(c.key)")
        free.micName = name
        free.key = c.key
        free.hw = c.hw
        free.conn = c
        free.goneSince = nil
        free.lastStart = .distantPast
        log("slot \(free.n): mic \"\(name)\" shown for \(c.serial)")
        if isMuted(c.key) {
            notify("\(textName(name)) mic found", "Muted. Unmute it here or in the Phone Mic menu.",
                   unmuteKey: c.key, image: transportTile(usb: c.usb))
        } else {
            notify("\(textName(name)) mic found", "Streaming (unmuted earlier).", image: transportTile(usb: c.usb))
        }
    }
    // Streams: every present, unmuted connection streams; scrcpy that exited is restarted with a
    // backoff. Output units are re-bound when the listeners report a device change or a coreaudiod
    // restart, and retried each poll while a stream has none (its feed was not there yet).
    let restarted = audioServiceRestarted.exchange(false, ordering: .relaxed)
    let changed = devicesChanged.exchange(false, ordering: .relaxed) || restarted
    if restarted { log("coreaudiod restarted; rebinding the outputs") }
    for s in slots {
        guard let c = s.conn, let key = s.key else { continue }
        if isMuted(key) { if s.stream != nil { s.stopStream() }; continue }
        if let st = s.stream {
            // A scrcpy that runs but delivers nothing (the phone's capture stalled, a half-dead link)
            // would leave the mic silent for good; restart it like one that exited.
            let silent = st.silentFor ?? Double(DispatchTime.now().uptimeNanoseconds - st.startedAt) / 1e9
            if st.running && silent < stalledAfterSeconds {
                if changed || st.unit == nil { st.ensureOutput(force: restarted) }
                continue
            }
            if st.running {
                log("slot \(s.n): no audio from \(c.serial) for \(Int(silent)) s; restarting scrcpy")
            } else {
                // terminationStatus is the exit code, or the signal number for a crash.
                let how = st.process.terminationReason == .uncaughtSignal ? "signal " : ""
                log("slot \(s.n): scrcpy for \(c.serial) exited (\(how)\(st.process.terminationStatus))")
            }
            s.stopStream()
        }
        if Date().timeIntervalSince(s.lastStart) >= restartBackoffSeconds {
            s.startStream(noise: noiseMode(c.hw))
        }
    }
    // Discovery last, so it never delays the streams above: a phone it connects gets its slot on the
    // next poll (woken at once). `adb mdns services` is one 20 ms call (the old dns-sd browses blocked
    // this thread about 6 s each), so it runs every poll; connect attempts are rate-limited per phone.
    if connectAdvertisedPhones(knownWifi: Set(conns.filter { !$0.usb }.map(\.hw))) { wake.signal() }
    // Buffer health, for tuning Ring's latency budget: one line per streaming slot every interval, even
    // with 0 underruns and 0 trims. It was once logged only when something happened, but a passive watch could not see
    // the pauses the buffer rode out, so the pause counts were only lower bounds (2026-12-07); the
    // longest pause shows how close each minute came to the cushion. The pause is the true maximum gap
    // between reads over the interval (maxGap, taken and reset here); one still in progress is counted
    // in the interval where it ends. A slot with no stream, or no audio yet, logs nothing.
    // The fill (min, mean and max over the interval, from the ring's 2 s windows), the drift
    // correction's target and its rate now show what the correction is doing; "fill n/a" when no window
    // ended in the interval.
    if Date().timeIntervalSince(lastStatsLog) >= statsEverySeconds {
        lastStatsLog = Date()
        for s in slots {
            guard let st = s.stream else { continue }
            let u = st.ring.underruns.load(ordering: .relaxed), t = st.ring.trims.load(ordering: .relaxed)
            guard st.lastData.load(ordering: .relaxed) != 0 else { continue }
            let gap = st.maxGap.exchange(0, ordering: .relaxed) / 1_000_000
            let r = st.ring, ms = r.msFrames
            let lo = r.fillMin.exchange(Int.max, ordering: .relaxed), hi = r.fillMax.exchange(0, ordering: .relaxed)
            let sum = r.fillSum.exchange(0, ordering: .relaxed), count = r.fillCount.exchange(0, ordering: .relaxed)
            // The ring adds a window's figures one at a time, so a swap here can split a window
            // between two lines: harmless, but a line left with a sum and no extremes says n/a.
            let fill = count > 0 && lo <= hi ? "fill min \(lo / ms) mean \(sum / count / ms) max \(hi / ms) ms" : "fill n/a"
            let ppm = r.ratePPM.load(ordering: .relaxed)
            log("slot \(s.n): \(u - st.reportedUnderruns) underrun(s), \(t - st.reportedTrims) trim(s), longest pause \(gap) ms in the last \(Int(statsEverySeconds)) s, "
                + "\(fill), target \(r.targetFill.load(ordering: .relaxed) / ms) ms, rate \(ppm > 0 ? "+" : "")\(ppm) ppm")
            st.reportedUnderruns = u; st.reportedTrims = t
        }
    }
    waitingMics = waitingNow
    driverDownSince = driverNow
}

/// Runs on the poll thread for the agent's whole life.
func pollMain() {
    // FIFOs from a previous agent that was killed without its SIGTERM handler.
    try? FileManager.default.removeItem(at: fifoDir)
    // Callbacks, not polling: they only raise a flag and wake the poll thread.
    let listenerQueue = DispatchQueue(label: "coreaudio-listeners")
    var devs = addr(kAudioHardwarePropertyDevices)
    AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devs, listenerQueue) { _, _ in
        devicesChanged.store(true, ordering: .relaxed); wake.signal()
    }
    var restart = addr(kAudioHardwarePropertyServiceRestarted)
    AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &restart, listenerQueue) { _, _ in
        audioServiceRestarted.store(true, ordering: .relaxed); wake.signal()
    }
    // No blanket hide: whatever the boxes show now stays (see the header).
    adoptShownBoxes()
    log("started with \(slots.count) slot(s)")
    while true {
        drainCommands()
        pollOnce()
        let snap = buildSnapshot()
        evaluateAlerts()
        DispatchQueue.main.async {
            latestSnapshot = snap
            controller?.apply(snap)
        }
        waitForNextPoll()
    }
}

// ---- main ----------------------------------------------------------------------------------

// Handled on a queue, not in a C signal handler, so the handler may take locks.
let signalQueue = DispatchQueue(label: "signals")
var signalSources: [DispatchSourceSignal] = []
for sig in [SIGTERM, SIGINT] {
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
    src.setEventHandler {
        // No CoreAudio here, and the mics stay shown: hiding them would end a recording. The output
        // units go with the process; the next agent adopts the boxes (adoptShownBoxes).
        childLock.lock(); let kids = Array(children); childLock.unlock()
        terminateAndWait(kids)
        try? FileManager.default.removeItem(at: fifoDir)
        exit(0)
    }
    src.resume()
    signalSources.append(src)
}

// `kill -USR1 <pid>` posts a sample "mic found" notification for each connected mic, to check how
// notifications look without unplugging a phone. Main queue: it reads latestSnapshot.
signal(SIGUSR1, SIG_IGN)
let testNotifySource = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
testNotifySource.setEventHandler {
    for p in latestSnapshot?.present ?? [] {
        notify("\(textName(p.name)) mic found", "Test notification (SIGUSR1); the real one says whether it is muted.",
               image: transportTile(usb: splitMicName(p.name).usb ?? false))
    }
}
testNotifySource.resume()

// `kill -USR2 <pid>` pops the menu up near the top right of the main screen, so it can be captured for
// screenshots and checked without a pointer. Not a click on the menu bar icon: scripted clicks on a
// menu bar extra are unreliable, and on a full menu bar the icon can be hidden. Escape closes it.
signal(SIGUSR2, SIG_IGN)
let openMenuSource = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
openMenuSource.setEventHandler {
    guard let c = controller, let screen = NSScreen.main else { return }
    let f = screen.visibleFrame
    c.menu.popUp(positioning: nil, at: NSPoint(x: f.maxX - 420, y: f.maxY - 8), in: nil)
}
openMenuSource.resume()

// One agent at a time: a second copy (started other than through `open`) would fight over the slots.
let lockDir = supportDir
try? FileManager.default.createDirectory(atPath: lockDir, withIntermediateDirectories: true)
let lockFD = open(lockDir + "/phone-mic.lock", O_CREAT | O_RDWR, 0o644)
if lockFD < 0 || flock(lockFD, LOCK_EX | LOCK_NB) != 0 { exit(0) }

// After the lock, so a second copy that exits at once does not take over or rotate the log.
startLogFile()

// No App Nap: macOS naps a windowless background app, throttling its threads. The FIFO readers of
// both streams then paused together for up to ~400 ms (the agent's stats, 2026-12-07) while a
// separate reader of the same phone saw at most 81 ms, so the ring ran dry several times a minute.
// latencyCritical because the readers feed real-time audio; idle system sleep stays allowed.
let noNap = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                  reason: "Streaming phone microphones")

// The main thread runs the menu bar icon; the poll loop gets its own thread.
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let appDelegate = AppDelegate()
application.delegate = appDelegate
let pollThread = Thread { pollMain() }
pollThread.name = "phone-mic-poll"
pollThread.stackSize = 4 << 20
pollThread.start()
application.run()
