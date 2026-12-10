#Requires AutoHotkey v2.0

global G_FsmTestMode := true
global G_ServerApiKey := "super-secret-token"
global G_ServerHost := "127.0.0.1"
global G_ServerPort := 18335
global G_ControllerPort := 18335
global G_Theme := "dark"
global G_CurrentLang := "en"
global G_DefaultLanguage := "en"
global G_DefaultZoom := 100
global G_AutoUpdate := 0
global G_AutoSave := 0
global G_AutoSaveOnClose := 0
global G_ServerStatus := "Running"
global G_DeliveryMode := "container"
global G_WebTabMode := "container"
global langCodes := []
global G_CapturedRuns := []
global G_CapturedMsgBoxes := []

#Include "..\..\Lib\B64Util.ahk"
#Include "..\kardenwort-window.ahk"
#Include "mock_gui.ahk"

Run(target, workingDir := "", options := "", &outputVarPID?) {
    global G_CapturedRuns
    G_CapturedRuns.Push({ target: target, workingDir: workingDir, options: options })
    if IsSetRef(&outputVarPID)
        outputVarPID := 0
}

MsgBox(text := "", title := "", options := "") {
    global G_CapturedMsgBoxes
    G_CapturedMsgBoxes.Push({ text: text, title: title, options: options })
    return "OK"
}

TrayTip(text := "", title := "", options := "") {
}

global passed := 0
global failed := 0
outFile := A_ScriptDir "\phase4_test_results.txt"
try FileDelete(outFile)
SetTimer(() => (FileAppend("FAIL: Phase4 test watchdog timeout`n", outFile), ExitApp(2)), -30000)
OnError((err, mode) => (FileAppend("FAIL: Unhandled AHK error: " err.Message " (line " err.Line ")`n", outFile), ExitApp(2)))

Check(cond, msg) {
    global passed, failed, outFile
    if (cond) {
        passed += 1
        FileAppend("PASS: " msg "`n", outFile)
    } else {
        failed += 1
        FileAppend("FAIL: " msg "`n", outFile)
    }
}

CheckThrows(fn, msg) {
    threw := false
    try fn()
    catch {
        threw := true
    }
    Check(threw, msg)
}

; 1. Pure JsonParser tests
parsed := JsonParse('{"a": 1, "b": true, "c": false, "d": null, "e": [1, "hi\n\u0041\uD83D\uDE00"], "f": 2.5}')
Check(parsed["a"] == 1 && Type(parsed["a"]) == "Integer", "JsonParse integer")
Check(JsonIsBool(parsed["b"]) && parsed["b"].value == true, "JsonParse true bool identity")
Check(JsonIsBool(parsed["c"]) && parsed["c"].value == false, "JsonParse false bool identity")
Check(JsonIsNull(parsed["d"]), "JsonParse null identity")
Check(parsed["e"].Length == 2 && InStr(parsed["e"][2], "A"), "JsonParse array and unicode escape")
Check(Type(parsed["f"]) == "Float", "JsonParse float")
CheckThrows(() => JsonParse('{"k":1,"k":2}'), "JsonParse rejects duplicate keys")
CheckThrows(() => JsonParse('{"k":1} trailing'), "JsonParse rejects trailing garbage")
CheckThrows(() => JsonParse('[[[[[1]]]]]', 1024, 3), "JsonParse enforces depth limit")
CheckThrows(() => JsonParse('{"a":1}', 4, 32), "JsonParse enforces byte limit")

; 2. LoadCommittedPreferences strict typed validation & reordered revisions
reordered := '{"data":{"state_authority":"sqlite","preferences":{"revisions":{"default_zoom":1,"theme":2},"values":{"default_language":"de","theme":"light","default_zoom":125,"auto_inject_updates":true,"auto_save_on_edit":false,"auto_save_on_close":true}},"ui":{"default_language":"de","theme":"light","default_zoom":125,"auto_inject_updates":true,"auto_save_on_edit":false,"auto_save_on_close":true}}}'
Check(LoadCommittedPreferences(reordered), "LoadCommittedPreferences accepts valid reordered revisions")
Check(G_CurrentLang == "de" && G_Theme == "light" && G_DefaultZoom == 125 && G_AutoUpdate == true && G_AutoSave == false && G_AutoSaveOnClose == true, "LoadCommittedPreferences projects all globals atomically")

; Inconsistent ui vs preferences.values must fail without mutating globals
inconsistent := '{"data":{"state_authority":"sqlite","preferences":{"values":{"default_language":"fr","theme":"dark","default_zoom":150,"auto_inject_updates":false,"auto_save_on_edit":true,"auto_save_on_close":false}},"ui":{"default_zoom":99}}}'
Check(!LoadCommittedPreferences(inconsistent), "LoadCommittedPreferences rejects ui/values mismatch")
Check(G_CurrentLang == "de" && G_DefaultZoom == 125, "Failed snapshot preserves previous committed globals")

; Boolean in default_zoom must fail
boolZoom := '{"data":{"state_authority":"sqlite","preferences":{"values":{"default_language":"fr","theme":"dark","default_zoom":true,"auto_inject_updates":false,"auto_save_on_edit":true,"auto_save_on_close":false}}}}'
Check(!LoadCommittedPreferences(boolZoom), "LoadCommittedPreferences rejects boolean default_zoom")

; 3. Token-free browser URLs
G_ServerApiKey := "secret123"
G_Theme := "dark"
deskUrl := BuildDeskBrowserUrl("20261126200001", 2)
verifyUrl := BuildVerifyLanguageUrl("20261126200001")
Check(!InStr(deskUrl, "token=") && !InStr(deskUrl, "secret123"), "BuildDeskBrowserUrl omits token")
Check(!InStr(verifyUrl, "token=") && !InStr(verifyUrl, "secret123"), "BuildVerifyLanguageUrl omits token")
Check(InStr(deskUrl, "session_zid=20261126200001") && InStr(deskUrl, "seq_num=2"), "BuildDeskBrowserUrl preserves params")

; 4. Forward-slash path extraction, IPv6 bracketing, and INI comment stripping
Check(ExtractParentDir("../20260629183335-kardenwort-desk/kardenwort_desk.py") == "..\20260629183335-kardenwort-desk", "ExtractParentDir handles forward slashes")
Check(ExtractParentDir("U:\voothi\20260629183335-kardenwort-desk\kardenwort_desk.py") == "U:\voothi\20260629183335-kardenwort-desk", "ExtractParentDir handles backslashes")
Check(StripIniComment("30000 `; ms") == "30000", "StripIniComment strips inline comment")
G_ServerHost := "::1"
ep6 := ResolveControllerEndpoint()
Check(ep6.baseUrl == "http://[::1]:18335", "ResolveControllerEndpoint brackets IPv6 host")
G_ServerHost := "127.0.0.1"

; 5. DeskStartup.Receive guards COM exceptions cleanly
class FailingWinHttp {
    Status {
        get {
            throw Error("Simulated WinHTTP COM failure")
        }
    }
    ResponseText {
        get {
            throw Error("Simulated WinHTTP COM failure")
        }
    }
}
ds := DeskStartup("127.0.0.1", 18335, "tok", 5000, 100)
ds.phase := "waiting"
ds.gen := 1
ds.requestGen := 1
ds.request := FailingWinHttp()
comSafe := true
try ds.Receive()
catch {
    comSafe := false
}
Check(comSafe && ds.phase == "waiting", "DeskStartup.Receive catches COM error and stays waiting")

; 6. CycleLanguage guards empty langCodes
langCodes := []
Check(CycleLanguage() == false, "CycleLanguage returns false on empty langCodes")

; ===================================================================================
; Phase 1 Reproductions (20261208095804)
; ===================================================================================

global G_Phase4TempDirs := []
global G_Phase4ServerPid := 0
global G_Phase4ServerPy := ""
global G_Phase4ReadyFile := ""
global G_Phase4V4Port := 0
global G_Phase4V6Port := 0

RegisterPhase4TempDir(dirPath) {
    global G_Phase4TempDirs
    try DirCreate(dirPath)
    G_Phase4TempDirs.Push(dirPath)
    return dirPath
}

HttpSimpleRequest(method, url, body := "", timeoutMs := 2000) {
    http := ComObject("WinHttp.WinHttpRequest.5.1")
    http.Open(method, url, false)
    http.SetTimeouts(1000, 1000, timeoutMs, timeoutMs)
    if (body != "") {
        http.SetRequestHeader("Content-Type", "application/json; charset=utf-8")
        http.Send(body)
    } else {
        http.Send()
    }
    return { status: http.Status, text: http.ResponseText }
}

GetTrayMenuText(pos) {
    buf := Buffer(512, 0)
    DllCall("GetMenuStringW", "Ptr", A_TrayMenu.Handle, "UInt", pos, "Ptr", buf, "Int", 256, "UInt", 0x400)
    return StrGet(buf)
}

CleanupPhase4Harness(*) {
    global G_Phase4V4Port, G_Phase4ServerPid, G_Phase4ServerPy, G_Phase4ReadyFile, G_Phase4TempDirs
    if (G_Phase4V4Port) {
        try HttpSimpleRequest("POST", "http://127.0.0.1:" G_Phase4V4Port "/__quit", "", 500)
    }
    if (G_Phase4ServerPid) {
        try ProcessClose(G_Phase4ServerPid)
    }
    if (G_Phase4ServerPy != "")
        try FileDelete(G_Phase4ServerPy)
    if (G_Phase4ReadyFile != "")
        try FileDelete(G_Phase4ReadyFile)
    for d in G_Phase4TempDirs {
        try DirDelete(d, true)
    }
}
OnExit(CleanupPhase4Harness)

StartPhase4DualStackServer() {
    global G_Phase4ServerPid, G_Phase4ServerPy, G_Phase4ReadyFile, G_Phase4V4Port, G_Phase4V6Port
    stamp := A_TickCount "_" DllCall("GetCurrentProcessId")
    G_Phase4ServerPy := A_Temp "\karden_p4_srv_" stamp ".py"
    G_Phase4ReadyFile := A_Temp "\karden_p4_ready_" stamp ".txt"
    try FileDelete(G_Phase4ServerPy)
    try FileDelete(G_Phase4ReadyFile)

    serverCode := '
(LTrim0 `
import json, os, socket, sys, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

ready_path = sys.argv[1]
state = {"health_ok": True, "render_mode": "default", "last_render": "", "shutdown_hits": 0, "force_403": False}

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        p = urlparse(self.path)
        qs = parse_qs(p.query)
        if p.path == "/api/v1/health":
            if state["health_ok"]:
                self._send(200, "{\"ok\":true}")
            else:
                self._send(503, "{\"ok\":false}")
            return
        if p.path == "/__set_health":
            state["health_ok"] = qs.get("ok", ["1"])[0] == "1"
            self._send(200, "ok")
            return
        if p.path == "/__set_force_403":
            state["force_403"] = qs.get("on", ["0"])[0] == "1"
            self._send(200, "ok")
            return
        if p.path == "/api/v1/config" and state["force_403"]:
            self._send(403, json.dumps({"status": "error", "error_code": "TOKEN_NOT_CONFIGURED", "message": "API token not configured"}))
            return
        if p.path == "/__set_render_mode":
            state["render_mode"] = qs.get("mode", ["default"])[0]
            self._send(200, "ok")
            return
        if p.path == "/__last_render":
            self._send(200, state["last_render"])
            return
        self._send(404, "not found")

    def do_POST(self):
        p = urlparse(self.path)
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode("utf-8", errors="replace") if length else ""
        if p.path == "/api/v1/shutdown":
            state["shutdown_hits"] += 1
            self._send(200, "{\"ok\":true}")
            return
        if p.path == "/api/v1/test-403":
            self._send(403, json.dumps({"status": "error", "error_code": "TOKEN_NOT_CONFIGURED", "message": "API token not configured"}))
            return
        if p.path in ("/api/v1/set-language", "/session/save") and state["force_403"]:
            self._send(403, json.dumps({"status": "error", "error_code": "TOKEN_NOT_CONFIGURED", "message": "API token not configured"}))
            return
        if p.path == "/api/v1/render":
            state["last_render"] = raw
            use_ascii = True
            if state["render_mode"] == "html_decoy":
                payload = {"status": "success", "html": "{\"children\":[\"fake\"]}", "children": ["--restore", "real.tsv"]}
            elif state["render_mode"] == "large_full":
                html_chunk = "<div class=\"row\">Gr\u00fc\u00dfe \u2014 \u041f\u0440\u0438\u0432\u0435\u0442</div>\n"
                payload = {
                    "status": "success",
                    "data": {
                        "ok": True,
                        "zid": "20261210000001",
                        "session_zid": "20261210000001",
                        "html": html_chunk * 40000,
                        "html_b64": "QUFB" * 524288,
                        "children": ["--restore", "C:\\tmp\\large_child.tsv"],
                    },
                }
                use_ascii = False
            elif state["render_mode"] == "metadata_only":
                payload = {
                    "status": "success",
                    "data": {
                        "ok": True,
                        "zid": "20261210000001",
                        "session_zid": "20261210000001",
                        "children": ["--seq-num", "2", "--restore", "C:\\tmp\\20261210000002-s1.en.tsv"],
                    },
                }
            else:
                payload = {"status": "success", "html_b64": "PGgxPiJjaGlsZHJlbiI6WyJmYWtlIl08L2gxPg==", "children": ["--restore", "C:\\tmp\\dir[1]\\file]name\u00e4.tsv"]}
            self._send(200, json.dumps(payload, ensure_ascii=use_ascii))
            return
        if p.path == "/__quit":
            self._send(200, "bye")
            threading.Timer(0.05, os._exit, [0]).start()
            return
        self._send(404, "not found")

    def _send(self, code, body):
        data = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        return

class IPv6Server(ThreadingHTTPServer):
    address_family = socket.AF_INET6

threading.Timer(45.0, os._exit, [0]).start()
s4 = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
s6 = IPv6Server(("::1", 0), Handler)
t4 = threading.Thread(target=s4.serve_forever, daemon=True)
t6 = threading.Thread(target=s6.serve_forever, daemon=True)
t4.start()
t6.start()
tmp_path = ready_path + ".tmp"
with open(tmp_path, "w", encoding="utf-8") as fh:
    fh.write(f"{os.getpid()}\n{s4.server_port}\n{s6.server_port}\n")
os.replace(tmp_path, ready_path)
t4.join()
)'

    FileAppend(serverCode, G_Phase4ServerPy, "UTF-8-RAW")
    shell := ComObject("WScript.Shell")
    shell.Run('python "' G_Phase4ServerPy '" "' G_Phase4ReadyFile '"', 0, false)

    deadline := DllCall("GetTickCount64", "UInt64") + 10000
    while (DllCall("GetTickCount64", "UInt64") < deadline) {
        if FileExist(G_Phase4ReadyFile) {
            rawReady := Trim(FileRead(G_Phase4ReadyFile, "UTF-8"), " `t`r`n")
            lines := StrSplit(rawReady, "`n", "`r")
            if (lines.Length >= 3) {
                G_Phase4ServerPid := Integer(lines[1])
                G_Phase4V4Port := Integer(lines[2])
                G_Phase4V6Port := Integer(lines[3])
                return true
            }
        }
        DllCall("Sleep", "UInt", 10)
    }
    return false
}

serverStarted := StartPhase4DualStackServer()
Check(serverStarted && G_Phase4V4Port > 0 && G_Phase4V6Port > 0, "Dual-stack local test HTTP server started")
if (!serverStarted) {
    FileAppend("SUMMARY: passed=" passed " failed=" failed "`n", outFile)
    ExitApp(1)
}

ahkSrc := FileRead(A_ScriptDir "\..\kardenwort-window.ahk", "UTF-8")
jsonParserSrc := FileRead(A_ScriptDir "\..\..\Lib\JsonParser.ahk", "UTF-8")

; 7. LoadServerConfig preserving G_DeliveryMode/G_WebTabMode and stripping inline ; comments
tmpCfgDir := RegisterPhase4TempDir(A_Temp "\karden_p4_cfg_" A_TickCount "_" DllCall("GetCurrentProcessId"))
cfgText := "
(LTrim
[server]
enabled = true ; inline enabled comment
host = ::1 ; ipv6 loopback comment
port = 18336 ; port comment
controller_port = 18335 ; controller port comment
api_key = tok123 ; api key comment
[sentences_mode]
delivery_mode = multi_window ; delivery comment
web_tab_mode = container ; overridden by delivery_mode
)"
FileAppend(cfgText, tmpCfgDir "\config.ini", "UTF-8-RAW")
savedDeskScriptPath := G_DeskScriptPath
G_DeskScriptPath := tmpCfgDir "\kardenwort_desk.py"
G_DeliveryMode := "container"
G_WebTabMode := "container"
G_ServerEnabled := false
G_ServerHost := "127.0.0.1"
G_ServerPort := 1
G_ControllerPort := 1
G_ServerApiKey := ""
LoadServerConfig()
Check(G_DeliveryMode == "multi_window", "LoadServerConfig preserves global G_DeliveryMode")
Check(G_WebTabMode == "tabs", "LoadServerConfig preserves global G_WebTabMode")
Check(G_ServerEnabled == true, "LoadServerConfig strips inline comment from enabled")
Check(G_ServerHost == "::1", "LoadServerConfig strips inline comment from host")
Check(G_ServerApiKey == "tok123", "LoadServerConfig strips inline comment from api_key")
epCfgOk := false
epCfgPort := 0
epCfgBase := ""
try {
    epCfg := ResolveControllerEndpoint()
    epCfgPort := epCfg.port
    epCfgBase := epCfg.baseUrl
    epCfgOk := true
} catch {
    epCfgOk := false
}
Check(epCfgOk && epCfgPort == 18335 && epCfgBase == "http://[::1]:18335", "LoadServerConfig strips inline comments from ports so ResolveControllerEndpoint succeeds")

tmpCfgDir2 := RegisterPhase4TempDir(A_Temp "\karden_p4_cfg2_" A_TickCount "_" DllCall("GetCurrentProcessId"))
cfgText2 := "
(LTrim
[server]
enabled = true ; enabled
[sentences_mode]
web_tab_mode = tabs ; legacy tabs comment
)"
FileAppend(cfgText2, tmpCfgDir2 "\config.ini", "UTF-8-RAW")
G_DeskScriptPath := tmpCfgDir2 "\kardenwort_desk.py"
G_DeliveryMode := "container"
G_WebTabMode := "container"
LoadServerConfig()
Check(G_DeliveryMode == "multi_window" && G_WebTabMode == "tabs", "LoadServerConfig derives multi_window/tabs from web_tab_mode with inline comment")
G_DeskScriptPath := savedDeskScriptPath
G_ServerHost := "127.0.0.1"
G_ServerPort := 18335
G_ControllerPort := 18335
G_ServerApiKey := "super-secret-token"
G_ServerEnabled := true

; 8. CompleteStartupInitialization recovering to G_Initialized == true after a throwing buffered item
savedStartup := G_Startup
savedCurrentLang := G_CurrentLang
savedInitialized := G_Initialized
savedBufferedArgs := G_BufferedArgs
savedPendingBrowser := G_PendingBrowserLaunches

G_Startup := { phase: "ready" }
G_CurrentLang := "de"
G_Initialized := false
G_PendingBrowserLaunches := []
G_BufferedArgs := [0, ["--noop-after-throw"]]
initArgsThrew := false
try CompleteStartupInitialization()
catch {
    initArgsThrew := true
}
Check(!initArgsThrew && G_Initialized == true && G_BufferedArgs.Length == 0, "CompleteStartupInitialization recovers to G_Initialized=true after throwing buffered args item")

G_Startup := { phase: "ready" }
G_CurrentLang := "de"
G_Initialized := false
G_BufferedArgs := []
G_PendingBrowserLaunches := [{ gen: G_StartupGen }]
initBrowserThrew := false
try CompleteStartupInitialization()
catch {
    initBrowserThrew := true
}
Check(!initBrowserThrew && G_Initialized == true && G_PendingBrowserLaunches.Length == 0, "CompleteStartupInitialization recovers to G_Initialized=true after throwing pending browser item")

G_Startup := savedStartup
G_CurrentLang := savedCurrentLang
G_Initialized := savedInitialized
G_BufferedArgs := savedBufferedArgs
G_PendingBrowserLaunches := savedPendingBrowser

; 9. IPv6 ::1 URL formatting in CheckServerHealth and ShutdownServerHttp
Check(CheckServerHealth("::1", G_Phase4V6Port), "CheckServerHealth brackets IPv6 ::1 host")
Check(ShutdownServerHttp("::1", G_Phase4V6Port, "super-secret-token"), "ShutdownServerHttp brackets IPv6 ::1 host")

; 10. RestartServerProcess disabled redraw, synchronous timer cancel, owned-PID check, and post-probe G_StartupGen fencing
; 10a. Disabled redraw
tmpDisabledDir := RegisterPhase4TempDir(A_Temp "\karden_p4_dis_" A_TickCount "_" DllCall("GetCurrentProcessId"))
FileAppend("[server]`nenabled = false`n", tmpDisabledDir "\config.ini", "UTF-8-RAW")
G_ServerEnabled := true
G_ServerStatus := "Running"
G_CurrentLang := "de"
UpdateTrayMenu()
G_DeskScriptPath := tmpDisabledDir "\kardenwort_desk.py"
RestartServerProcess()
Check(G_ServerStatus == "Disabled" && GetTrayMenuText(1) == "HTTP Server: Disabled", "RestartServerProcess redraws tray menu immediately when server is disabled")

; 10b. Synchronous timer cancel and owned-PID endpoint release verification
tmpRestartDir := RegisterPhase4TempDir(A_Temp "\karden_p4_rst_" A_TickCount "_" DllCall("GetCurrentProcessId"))
FileAppend("[server]`nenabled = true`nhost = 127.0.0.1`nport = " G_Phase4V4Port "`ncontroller_port = " G_Phase4V4Port "`napi_key = tok123`n", tmpRestartDir "\config.ini", "UTF-8-RAW")
HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_health?ok=0")
G_DeskScriptPath := tmpRestartDir "\kardenwort_desk.py"
G_ServerEnabled := true
G_ServerPID := DllCall("GetCurrentProcessId")
G_Startup := 0
RestartServerProcess()
hasRestartTimer := IsSet(G_RestartTimer) && IsObject(G_RestartTimer)
Check(hasRestartTimer, "RestartServerProcess stores active cancellable timer handle in G_RestartTimer")
if (hasRestartTimer) {
    G_RestartTimer.Call()
    Check(G_ServerStatus == "Restarting..." && (!IsObject(G_Startup) || G_Startup.phase != "waiting"), "Restart poller does not spawn replacement while owned PID is still alive")
} else {
    Check(false, "Restart poller does not spawn replacement while owned PID is still alive")
}
StopStartupReadiness()
Check(IsSet(G_RestartTimer) && !IsObject(G_RestartTimer), "StopStartupReadiness synchronously cancels G_RestartTimer")
G_ServerPID := 0

; 10c. Post-probe G_StartupGen fencing and elimination of self-referencing PollPortRelease closure
Check(!InStr(ahkSrc, "PollPortRelease()"), "RestartServerProcess eliminates self-referencing PollPortRelease local closure")
Check(RegExMatch(ahkSrc, "CheckServerHealth\([^\r\n]*\)[\s\S]{0,300}restartGen\s*!=\s*G_StartupGen[\s\S]{0,300}StartServerProcess\(\)"), "Restart poller re-checks restartGen != G_StartupGen after CheckServerHealth before StartServerProcess")
G_Startup := 0
RestartServerProcess()
staleCb := (IsSet(G_RestartTimer) && IsObject(G_RestartTimer)) ? G_RestartTimer : 0
G_StartupGen += 1
if (IsObject(staleCb)) {
    staleCb.Call()
    Check((!IsObject(G_Startup) || G_Startup.phase != "waiting") && !IsObject(G_RestartTimer), "Stale restart timer cancels without calling StartServerProcess after G_StartupGen advances")
} else {
    Check(false, "Stale restart timer cancels without calling StartServerProcess after G_StartupGen advances")
}
StopStartupReadiness()
HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_health?ok=1")
G_DeskScriptPath := savedDeskScriptPath

; 11. SendControllerRequest surfacing 403 diagnostics and transport errors without leaking secrets
G_ServerHost := "127.0.0.1"
G_ServerPort := G_Phase4V4Port
G_ControllerPort := G_Phase4V4Port
G_ServerApiKey := "super-secret-token"
resp403 := ""
ok403 := SendControllerRequest("/api/v1/test-403", "{}", &resp403, 2, "POST")
Check(!ok403 && IsSet(G_LastControllerError) && InStr(G_LastControllerError, "403") && InStr(G_LastControllerError, "TOKEN_NOT_CONFIGURED"), "SendControllerRequest surfaces HTTP 403 TOKEN_NOT_CONFIGURED diagnostic")
Check(IsSet(G_LastControllerError) && !InStr(G_LastControllerError, "super-secret-token"), "SendControllerRequest diagnostic does not leak API key")
G_ControllerPort := 1
G_ServerPort := 1
respUnreach := ""
okUnreach := SendControllerRequest("/api/v1/health", "", &respUnreach, 1, "GET")
Check(!okUnreach && IsSet(G_LastControllerError) && G_LastControllerError != "" && !InStr(G_LastControllerError, "403"), "SendControllerRequest records transport error distinct from HTTP 403")
G_ServerPort := G_Phase4V4Port
G_ControllerPort := G_Phase4V4Port

; 12. OnAhkCall("play") literal -- separator
G_CapturedRuns := []
OnAhkCall({}, "play", "C:\py\python.exe`nC:\tts\anki-tts-cli.py`nde`n--clipboard")
Check(G_CapturedRuns.Length == 1 && InStr(G_CapturedRuns[1].target, ' -- "--clipboard" "de"'), "OnAhkCall play passes literal -- before spoken text")

; 13. LoadCommittedPreferences checking status == "success" and single O(N) JsonParser
statusValidInit := '{"status":"success","data":{"state_authority":"sqlite","preferences":{"values":{"default_language":"de","theme":"light","default_zoom":125,"auto_inject_updates":true,"auto_save_on_edit":false,"auto_save_on_close":true}}}}'
Check(LoadCommittedPreferences(statusValidInit), "LoadCommittedPreferences accepts status=success envelope")
statusErr := '{"status":"error","data":{"state_authority":"sqlite","preferences":{"values":{"default_language":"fr","theme":"dark","default_zoom":150,"auto_inject_updates":false,"auto_save_on_edit":true,"auto_save_on_close":false}}}}'
Check(!LoadCommittedPreferences(statusErr), "LoadCommittedPreferences rejects non-success top-level status")
Check(G_CurrentLang == "de" && G_DefaultZoom == 125, "Rejected non-success status preserves previous committed globals")
statusOk := '{"status":"success","data":{"state_authority":"sqlite","preferences":{"values":{"default_language":"fr","theme":"dark","default_zoom":110,"auto_inject_updates":true,"auto_save_on_edit":false,"auto_save_on_close":true}}}}'
Check(LoadCommittedPreferences(statusOk) && G_CurrentLang == "fr" && G_DefaultZoom == 110, "LoadCommittedPreferences commits valid status=success snapshot")
Check(!InStr(ahkSrc, "ParseVal(depth)"), "Duplicate CommittedPrimitive JSON parser removed from kardenwort-window.ahk")
Check(!InStr(jsonParserSrc, "SubStr(state.text, state.pos)") && InStr(jsonParserSrc, '"A)-?'), "JsonParser _JsonParseNumber uses anchored PCRE A) without O(N^2) SubStr slice")

; 14. DeskStartup.Fail guarded Project()
class ThrowingProjectStartup extends DeskStartup {
    Project(message) {
        throw Error("Simulated tray projection failure")
    }
}
dsFail := ThrowingProjectStartup("127.0.0.1", 18335, "tok", 5000, 100)
dsFail.phase := "waiting"
failThrew := false
try dsFail.Fail("Preferences unavailable (HTTP 500)")
catch {
    failThrew := true
}
Check(!failThrew && dsFail.phase == "failed", "DeskStartup.Fail guards throwing Project() callback")

; 15 & 16. FetchHtmlViaHttp decoding children with ] and \uXXXX via JsonParse, and G_SplitGapLimit preserving "0"
G_ServerHost := "127.0.0.1"
G_ServerPort := G_Phase4V4Port
G_ControllerPort := G_Phase4V4Port
G_Theme := "dark"
G_DefaultZoom := 100
G_SplitGapLimit := "0"
outB64 := "", errJSON := "", outChildren := []
rcRender := FetchHtmlViaHttp("de", "20261209000001", "multi", "Haus", "", 1, false, &outB64, &errJSON, &outChildren)
Check(rcRender == 0 && outB64 == "PGgxPiJjaGlsZHJlbiI6WyJmYWtlIl08L2gxPg==", "FetchHtmlViaHttp decodes html_b64 cleanly")
expectedChildPath := "C:\tmp\dir[1]\file]name" Chr(0xE4) ".tsv"
Check(outChildren.Length == 2 && outChildren[1] == "--restore" && outChildren[2] == expectedChildPath, "FetchHtmlViaHttp decodes children with ] and \uXXXX escapes via JsonParse")

lastRenderResp := HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__last_render")
lastRenderObj := JsonParse(lastRenderResp.text)
Check(lastRenderObj.Has("split_gap_limit") && lastRenderObj["split_gap_limit"] == 0, "FetchHtmlViaHttp preserves G_SplitGapLimit string 0 as 0")

HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_render_mode?mode=html_decoy")
outB64Decoy := "", errJSONDecoy := "", outChildrenDecoy := []
rcDecoy := FetchHtmlViaHttp("de", "20261209000002", "multi", "Haus", "", 1, false, &outB64Decoy, &errJSONDecoy, &outChildrenDecoy)
Check(rcDecoy == 0 && outChildrenDecoy.Length == 2 && outChildrenDecoy[1] == "--restore" && outChildrenDecoy[2] == "real.tsv", "FetchHtmlViaHttp ignores literal children text inside html field")
HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_render_mode?mode=default")
G_SplitGapLimit := "60"

; 17. OpenServerLogsDir resolving relative/configured results_dir and generated_results_dir
tmpLogsRoot := RegisterPhase4TempDir(A_Temp "\karden_p4_logs_" A_TickCount "_" DllCall("GetCurrentProcessId"))
tmpLogsDesk := tmpLogsRoot "\desk"
tmpLogsCustom := tmpLogsDesk "\custom_results"
tmpLogsExt := tmpLogsRoot "\ext_logs"
DirCreate(tmpLogsDesk)
DirCreate(tmpLogsCustom)
DirCreate(tmpLogsExt)
G_DeskScriptPath := tmpLogsDesk "\kardenwort_desk.py"

try FileDelete(tmpLogsDesk "\config.ini")
FileAppend("[settings]`nresults_dir = ../ext_logs `; relative parent dir`n", tmpLogsDesk "\config.ini", "UTF-8-RAW")
G_CapturedRuns := []
OpenServerLogsDir()
Check(G_CapturedRuns.Length == 1 && G_CapturedRuns[1].target == ('explorer.exe "' tmpLogsExt '"'), "OpenServerLogsDir resolves relative [settings] results_dir")

try FileDelete(tmpLogsDesk "\config.ini")
FileAppend("[project_structure]`ngenerated_results_dir = ./custom_results `; project structure dir`n", tmpLogsDesk "\config.ini", "UTF-8-RAW")
G_CapturedRuns := []
OpenServerLogsDir()
Check(G_CapturedRuns.Length == 1 && G_CapturedRuns[1].target == ('explorer.exe "' tmpLogsCustom '"'), "OpenServerLogsDir resolves relative [project_structure] generated_results_dir")

try FileDelete(tmpLogsDesk "\config.ini")
FileAppend("[server]`ngenerated_results_dir = " tmpLogsExt " `; absolute dir`n", tmpLogsDesk "\config.ini", "UTF-8-RAW")
G_CapturedRuns := []
OpenServerLogsDir()
Check(G_CapturedRuns.Length == 1 && G_CapturedRuns[1].target == ('explorer.exe "' tmpLogsExt '"'), "OpenServerLogsDir resolves absolute [server] generated_results_dir")
G_DeskScriptPath := savedDeskScriptPath

; 18. ExtractParentDir bare filename and empty input
Check(ExtractParentDir("kardenwort_desk.py") == "", "ExtractParentDir returns empty string for bare filename")
Check(ExtractParentDir("") == "", "ExtractParentDir returns empty string for empty input")

; 19. SetLanguage(detectedLang) return value checked in _LaunchKardenwortWindowInternal
Check(!RegExMatch(ahkSrc, "m)^\s*SetLanguage\(detectedLang\)\s*$") && RegExMatch(ahkSrc, "if\s*\(?[^;\r\n]*SetLanguage\(detectedLang\)"), "_LaunchKardenwortWindowInternal checks SetLanguage(detectedLang) return value")

; 20. FsmDispatch releasing G_FsmDispatching on throw
G_AutoSave := 0
G_FsmDispatching := false
badGui := { FsmState: FSM_IDLE, FsmMemory: Map("IsDirty", false, "AutoSavePending", false) }
fsmThrew := false
try FsmDispatch(badGui, EV_DIRTY)
catch {
    fsmThrew := true
}
Check(fsmThrew && !G_FsmDispatching, "FsmDispatch releases G_FsmDispatching guard on throw")
goodGui := MakeMockGui()
goodGui.FsmState := FSM_IDLE
goodGui.FsmMemory["IsDirty"] := false
goodGui.FsmMemory["AutoSavePending"] := false
FsmDispatch(goodGui, EV_DIRTY)
Check(goodGui.FsmMemory["IsDirty"] == true, "FsmDispatch continues dispatching normally after prior exception")
G_FsmDispatching := false

; 21. OpenAdminPanel token-free URL (IPv4 and IPv6)
G_ServerHost := "127.0.0.1"
G_ControllerPort := 18335
G_ServerApiKey := "secret123"
G_CapturedRuns := []
OpenAdminPanel()
Check(G_CapturedRuns.Length == 1 && G_CapturedRuns[1].target == "http://127.0.0.1:18335/admin" && !InStr(G_CapturedRuns[1].target, "token=") && !InStr(G_CapturedRuns[1].target, "secret123"), "OpenAdminPanel opens token-free IPv4 URL")
G_ServerHost := "::1"
G_CapturedRuns := []
OpenAdminPanel()
Check(G_CapturedRuns.Length == 1 && G_CapturedRuns[1].target == "http://[::1]:18335/admin" && !InStr(G_CapturedRuns[1].target, "token=") && !InStr(G_CapturedRuns[1].target, "secret123"), "OpenAdminPanel opens token-free bracketed IPv6 URL")
G_ServerHost := "127.0.0.1"

; ===================================================================================
; Post-Stabilization Regression Tests (20261209200803)
; ===================================================================================

; 22. Generation-scoped restart timer cancellation
liveRestartCb := () => 0
G_StartupGen := 2
G_RestartTimerGen := 2
G_RestartTimer := liveRestartCb
SetTimer(liveRestartCb, 60000)
CancelPendingRestart(1)
Check(IsObject(G_RestartTimer) && G_RestartTimer == liveRestartCb && G_RestartTimerGen == 2, "CancelPendingRestart(1) does not cancel live timer owned by generation 2")
PollRestartPortRelease(1, "http://127.0.0.1:" G_Phase4V4Port, DllCall("GetTickCount64", "UInt64") + 5000, 0)
Check(IsObject(G_RestartTimer) && G_RestartTimer == liveRestartCb && G_RestartTimerGen == 2, "Stale PollRestartPortRelease(1) leaves generation 2 timer intact")
CancelPendingRestart(2)
Check(!IsObject(G_RestartTimer) && G_RestartTimer == 0 && G_RestartTimerGen == 0, "CancelPendingRestart(2) cancels matching generation 2 timer")
G_RestartTimerGen := 3
G_RestartTimer := liveRestartCb
SetTimer(liveRestartCb, 60000)
CancelPendingRestart()
Check(!IsObject(G_RestartTimer) && G_RestartTimer == 0 && G_RestartTimerGen == 0, "Unconditional CancelPendingRestart() cancels active timer regardless of generation")

; 23. Comment-safe _ParseOptionalSplitGapLimit and FetchHtmlViaHttp handling
gapCommentThrew := false
gapCommentVal := "unset"
try gapCommentVal := _ParseOptionalSplitGapLimit("; default")
catch {
    gapCommentThrew := true
}
Check(!gapCommentThrew && gapCommentVal == "", "_ParseOptionalSplitGapLimit returns empty string for comment-only value without throwing")
Check(_ParseOptionalSplitGapLimit("   `; comment only") == "", "_ParseOptionalSplitGapLimit returns empty string for whitespace + comment")
Check(_ParseOptionalSplitGapLimit("") == "", "_ParseOptionalSplitGapLimit returns empty string for empty input")
Check(_ParseOptionalSplitGapLimit("not-a-number") == "", "_ParseOptionalSplitGapLimit returns empty string for non-numeric input")
gapZeroVal := _ParseOptionalSplitGapLimit("0")
Check(gapZeroVal == 0 && Type(gapZeroVal) == "Integer", "_ParseOptionalSplitGapLimit preserves string 0 as integer 0")
gapInlineVal := _ParseOptionalSplitGapLimit("45 `; inline comment")
Check(gapInlineVal == 45 && Type(gapInlineVal) == "Integer", "_ParseOptionalSplitGapLimit strips inline comment from integer value")

G_ServerHost := "127.0.0.1"
G_ServerPort := G_Phase4V4Port
G_ControllerPort := G_Phase4V4Port
G_SplitGapLimit := "; default"
outB64Comment := "", errJSONComment := "", outChildrenComment := []
commentFetchThrew := false
rcComment := -999
try rcComment := FetchHtmlViaHttp("de", "20261209000003", "multi", "Haus", "", 1, false, &outB64Comment, &errJSONComment, &outChildrenComment)
catch {
    commentFetchThrew := true
}
Check(!commentFetchThrew && rcComment == 0, "FetchHtmlViaHttp handles comment-only G_SplitGapLimit without throwing ValueError")
lastRenderCommentResp := HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__last_render")
lastRenderCommentObj := JsonParse(lastRenderCommentResp.text)
Check(!lastRenderCommentObj.Has("split_gap_limit"), "FetchHtmlViaHttp omits split_gap_limit when G_SplitGapLimit is comment-only")
G_SplitGapLimit := "60"

; 24. SendControllerRequest caller error surfacing (LoadCommittedPreferences, SetLanguage, OnAhkCall persist_selection)
G_ServerHost := "127.0.0.1"
G_ServerPort := G_Phase4V4Port
G_ControllerPort := G_Phase4V4Port
G_ServerApiKey := "super-secret-token"
HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_force_403?on=1")

G_ServerStatus := "Running"
okLoad403 := LoadCommittedPreferences()
Check(!okLoad403 && InStr(G_ServerStatus, "Preferences unavailable") && InStr(G_ServerStatus, "403") && InStr(G_ServerStatus, "TOKEN_NOT_CONFIGURED"), "LoadCommittedPreferences surfaces sanitized HTTP 403 diagnostic in G_ServerStatus")
Check(!InStr(G_ServerStatus, "super-secret-token"), "LoadCommittedPreferences diagnostic does not leak API key")

G_ServerStatus := "Running"
okLang403 := SetLanguage("de")
Check(!okLang403 && InStr(G_ServerStatus, "Language not saved") && InStr(G_ServerStatus, "403") && InStr(G_ServerStatus, "TOKEN_NOT_CONFIGURED"), "SetLanguage surfaces sanitized HTTP 403 diagnostic in G_ServerStatus")
trayLangStatus := GetTrayMenuText(1)
Check(InStr(trayLangStatus, "403") && InStr(trayLangStatus, "TOKEN_NOT_CONFIGURED") && !InStr(trayLangStatus, "super-secret-token"), "SetLanguage updates tray menu with sanitized diagnostic without leaking API key")

persistResp403 := OnAhkCall({}, "persist_selection", '{"session_zid":"20261209000001","deltas":[]}')
persistObj403 := JsonParse(persistResp403)
Check(JsonIsBool(persistObj403["ok"]) && persistObj403["ok"].value == false && InStr(persistObj403["error"], "changes retained") && InStr(persistObj403["error"], "403") && InStr(persistObj403["error"], "TOKEN_NOT_CONFIGURED"), "OnAhkCall persist_selection surfaces sanitized HTTP 403 diagnostic in structured JSON error")
Check(!InStr(persistObj403["error"], "super-secret-token"), "OnAhkCall persist_selection diagnostic does not leak API key")

HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_force_403?on=0")

G_ControllerPort := 1
G_ServerPort := 1
persistRespUnreach := OnAhkCall({}, "persist_selection", "{}")
persistObjUnreach := JsonParse(persistRespUnreach)
Check(JsonIsBool(persistObjUnreach["ok"]) && persistObjUnreach["ok"].value == false && InStr(persistObjUnreach["error"], "changes retained") && InStr(persistObjUnreach["error"], "Transport error:") && !InStr(persistObjUnreach["error"], "super-secret-token"), "OnAhkCall persist_selection surfaces sanitized transport error in valid JSON")
G_ServerPort := G_Phase4V4Port
G_ControllerPort := G_Phase4V4Port

; 25. Deprecation-free AHK config and template with 1:1 section/key parity
ExtractIniKeySignature(iniText) {
    sig := ""
    for rawLine in StrSplit(iniText, "`n", "`r") {
        line := Trim(rawLine)
        if (line == "" || SubStr(line, 1, 1) == ";")
            continue
        if (SubStr(line, 1, 1) == "[" && SubStr(line, -1) == "]") {
            sig .= line "`n"
        } else if (eqPos := InStr(line, "=")) {
            sig .= Trim(SubStr(line, 1, eqPos - 1)) "`n"
        }
    }
    return sig
}
liveCfgText := FileRead(A_ScriptDir "\..\config.ini", "UTF-8")
tmplCfgText := FileRead(A_ScriptDir "\..\config.ini.template", "UTF-8")
Check(!RegExMatch(liveCfgText, "i)deprecat") && !RegExMatch(liveCfgText, "i)frozen\s*/\s*maintenance-only"), "kardenwort-window/config.ini contains zero deprecation or frozen markers")
Check(!RegExMatch(tmplCfgText, "i)deprecat") && !RegExMatch(tmplCfgText, "i)frozen\s*/\s*maintenance-only"), "kardenwort-window/config.ini.template contains zero deprecation or frozen markers")
Check(ExtractIniKeySignature(liveCfgText) == ExtractIniKeySignature(tmplCfgText) && ExtractIniKeySignature(liveCfgText) != "", "kardenwort-window/config.ini and config.ini.template maintain 1:1 section/key parity")

; ===================================================================================
; Render JSON Limit, Chunked PCRE String Parsing, and Response Mode Tests (20261210091515)
; ===================================================================================

; 26. JsonParser.ahk chunked PCRE string scanning, strict control-char rejection, and 1 MiB default limit
_RepeatStr(chunk, count) {
    out := ""
    cur := chunk
    n := count
    while (n > 0) {
        if (n & 1)
            out .= cur
        n >>= 1
        if (n > 0)
            cur .= cur
    }
    return out
}

CheckThrows(() => JsonParse('{"s":"line1`nline2"}'), "JsonParse rejects unescaped LF inside string")
CheckThrows(() => JsonParse('{"s":"line1`rline2"}'), "JsonParse rejects unescaped CR inside string")
CheckThrows(() => JsonParse('{"s":"col1`tcol2"}'), "JsonParse rejects unescaped TAB inside string")
CheckThrows(() => JsonParse('{"s":"a' Chr(1) 'b"}'), "JsonParse rejects unescaped 0x01 control char inside string")
CheckThrows(() => JsonParse('{"s":"a' Chr(0x1F) 'b"}'), "JsonParse rejects unescaped 0x1F control char inside string")

mixedStrJson := '{"empty":"","mix":"Gr' Chr(0xFC) Chr(0xDF) 'e \"quoted\" \\\\ \n ' Chr(0x041F) Chr(0x0440) Chr(0x0438) Chr(0x0432) Chr(0x0435) Chr(0x0442) ' \u00E4\uD83D\uDE00"}'
mixedObj := JsonParse(mixedStrJson)
Check(mixedObj["empty"] == "", "JsonParse handles empty string cleanly with chunked scanner")
Check(InStr(mixedObj["mix"], 'Gr' Chr(0xFC) Chr(0xDF) 'e "quoted" \\') && InStr(mixedObj["mix"], "`n") && InStr(mixedObj["mix"], Chr(0x041F) Chr(0x0440) Chr(0x0438) Chr(0x0432) Chr(0x0435) Chr(0x0442)) && InStr(mixedObj["mix"], Chr(0xE4)), "JsonParse preserves mixed unescaped Unicode, escapes, and surrogates")

over1MibJson := '{"blob":"' _RepeatStr("A", 1048580) '"}'
over1MibMsg := ""
try {
    JsonParse(over1MibJson)
} catch as err1M {
    over1MibMsg := err1M.Message
}
Check(InStr(over1MibMsg, "JSON input exceeds byte limit"), "JsonParse default 1 MiB limit still rejects >1 MiB payloads when maxBytes is omitted")

large3MibPayload := _RepeatStr("QUFB", 786432) ; 3,145,728 chars (3 MiB)
large3MibJson := '{"status":"success","data":{"html_b64":"' large3MibPayload '"}}'
t0 := DllCall("GetTickCount64", "UInt64")
largeParsed := JsonParse(large3MibJson, 67108864)
elapsed3Mib := DllCall("GetTickCount64", "UInt64") - t0
Check(largeParsed["data"]["html_b64"] == large3MibPayload && elapsed3Mib < 3000, "JsonParse decodes 3 MiB JSON string with explicit 64 MiB bound rapidly (" elapsed3Mib "ms)")
Check(InStr(jsonParserSrc, 'InStr(text, `'"`', true,') && !InStr(jsonParserSrc, "state.text") && !InStr(jsonParserSrc, "SubStr(state.text, state.pos)"), "JsonParser uses zero-copy ByRef text and native UTF-16 InStr scanning without O(N^2) copies")
escEdgeObj := JsonParse('{"bs":"a\\","qt":"a\"b"}')
Check(escEdgeObj["bs"] == "a\" && escEdgeObj["qt"] == 'a"b', "JsonParse handles trailing escaped backslash and embedded escaped quote cleanly")
CheckThrows(() => JsonParse('{"unterm":"a\"'), "JsonParse rejects unterminated string ending in escaped quote")

; 27. FetchHtmlViaHttp decoding >3.5 MiB /api/v1/render response and defaulting to response_mode=html_b64
G_ServerHost := "127.0.0.1"
G_ServerPort := G_Phase4V4Port
G_ControllerPort := G_Phase4V4Port
G_Theme := "dark"
G_DefaultZoom := 100
G_SplitGapLimit := "60"
HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_render_mode?mode=large_full")
outB64Large := "", errJSONLarge := "", outChildrenLarge := []
tRender0 := DllCall("GetTickCount64", "UInt64")
rcLarge := FetchHtmlViaHttp("en", "20261210000001", "multi", "Hello world.", "", 1, false, &outB64Large, &errJSONLarge, &outChildrenLarge)
elapsedLarge := DllCall("GetTickCount64", "UInt64") - tRender0
Check(rcLarge == 0 && StrLen(outB64Large) == 2097152 && elapsedLarge < 5000, "FetchHtmlViaHttp decodes >3.5 MiB render JSON cleanly without byte-limit failure (" elapsedLarge "ms)")
Check(outChildrenLarge.Length == 2 && outChildrenLarge[1] == "--restore" && outChildrenLarge[2] == "C:\tmp\large_child.tsv", "FetchHtmlViaHttp preserves children from >3.5 MiB render envelope")
lastLargeReq := JsonParse(HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__last_render").text)
Check(lastLargeReq.Has("response_mode") && lastLargeReq["response_mode"] == "html_b64", "FetchHtmlViaHttp defaults to response_mode=html_b64")

; 28. FetchHtmlViaHttp metadata mode (both updated and legacy full server responses) & _ExecuteBrowserLaunch wiring
HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_render_mode?mode=metadata_only")
outB64Meta := "", errJSONMeta := "", outChildrenMeta := []
rcMeta := FetchHtmlViaHttp("en", "20261210000001", "multi", "Hello world.", "", 1, false, &outB64Meta, &errJSONMeta, &outChildrenMeta, "metadata")
Check(rcMeta == 0 && outB64Meta == "", "FetchHtmlViaHttp metadata mode succeeds with empty outB64")
Check(outChildrenMeta.Length == 4 && outChildrenMeta[1] == "--seq-num" && outChildrenMeta[2] == "2" && outChildrenMeta[3] == "--restore" && outChildrenMeta[4] == "C:\tmp\20261210000002-s1.en.tsv", "FetchHtmlViaHttp metadata mode extracts outChildren accurately")
lastMetaReq := JsonParse(HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__last_render").text)
Check(lastMetaReq.Has("response_mode") && lastMetaReq["response_mode"] == "metadata", "FetchHtmlViaHttp sends response_mode=metadata when requested")

HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_render_mode?mode=large_full")
outB64MetaLegacy := "", errJSONMetaLegacy := "", outChildrenMetaLegacy := []
rcMetaLegacy := FetchHtmlViaHttp("en", "20261210000001", "multi", "Hello world.", "", 1, false, &outB64MetaLegacy, &errJSONMetaLegacy, &outChildrenMetaLegacy, "metadata")
Check(rcMetaLegacy == 0 && outChildrenMetaLegacy.Length == 2 && outChildrenMetaLegacy[2] == "C:\tmp\large_child.tsv", "FetchHtmlViaHttp metadata mode stays compatible with un-restarted controller returning >3.5 MiB full HTML")
HttpSimpleRequest("GET", "http://127.0.0.1:" G_Phase4V4Port "/__set_render_mode?mode=default")

Check(RegExMatch(ahkSrc, "_ExecuteBrowserLaunch\([\s\S]{0,600}FetchHtmlViaHttp\([^\r\n]*,\s*`"metadata`"\s*\)"), "_ExecuteBrowserLaunch calls FetchHtmlViaHttp in metadata response mode")

FileAppend("SUMMARY: passed=" passed " failed=" failed "`n", outFile)
ExitApp(failed > 0 ? 1 : 0)
