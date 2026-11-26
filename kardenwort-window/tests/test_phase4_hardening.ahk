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
global langCodes := []

#Include "..\..\Lib\B64Util.ahk"
#Include "..\kardenwort-window.ahk"

global passed := 0
global failed := 0
outFile := A_ScriptDir "\phase4_test_results.txt"
try FileDelete(outFile)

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

FileAppend("SUMMARY: passed=" passed " failed=" failed "`n", outFile)
ExitApp(failed > 0 ? 1 : 0)
