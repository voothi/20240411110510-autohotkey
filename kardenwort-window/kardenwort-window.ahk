#Requires AutoHotkey v2.0
#SingleInstance Off
#NoTrayIcon
#Include ..\Lib\WatchFolder.ahk
#Include ..\Lib\JsonParser.ahk
#Include ..\Lib\DeskStartup.ahk

if (A_ScriptFullPath = A_LineFile && !IsSet(G_FsmTestMode)) {
    existingHwnd := 0
    ow := A_DetectHiddenWindows
    DetectHiddenWindows True
    for win in WinGetList("ahk_class AutoHotkey") {
        try {
            if InStr(WinGetTitle(win), A_ScriptFullPath) {
                if (win != A_ScriptHwnd) {
                    existingHwnd := win
                    break
                }
            }
        } catch Any {
            continue
        }
    }
    DetectHiddenWindows ow

    if (existingHwnd) {
        if (A_Args.Length > 0) {
            payload := ""
            for arg in A_Args {
                payload .= arg "`n"
            }
            CopyDataStruct := Buffer(3 * A_PtrSize)
            strBuf := Buffer(StrPut(payload, "UTF-16"))
            StrPut(payload, strBuf, "UTF-16")
            NumPut("Ptr", 1, CopyDataStruct, 0)
            NumPut("UInt", strBuf.Size, CopyDataStruct, A_PtrSize)
            NumPut("Ptr", strBuf.Ptr, CopyDataStruct, 2 * A_PtrSize)

            DetectHiddenWindows True
            try {
                SendMessage(0x004A, 0, CopyDataStruct.Ptr, , "ahk_id " existingHwnd, , , , 15000)
            } catch Error as err {
                TrayTip("Kardenwort Warning", "Failed to send arguments to existing instance: " err.Message, 2)
            }
        }
        ExitApp()
    }
}

global G_Initialized := false
global G_BufferedArgs := []

OnMessage(0x004A, Receive_WM_COPYDATA)
OnMessage(0x0112, Disable_Alt_Menu)

Disable_Alt_Menu(wParam, lParam, msg, hwnd) {
    if ((wParam & 0xFFF0) == 0xF100) { ; SC_KEYMENU
        return 0
    }
}

A_IconHidden := 0

#Include ..\Lib\ClipboardUtil.ahk
#Include ..\Lib\B64Util.ahk

; ===================================================================================
; FSM Constants
; ===================================================================================

; States
global FSM_LOADING := "LOADING"
global FSM_IDLE := "IDLE"
global FSM_SAVING := "SAVING"
global FSM_RELOADING := "RELOADING"
global FSM_REPROCESSING := "REPROCESSING"
global FSM_RETEXTING := "RETEXTING"
global FSM_EXPORTING := "EXPORTING"
global FSM_CLOSING := "CLOSING"
global FSM_ERROR := "ERROR"

; Events
global EV_RENDER_DONE := "EV_RENDER_DONE"
global EV_RENDER_FAILED := "EV_RENDER_FAILED"
global EV_DIRTY := "EV_DIRTY"
global EV_CLEAN := "EV_CLEAN"
global EV_SAVE_CLICK := "EV_SAVE_CLICK"
global EV_SAVE_SUCCESS := "EV_SAVE_SUCCESS"
global EV_SAVE_FAILED := "EV_SAVE_FAILED"
global EV_FILE_CHANGED := "EV_FILE_CHANGED"
global EV_UPDATE_CLICK := "EV_UPDATE_CLICK"
global EV_RELOAD_DONE := "EV_RELOAD_DONE"
global EV_RELOAD_FAILED := "EV_RELOAD_FAILED"
global EV_REPROCESS_CLICK := "EV_REPROCESS_CLICK"
global EV_REPROCESS_DONE := "EV_REPROCESS_DONE"
global EV_REPROCESS_FAILED := "EV_REPROCESS_FAILED"
global EV_RETEXT_CLICK := "EV_RETEXT_CLICK"
global EV_RETEXT_DONE := "EV_RETEXT_DONE"
global EV_RETEXT_FAILED := "EV_RETEXT_FAILED"
global EV_EXPORT_CLICK := "EV_EXPORT_CLICK"
global EV_EXPORT_DONE := "EV_EXPORT_DONE"
global EV_EXPORT_FAILED := "EV_EXPORT_FAILED"
global EV_CLOSE := "EV_CLOSE"
global EV_CLOSE_CANCEL := "EV_CLOSE_CANCEL"

global G_AutoInjectGracePeriodSec := 6
global G_AutoInjectMaxFileAgeDiffSec := 10
global G_FsmDispatching := false
global G_FsmTestMode
if !IsSet(G_FsmTestMode) {
    G_FsmTestMode := false
}

; ===================================================================================
; FSM Engine
; ===================================================================================

FsmInit(guiObj) {
    guiObj.FsmState := FSM_LOADING
    guiObj.FsmMemory := Map(
        "LastMTime", "",
        "PendingUpdate", false,
        "AutoInjectRetries", 0,
        "IsProgressive", false,
        "IsLazy", false,
        "IsDirty", false,
        "AutoSavePending", false,
        "PendingExport", false,
        "PendingReprocess", false,
        "PendingRetext", false,
        "PendingClose", false
    )
}

FsmDispatch(guiObj, event, payload := "") {
    global G_FSM_TRANSITIONS, G_FsmDispatching

    if (G_FsmDispatching) {
        if (!guiObj.HasOwnProp("StatusLog")) {
            guiObj.StatusLog := []
        }
        timeStr := FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss")
        guiObj.StatusLog.InsertAt(1, "[" timeStr "] FSM: dropped re-entrant event " event " in state " guiObj.FsmState " @" guiObj
            .ZID)
        if (guiObj.StatusLog.Length > 15) {
            guiObj.StatusLog.Pop()
        }
        return
    }

    currentState := guiObj.FsmState

    if (!G_FSM_TRANSITIONS.Has(currentState) || !G_FSM_TRANSITIONS[currentState].Has(event)) {
        return ; Silently ignore undefined transitions
    }

    transition := G_FSM_TRANSITIONS[currentState][event]

    ; Guard execution (if exists)
    if (transition.HasOwnProp("guard") && transition.guard != "") {
        guardFn := transition.guard
        if (!%guardFn%(guiObj, payload)) {
            return
        }
    }

    G_FsmDispatching := true
    try {
        ; Apply state mutation (if exists)
        nextState := transition.nextState
        if (transition.HasOwnProp("apply") && transition.apply != "") {
            applyFn := transition.apply
            nextState := %applyFn%(guiObj, payload)
        }

        guiObj.FsmState := nextState
        FsmLog(guiObj, currentState, nextState, event)
    } finally {
        ; Clear the dispatch lock before running IO side effects or propagating exceptions
        ; so that nested dispatches in IO functions are allowed and exceptions never deadlock the FSM.
        G_FsmDispatching := false
    }

    ; IO side-effects (if exists)
    if (transition.HasOwnProp("io") && transition.io != "") {
        ioFn := transition.io
        %ioFn%(guiObj, payload)
    }
}

FsmLog(guiObj, fromState, toState, event) {
    if (!guiObj.HasOwnProp("StatusLog")) {
        guiObj.StatusLog := []
    }
    timeStr := FormatTime(A_Now, "yyyy-MM-dd HH:mm:ss")
    msg := "[" timeStr "] FSM: " fromState " -> " toState " (" event ") @" guiObj.ZID
    guiObj.StatusLog.InsertAt(1, msg)
    if (guiObj.StatusLog.Length > 15) {
        guiObj.StatusLog.Pop()
    }
}

FsmSelfCheck() {
    global G_FSM_TRANSITIONS
    validStates := Map(FSM_LOADING, 1, FSM_IDLE, 1, FSM_SAVING, 1, FSM_RELOADING, 1, FSM_REPROCESSING, 1, FSM_RETEXTING,
        1, FSM_EXPORTING,
        1, FSM_CLOSING, 1, FSM_ERROR, 1)
    validEvents := Map(EV_RENDER_DONE, 1, EV_RENDER_FAILED, 1, EV_DIRTY, 1, EV_CLEAN, 1, EV_SAVE_CLICK, 1,
        EV_SAVE_SUCCESS, 1, EV_SAVE_FAILED, 1, EV_FILE_CHANGED, 1, EV_UPDATE_CLICK, 1, EV_RELOAD_DONE, 1,
        EV_RELOAD_FAILED, 1, EV_REPROCESS_CLICK, 1, EV_REPROCESS_DONE, 1, EV_REPROCESS_FAILED, 1, EV_RETEXT_CLICK, 1,
        EV_RETEXT_DONE, 1, EV_RETEXT_FAILED, 1, EV_EXPORT_CLICK, 1,
        EV_EXPORT_DONE, 1, EV_EXPORT_FAILED, 1, EV_CLOSE, 1, EV_CLOSE_CANCEL, 1)

    for state, events in G_FSM_TRANSITIONS {
        if (!validStates.Has(state)) {
            KardenMsgBox("FSM Self-Check Failed: Invalid state '" state "' in transition table.",
                "Kardenwort FSM Error", 16)
            ExitApp()
        }
        for ev, trans in events {
            if (!validEvents.Has(ev)) {
                KardenMsgBox("FSM Self-Check Failed: Invalid event '" ev "' in transition table.",
                    "Kardenwort FSM Error", 16
                )
                ExitApp()
            }
        }
    }
}

; ===================================================================================
; FSM Actions
; ===================================================================================

ActionRenderDoneGuard(guiObj, payload) {
    return true
}
ActionRenderDoneApply(guiObj, payload) {
    return FSM_IDLE
}
ActionRenderDoneIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }

    htmlContent := B64Decode(payload.outB64)
    tmpHtmlFile := A_Temp "\karden_view_" guiObj.ZID "_" A_TickCount ".html"
    FileAppend(htmlContent, tmpHtmlFile, "UTF-8-RAW")

    try {
        StopNativeSelectionSubscription(guiObj)
        guiObj.wb.Navigate(tmpHtmlFile)
        while guiObj.wb.ReadyState != 4
            Sleep(10)
    } catch {
        try {
            FileDelete(tmpHtmlFile)
        } catch {
        }
        guiObj.wvc.Visible := true
        return
    }
    try {
        FileDelete(tmpHtmlFile)
    } catch {
    }

    isMax := false
    try {
        isMax := (WinGetMinMax(guiObj.Hwnd) == 1)
    } catch {
    }
    try {
        guiObj.wb.document.body.classList.add("kw-ahk-native-host")
        if (isMax) {
            guiObj.wb.document.body.classList.add("maximized")
        } else {
            guiObj.wb.document.body.classList.remove("maximized")
        }
    } catch {
    }

    guiObj.wb.document.parentWindow.ahkCall := OnAhkCall.Bind(guiObj)
    guiObj.wb.document.parentWindow.startSelectionBridge(guiObj.SelectionConsumerID, G_FileWatcherIntervalMs > 0 ? G_FileWatcherIntervalMs : 1000)
    if (G_HoverHighlightMvp == "1") {
        InjectHoverHighlightMvp(guiObj, G_HoverHighlightMvpBookmarks)
    }
    guiObj.wvc.Visible := true
    try {
        childrenDiv := guiObj.wb.document.getElementById("kardenwort-children")
        if (childrenDiv) {
            childrenStr := childrenDiv.innerHTML
            if (childrenStr != "") {
                guiObj.Children := StrSplit(childrenStr, ",")
            }
        }
    } catch {
    }
    try {
        isStubDiv := guiObj.wb.document.getElementById("kardenwort-is-stub")
        if (isStubDiv) {
            guiObj.IsStub := true
            guiObj.GetClientPos(, , &clientWidth, &clientHeight)
            LayoutButtons(guiObj, clientWidth, clientHeight)
        }
    } catch {
    }


    try {
        tsvPath := GetElementText(guiObj.wb.document.getElementById("tsv-path"))
        guiObj.TsvPath := tsvPath

        ; Allow any live .updates files created during load to be processed by WatchFile
        SplitPath(tsvPath, &fileName)
        guiObj.Title := "Kardenwort - " guiObj.Lang " (" guiObj.TextMode ") - " fileName " - " (guiObj.HasProp(
            "CurrentStatusText") ? guiObj.CurrentStatusText : "Ready")

        try {
            guiObj.FsmMemory["IsProgressive"] := GetElementText(guiObj.wb.document.getElementById("display-mode")) ==
            "progressive"
        } catch {
            guiObj.FsmMemory["IsProgressive"] := false
        }
        try {
            guiObj.FsmMemory["RunEnrichment"] := GetElementText(guiObj.wb.document.getElementById("run-enrichment"))
        } catch {
            guiObj.FsmMemory["RunEnrichment"] := "auto"
        }
        try {
            guiObj.FsmMemory["IsLazy"] := GetElementText(guiObj.wb.document.getElementById("auto-inject-updates")) !=
            "true"
        } catch {
            guiObj.FsmMemory["IsLazy"] := false
        }

        if (FileExist(tsvPath)) {
            guiObj.FsmMemory["LastMTime"] := FileGetTime(tsvPath)
        } else {
            guiObj.FsmMemory["LastMTime"] := ""
        }

        if (guiObj.FsmMemory["IsLazy"]) {
            UpdateStatus(guiObj, "Lazy mode active. Select and Re-process.")
        } else {
            UpdateStatus(guiObj, "Analysis loaded successfully")
            if (!guiObj.HasOwnProp("TimerClearStatus")) {
                guiObj.TimerClearStatus := () => (guiObj.CurrentStatusText := "", UpdateButtonState(guiObj))
            }
            SetTimer(guiObj.TimerClearStatus, -2500)
        }

        if (G_FileWatcherIntervalMs > 0) {
            updatesDir := RegExReplace(guiObj.TsvPath, "(?i)\.tsv$", ".updates")
            if (!DirExist(updatesDir)) {
                try {
                    DirCreate(updatesDir)
                } catch {
                }
            }
            guiObj.TimerFn := (folder, changes) => WatchFile(guiObj, folder, changes)
            WatchFolder(updatesDir, guiObj.TimerFn)
            WatchFile(guiObj)
        }
    } catch as e {
        UpdateStatus(guiObj, "Metadata binding failed: " e.Message)
    }
    UpdateButtonState(guiObj)
}

ActionRenderFailedGuard(guiObj, payload) {
    return true
}
ActionRenderFailedApply(guiObj, payload) {
    return FSM_ERROR
}
ActionRenderFailedIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }
    UpdateStatus(guiObj, "Analysis failed")
    KardenMsgBox("Kardenwort Analysis failed:`n" payload, "Kardenwort Error", 16)
    global G_WindowCount, G_ActiveWindows
    G_WindowCount := Max(0, G_WindowCount - 1)
    if (guiObj.HasProp("SessionID") && G_ActiveWindows.Has(guiObj.SessionID)) {
        G_ActiveWindows.Delete(guiObj.SessionID)
    }
    guiObj.Destroy()
}

ActionFileChangedLoadingGuard(guiObj, payload) {
    if (payload == "") {
        return false
    }
    return true
}
ActionFileChangedLoadingApply(guiObj, payload) {
    if (payload != "") {
        guiObj.FsmMemory["LastMTime"] := payload
        guiObj.FsmMemory["AutoInjectRetries"] := 0
    }
    return FSM_LOADING
}
ActionFileChangedLoadingIO(guiObj, payload) {
    ; Suppress reload cycles during mount/loading phase
}

ActionDirtyApply(guiObj, payload) {
    guiObj.FsmMemory["IsDirty"] := true
    guiObj.CurrentStatusText := ""
    if (G_AutoSave) {
        guiObj.FsmMemory["AutoSavePending"] := true
    }
    return FSM_IDLE
}
ActionDirtyIO(guiObj, payload) {
    if (guiObj.FsmMemory["AutoSavePending"]) {
        guiObj.FsmMemory["AutoSavePending"] := false
        FsmDispatch(guiObj, EV_SAVE_CLICK)
    }
    UpdateButtonState(guiObj)
}

ActionCleanApply(guiObj, payload) {
    guiObj.FsmMemory["IsDirty"] := false
    return FSM_IDLE
}
ActionCleanIO(guiObj, payload) {
    UpdateButtonState(guiObj)
}

ActionSaveStartGuard(guiObj, payload) {
    if (G_FsmTestMode) {
        return guiObj.FsmMemory["IsDirty"]
    }
    try {
        return guiObj.wb.document.parentWindow.isDirty()
    } catch {
        return false
    }
}
ActionSaveStartApply(guiObj, payload) {
    return FSM_SAVING
}
ActionSaveStartIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }
    UpdateStatus(guiObj, "Saving...")
    try {
        deltasJSON := guiObj.wb.document.parentWindow.captureSaveSnapshot()
    } catch as e {
        KardenMsgBox("Failed to retrieve deltas from page: " e.Message, "Kardenwort Error", 16)
        FsmDispatch(guiObj, EV_SAVE_FAILED, e.Message)
        return
    }

    if (deltasJSON == "" || deltasJSON == "[]") {
        FsmDispatch(guiObj, EV_SAVE_SUCCESS, { snapshot: deltasJSON })
        return
    }

    tmpTextFile := A_Temp "\karden_deltas_" guiObj.ZID "_" A_TickCount ".json"
    try {
        FileDelete(tmpTextFile)
    } catch {
    }
    try {
        FileAppend(deltasJSON, tmpTextFile, "UTF-8-RAW")
    } catch as e {
        KardenMsgBox("Failed to write deltas to temp file: " e.Message, "Kardenwort Error", 16)
        FsmDispatch(guiObj, EV_SAVE_FAILED, e.Message)
        return
    }

    traceId := guiObj.ZID ":edit-save"

    ; Try REST dispatch to Controller
    savePayload := '{"session_zid": "' guiObj.ZID '", "deltas": ' deltasJSON ', "language": "' guiObj.Lang '"}'
    if (SendControllerRequest("/session/save", savePayload, &resText, 2)) {
        try {
            FileDelete(tmpTextFile)
        } catch {
        }
        FsmDispatch(guiObj, EV_SAVE_SUCCESS, { snapshot: deltasJSON, response: resText })
        return
    }

    cmd := '"' G_DeskPythonPath '" "' G_DeskScriptPath '" edit-save --deltas "' tmpTextFile '" --zid ' guiObj.ZID ' --trace-id ' traceId ' --language ' guiObj
        .Lang ' --tsv "' guiObj.TsvPath '"'
    try {
        exitCode := RunSilent(cmd, &outB64, &errJSON)
    } catch {
        exitCode := 1
        errJSON := "RunSilent failed"
    }

    try {
        FileDelete(tmpTextFile)
    } catch {
    }

    if (exitCode == 0) {
        FsmDispatch(guiObj, EV_SAVE_SUCCESS, { snapshot: deltasJSON, response: B64Decode(outB64) })
    } else {
        FsmDispatch(guiObj, EV_SAVE_FAILED, errJSON)
    }
}

ActionSaveSuccessApply(guiObj, payload) {
    if (!G_FsmTestMode) {
        try {
            guiObj.FsmMemory["IsDirty"] := guiObj.wb.document.parentWindow.acknowledgeSaveSnapshot(payload.snapshot, payload.HasProp("response") ? payload.response : "")
        } catch as err {
            guiObj.FsmMemory["IsDirty"] := true
            UpdateStatus(guiObj, "Save acknowledgment failed; changes retained")
            return FSM_IDLE
        }
        if (guiObj.FsmMemory["IsDirty"]) {
            return FSM_IDLE
        }
    } else {
        guiObj.FsmMemory["IsDirty"] := false
    }
    if (FileExist(guiObj.TsvPath)) {
        try {
            guiObj.FsmMemory["LastMTime"] := FileGetTime(guiObj.TsvPath)
        } catch {
        }
    }

    guiObj.FsmMemory["PendingUpdate"] := true

    if (guiObj.FsmMemory["PendingClose"]) {
        guiObj.FsmMemory["PendingClose"] := false
        return FSM_CLOSING
    } else if (guiObj.FsmMemory["PendingExport"]) {
        guiObj.FsmMemory["PendingExport"] := false
        return FSM_EXPORTING
    } else if (guiObj.FsmMemory["PendingRetext"]) {
        guiObj.FsmMemory["PendingRetext"] := false
        return FSM_RETEXTING
    } else if (guiObj.FsmMemory["PendingReprocess"]) {
        guiObj.FsmMemory["PendingReprocess"] := false
        return FSM_REPROCESSING
    } else if (guiObj.FsmMemory["PendingUpdate"]) {
        guiObj.FsmMemory["PendingUpdate"] := false
        return FSM_RELOADING
    }

    return FSM_IDLE
}
ActionSaveSuccessIO(guiObj, payload) {
    if (!G_FsmTestMode && guiObj.FsmMemory["IsDirty"]) {
        UpdateStatus(guiObj, "Submitted changes saved; newer changes remain pending")
        UpdateButtonState(guiObj)
        if (guiObj.FsmMemory["PendingClose"] || guiObj.FsmMemory["PendingExport"] || guiObj.FsmMemory["PendingRetext"] || guiObj.FsmMemory["PendingReprocess"] || guiObj.FsmMemory["PendingUpdate"]) {
            FsmDispatch(guiObj, EV_SAVE_CLICK)
        }
        return
    }

    if (guiObj.FsmState == FSM_CLOSING) {
        ActionCloseIO(guiObj, "")
    } else if (guiObj.FsmState == FSM_RETEXTING) {
        ActionRetextStartIO(guiObj, "")
    } else if (guiObj.FsmState == FSM_REPROCESSING) {
        ActionReprocessStartIO(guiObj, "")
    } else if (guiObj.FsmState == FSM_RELOADING) {
        ActionUpdateClickIO(guiObj, "")
    } else {
        UpdateStatus(guiObj, "Edits saved successfully")
        UpdateButtonState(guiObj)
    }
}

ActionSaveFailedApply(guiObj, payload) {
    if (!G_FsmTestMode) {
        try guiObj.wb.document.parentWindow.abortSaveSnapshot()
    }

    guiObj.FsmMemory["PendingClose"] := false
    guiObj.FsmMemory["PendingExport"] := false
    guiObj.FsmMemory["PendingRetext"] := false
    guiObj.FsmMemory["PendingReprocess"] := false
    guiObj.FsmMemory["PendingUpdate"] := false
    return FSM_IDLE
}
ActionSaveFailedIO(guiObj, payload) {
    UpdateStatus(guiObj, "Save failed")
    if (payload != "") {
        KardenMsgBox("Save failed:`n" payload, "Kardenwort Error", 16)
    }
    UpdateButtonState(guiObj)
}

ActionFileChangedGuard(guiObj, payload) {
    if (payload == "") {
        return false
    }

    currentMTime := payload
    if (currentMTime == guiObj.FsmMemory.Get("LastMTime", "")) {
        return false
    }

    currentJsMTime := ""
    hasUpdatesDir := false
    updatesDir := ""
    if (guiObj.HasProp("TsvPath") && guiObj.TsvPath != "") {
        updatesDir := RegExReplace(guiObj.TsvPath, "(?i)\.tsv$", ".updates")
        if (DirExist(updatesDir)) {
            hasUpdatesDir := true
        }
    }

    if (!guiObj.FsmMemory.Get("IsLazy", false)) {
        if (hasUpdatesDir) {
            if (!guiObj.HasOwnProp("TimerClearStatus")) {
                guiObj.TimerClearStatus := UpdateButtonState.Bind(guiObj)
            }
            if (guiObj.FsmMemory.Get("IsProgressive", false)) {
                guiObj.FsmMemory["LastMTime"] := currentMTime
                guiObj.FsmMemory["AutoInjectRetries"] := 0
                UpdateStatus(guiObj, "Progressive data injected automatically.")
                SetTimer(guiObj.TimerClearStatus, -2500)
                return false
            } else {
                guiObj.FsmMemory["LastMTime"] := currentMTime
                guiObj.FsmMemory["AutoInjectRetries"] := 0
                UpdateStatus(guiObj, "Data injected automatically.")
                SetTimer(guiObj.TimerClearStatus, -2500)
                return false
            }
        }
    }

    isActiveReprocess := guiObj.FsmMemory.Has("ActiveReprocess") && guiObj.FsmMemory["ActiveReprocess"]
    isActiveRetext := guiObj.FsmMemory.Has("ActiveRetext") && guiObj.FsmMemory["ActiveRetext"]
    isAutoInjecting := guiObj.FsmMemory.Get("IsProgressive", false) || isActiveReprocess || isActiveRetext
    if (isAutoInjecting) {
        ; Reset the grace period counter whenever a genuinely NEW TSV snapshot arrives
        if (currentMTime != guiObj.FsmMemory.Get("GracePeriodMTime", "")) {
            guiObj.FsmMemory["GracePeriodMTime"] := currentMTime
            guiObj.FsmMemory["AutoInjectRetries"] := 0
        }
        guiObj.FsmMemory["AutoInjectRetries"] := guiObj.FsmMemory.Get("AutoInjectRetries", 0) + 1
        maxRetries := Round(G_AutoInjectGracePeriodSec * 1000 / G_FileWatcherIntervalMs)
        if (guiObj.FsmMemory["AutoInjectRetries"] < maxRetries) {
            return false
        }
        guiObj.FsmMemory["AutoInjectRetries"] := 0
        if (guiObj.FsmMemory.Get("IsProgressive", false)) {
            guiObj.FsmMemory["IsProgressive"] := false
        }
    }

    if (G_AutoUpdate) {
        return true
    } else {
        guiObj.FsmMemory["PendingUpdate"] := true
        UpdateButtonState(guiObj)
        return false
    }
}
ActionFileChangedApply(guiObj, payload) {
    return FSM_RELOADING
}
ActionFileChangedIO(guiObj, payload) {
    ActionUpdateClickIO(guiObj, "")
}

ActionUpdateClickApply(guiObj, payload) {
    return FSM_RELOADING
}
ActionUpdateClickIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }
    UpdateStatus(guiObj, "Reloading...")

    selectedRowsJSON := "[]"
    scrollY := 0
    try {
        selectedRowsJSON := guiObj.wb.document.parentWindow.getSelectedRows()
        scrollY := guiObj.wb.document.documentElement.scrollTop
    } catch {
    }
    if (!scrollY) {
        try {
            scrollY := guiObj.wb.document.body.scrollTop
        } catch {
        }
    }

    exitCode := PerformReload(guiObj, &outB64, &errJSON)

    if (exitCode == 0) {
        payloadObj := { outB64: outB64, selectedRowsJSON: selectedRowsJSON, scrollY: scrollY }
        FsmDispatch(guiObj, EV_RELOAD_DONE, payloadObj)
    } else {
        FsmDispatch(guiObj, EV_RELOAD_FAILED, errJSON)
    }
}

ActionReloadDoneApply(guiObj, payload) {
    return FSM_IDLE
}
ActionReloadDoneIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }
    try {
        hwnd := guiObj.Hwnd
    } catch {
        hwnd := 0
    }
    if (hwnd == 0 || !WinExist("ahk_id " hwnd) || !guiObj.HasProp("wb") || !IsObject(guiObj.wb)) {
        return
    }

    htmlContent := B64Decode(payload.outB64)
    if (payload.scrollY) {
        scrollScript :=
            "<style>body { visibility: hidden; }</style><script>window.addEventListener('load', function() { setTimeout(function() { window.scrollTo(0, " payload
            .scrollY "); document.body.style.visibility = 'visible'; }, 50); });</script>"
        htmlContent := StrReplace(htmlContent, "</body>", scrollScript "</body>")
    }
    tmpHtmlFile := A_Temp "\karden_view_" guiObj.ZID "_" A_TickCount ".html"
    FileAppend(htmlContent, tmpHtmlFile, "UTF-8-RAW")

    try {
        StopNativeSelectionSubscription(guiObj)
        guiObj.wb.Navigate(tmpHtmlFile)
        while guiObj.wb.ReadyState != 4
            Sleep(10)
    } catch {
        try {
            FileDelete(tmpHtmlFile)
        } catch {
        }
        return
    }
    try {
        FileDelete(tmpHtmlFile)
    } catch {
    }

    try {
        ApplyZoom(guiObj.wb)
    } catch {
    }
    isMax := false
    try {
        isMax := (WinGetMinMax(guiObj.Hwnd) == 1)
    } catch {
    }
    try {
        guiObj.wb.document.body.classList.add("kw-ahk-native-host")
        if (isMax) {
            guiObj.wb.document.body.classList.add("maximized")
        } else {
            guiObj.wb.document.body.classList.remove("maximized")
        }
    } catch {
    }
    try {
        guiObj.wb.document.parentWindow.ahkCall := OnAhkCall.Bind(guiObj)
        guiObj.wb.document.parentWindow.startSelectionBridge(guiObj.SelectionConsumerID, G_FileWatcherIntervalMs > 0 ? G_FileWatcherIntervalMs : 1000)
        if (G_HoverHighlightMvp == "1") {
            InjectHoverHighlightMvp(guiObj, G_HoverHighlightMvpBookmarks)
        }
        guiObj.wb.document.parentWindow.setSelectedRows(payload.selectedRowsJSON)
    } catch {
    }

    try {
        guiObj.wvc.Visible := true
    } catch {
    }


    try {
        guiObj.TsvPath := GetElementText(guiObj.wb.document.getElementById("tsv-path"))

        ; Allow live .updates files created during reload to be processed by WatchFile

        if (FileExist(guiObj.TsvPath)) {
            guiObj.FsmMemory["LastMTime"] := FileGetTime(guiObj.TsvPath)
        } else {
            guiObj.FsmMemory["LastMTime"] := ""
        }
        try {
            guiObj.FsmMemory["IsProgressive"] := GetElementText(guiObj.wb.document.getElementById("display-mode")) ==
            "progressive"
        } catch {
            guiObj.FsmMemory["IsProgressive"] := false
        }
        try {
            guiObj.FsmMemory["RunEnrichment"] := GetElementText(guiObj.wb.document.getElementById("run-enrichment"))
        } catch {
            guiObj.FsmMemory["RunEnrichment"] := "auto"
        }
        try {
            guiObj.FsmMemory["IsLazy"] := GetElementText(guiObj.wb.document.getElementById("auto-inject-updates")) !=
            "true"
        } catch {
            guiObj.FsmMemory["IsLazy"] := false
        }

        if (guiObj.FsmMemory["IsLazy"]) {
            UpdateStatus(guiObj, "Lazy mode active. Select and Re-process. (Reloaded)")
        } else {
            UpdateStatus(guiObj, "Analysis loaded successfully (Reloaded)")
        }
    } catch as e {
        UpdateStatus(guiObj, "Metadata binding failed (Reloaded): " e.Message)
    }
    guiObj.FsmMemory["PendingUpdate"] := false
    try {
        updatesDir := RegExReplace(guiObj.TsvPath, "(?i)\.tsv$", ".updates")
        if DirExist(updatesDir) {
            Loop Files, updatesDir "\*.js"
            {
                try {
                    FileDelete(A_LoopFileFullPath)
                } catch {
                }
            }
        }
    } catch {
    }
    WatchFile(guiObj)
    UpdateButtonState(guiObj)
}

ActionReloadFailedApply(guiObj, payload) {
    return FSM_IDLE
}
ActionReloadFailedIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }
    UpdateStatus(guiObj, "Reload failed: render error")
    UpdateButtonState(guiObj)
}

ActionReprocessStartGuard(guiObj, payload) {
    return true
}
ActionReprocessStartApply(guiObj, payload) {
    guiObj.FsmMemory["ReprocessSelection"] := payload
    if (guiObj.FsmMemory["IsDirty"]) {
        guiObj.FsmMemory["PendingReprocess"] := true
        return FSM_IDLE
    }
    return FSM_REPROCESSING
}
ActionReprocessStartIO(guiObj, payload) {
    if (guiObj.FsmMemory["PendingReprocess"]) {
        FsmDispatch(guiObj, EV_SAVE_CLICK)
        return
    }
    if (G_FsmTestMode) {
        return
    }

    guiObj.FsmMemory["ActiveReprocess"] := true
    guiObj.FsmMemory["PendingUpdate"] := false
    UpdateStatus(guiObj, "Preparing re-process...")
    ; Register safety watchdog timer (90 seconds)
    if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
        try {
            SetTimer(guiObj.TimerWorkerWatchdog, 0)
        } catch {
        }
    }
    guiObj.TimerWorkerWatchdog := WorkerWatchdogTimeout.Bind(guiObj)
    SetTimer(guiObj.TimerWorkerWatchdog, -90000)

    updatesDir := RegExReplace(guiObj.TsvPath, "(?i)\.tsv$", ".updates")
    if DirExist(updatesDir) {
        Loop Files, updatesDir "\*.js"
        {
            try {
                FileDelete(A_LoopFileFullPath)
            } catch {
            }
        }
    }
    try {
        guiObj.wb.document.parentWindow.startPolling()
    } catch {
    }
    jsonStr := guiObj.FsmMemory["ReprocessSelection"]
    guiObj.FsmMemory.Delete("ReprocessSelection")

    tsvPathStr := StrReplace(guiObj.TsvPath, "\", "\\")
    manifest := '{"selected_row_ids": ' jsonStr ', "zid": "' guiObj.ZID '", "tsv_path": "' tsvPathStr '"}'
    tmpManifestFile := A_Temp "\karden_manifest_" guiObj.ZID "_reproc.json"
    try {
        FileAppend(manifest, tmpManifestFile, "UTF-8-RAW")
    } catch as e {
        UpdateStatus(guiObj, "Manifest write failed")
        KardenMsgBox("Failed to write temporary manifest file: " e.Message, "Kardenwort Error", 16)
        FsmDispatch(guiObj, EV_REPROCESS_FAILED, "")
        return
    }

    traceId := guiObj.ZID ":reprocess:selection"

    ; Try REST dispatch to Controller
    rewordPayload := '{"session_zid": "' guiObj.ZID '", "row_ids": ' jsonStr ', "language": "' guiObj.Lang '"}'
    if (SendControllerRequest("/session/reword", rewordPayload, &resText, 2)) {
        try {
            FileDelete(tmpManifestFile)
        } catch {
        }
        guiObj.FsmMemory["ActiveReprocess"] := false
        if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
            try {
                SetTimer(guiObj.TimerWorkerWatchdog, 0)
                guiObj.TimerWorkerWatchdog := ""
            } catch {
            }
        }
        guiObj.CurrentStatusText := "Re-process complete"
        UpdateStatus(guiObj, "Re-process complete")
        FsmDispatch(guiObj, EV_REPROCESS_DONE, Map("status", "success", "message", "Re-process complete"))
        WatchFile(guiObj)
        return
    }

    cmd := '"' G_DeskPythonPath '" "' G_DeskScriptPath '" reprocess --selection-manifest "' tmpManifestFile '" --language ' guiObj
        .Lang ' --zid ' guiObj.ZID ' --trace-id ' traceId
    try {
        exitCode := RunSilent(cmd, &outStr, &errJSON)
    } catch {
        exitCode := 1
        errJSON := "RunSilent failed"
    }
    try {
        FileDelete(tmpManifestFile)
    } catch {
    }

    if (exitCode == 0) {
        statusStr := ""
        if RegExMatch(outStr, '"status":\s*"([^"]+)"', &match) {
            statusStr := match[1]
        }
        msgStr := ""
        if RegExMatch(outStr, '"message":\s*"([^"]+)"', &match) {
            msgStr := StrReplace(match[1], "\\", "\")
        }
        FsmDispatch(guiObj, EV_REPROCESS_DONE, Map("status", statusStr, "message", msgStr))
        WatchFile(guiObj)
    } else {
        FsmDispatch(guiObj, EV_REPROCESS_FAILED, errJSON)
    }
}

ActionReprocessDoneApply(guiObj, payload) {
    if (Type(payload) == "Map" && payload.Has("status")) {
        if (payload["status"] == "skipped" || payload["status"] == "success" || payload["status"] == "completed") {
            guiObj.FsmMemory["ActiveReprocess"] := false
        }
    }
    return FSM_IDLE
}
ActionReprocessDoneIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }

    statusStr := ""
    msgStr := "Reprocess skipped."
    if (Type(payload) == "Map") {
        if (payload.Has("status"))
            statusStr := payload["status"]
        if (payload.Has("message"))
            msgStr := payload["message"]
    }

    if (statusStr == "skipped") {
        guiObj.CurrentStatusText := "Reprocess skipped"
        UpdateStatus(guiObj, "Reprocess skipped")
        KardenMsgBox(msgStr, "Kardenwort", "Iconi")
        guiObj.FsmMemory["ActiveReprocess"] := false
        if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
            try {
                SetTimer(guiObj.TimerWorkerWatchdog, 0)
                guiObj.TimerWorkerWatchdog := ""
            } catch {
            }
        }
    } else if (statusStr == "success" || statusStr == "completed") {
        guiObj.CurrentStatusText := "Re-process complete"
        UpdateStatus(guiObj, "Re-process complete")
        WatchFile(guiObj)
    } else {
        guiObj.CurrentStatusText := "Re-processing started"
        UpdateStatus(guiObj, "Re-processing started")
    }
    UpdateButtonState(guiObj)
}

ActionReprocessFailedApply(guiObj, payload) {
    guiObj.FsmMemory["ActiveReprocess"] := false
    return FSM_IDLE
}
ActionReprocessFailedIO(guiObj, payload) {
    if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
        try {
            SetTimer(guiObj.TimerWorkerWatchdog, 0)
            guiObj.TimerWorkerWatchdog := ""
        } catch {
        }
    }
    if (G_FsmTestMode) {
        return
    }
    UpdateStatus(guiObj, "Re-process failed")
    if (payload != "") {
        KardenMsgBox("Failed to start re-processing:`n" payload, "Kardenwort Error", 16)
    }
    UpdateButtonState(guiObj)
}

ActionRetextStartGuard(guiObj, payload) {
    return true
}
ActionRetextStartApply(guiObj, payload) {
    guiObj.FsmMemory["RetextSelection"] := payload
    if (guiObj.FsmMemory["IsDirty"]) {
        guiObj.FsmMemory["PendingRetext"] := true
        return FSM_IDLE
    }
    return FSM_RETEXTING
}
ActionRetextStartIO(guiObj, payload) {
    if (guiObj.FsmMemory["PendingRetext"]) {
        FsmDispatch(guiObj, EV_SAVE_CLICK)
        return
    }
    if (G_FsmTestMode) {
        return
    }

    guiObj.FsmMemory["PendingUpdate"] := false
    UpdateStatus(guiObj, "Preparing re-text...")
    updatesDir := RegExReplace(guiObj.TsvPath, "(?i)\.tsv$", ".updates")
    if DirExist(updatesDir) {
        Loop Files, updatesDir "\*.js"
        {
            try {
                FileDelete(A_LoopFileFullPath)
            } catch {
            }
        }
    }

    try {
        guiObj.wb.document.parentWindow.startPolling()
    } catch {
    }

    jsonStr := guiObj.FsmMemory["RetextSelection"]
    guiObj.FsmMemory.Delete("RetextSelection")

    tsvPathStr := StrReplace(guiObj.TsvPath, "\", "\\")
    manifest := '{"selected_row_ids": ' jsonStr ', "zid": "' guiObj.ZID '", "tsv_path": "' tsvPathStr '"}'
    tmpManifestFile := A_Temp "\karden_manifest_" guiObj.ZID "_retext.json"
    try {
        FileAppend(manifest, tmpManifestFile, "UTF-8-RAW")
    } catch as e {
        UpdateStatus(guiObj, "Manifest write failed")
        KardenMsgBox("Failed to write temporary manifest file: " e.Message, "Kardenwort Error", 16)
        FsmDispatch(guiObj, EV_RETEXT_FAILED, "")
        return
    }

    traceId := guiObj.ZID ":retext:selection"

    ; Try REST dispatch to Controller
    retextPayload := '{"session_zid": "' guiObj.ZID '", "language": "' guiObj.Lang '", "text_mode": "' guiObj.TextMode '"}'
    if (SendControllerRequest("/session/retext", retextPayload, &resText, 2)) {
        try {
            FileDelete(tmpManifestFile)
        } catch {
        }
        guiObj.FsmMemory["ActiveRetext"] := false
        if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
            try {
                SetTimer(guiObj.TimerWorkerWatchdog, 0)
                guiObj.TimerWorkerWatchdog := ""
            } catch {
            }
        }
        guiObj.CurrentStatusText := "Re-text complete"
        UpdateStatus(guiObj, "Re-text complete")
        FsmDispatch(guiObj, EV_RETEXT_DONE, Map("status", "success", "message", "Re-text complete"))
        return
    }

    cmd := '"' G_DeskPythonPath '" "' G_DeskScriptPath '" retext --selection-manifest "' tmpManifestFile '" --language ' guiObj
        .Lang ' --text-mode ' guiObj.TextMode ' --zid ' guiObj.ZID ' --trace-id ' traceId
    guiObj.FsmMemory["ActiveRetext"] := true
    ; Register safety watchdog timer (90 seconds)
    if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
        try {
            SetTimer(guiObj.TimerWorkerWatchdog, 0)
        } catch {
        }
    }
    guiObj.TimerWorkerWatchdog := WorkerWatchdogTimeout.Bind(guiObj)
    SetTimer(guiObj.TimerWorkerWatchdog, -90000)
    try {
        exitCode := RunSilent(cmd, &outStr, &errJSON)
    } catch {
        exitCode := 1
        errJSON := "RunSilent failed"
    }
    try {
        FileDelete(tmpManifestFile)
    } catch {
    }

    if (exitCode == 0) {
        statusStr := ""
        if RegExMatch(outStr, '"status":\s*"([^"]+)"', &match) {
            statusStr := match[1]
        }
        msgStr := ""
        if RegExMatch(outStr, '"message":\s*"([^"]+)"', &match) {
            msgStr := StrReplace(match[1], "\\", "\")
        }
        retextStarted := false
        if (RegExMatch(outStr, '"retext_started":\s*true') || InStr(outStr, '"retext_started": true')) {
            retextStarted := true
        }
        FsmDispatch(guiObj, EV_RETEXT_DONE, Map("status", statusStr, "message", msgStr, "retext_started", retextStarted))
    } else {
        FsmDispatch(guiObj, EV_RETEXT_FAILED, errJSON)
    }
}

ActionRetextDoneApply(guiObj, payload) {
    if (Type(payload) == "Map") {
        if (payload.Has("status")) {
            if (payload["status"] == "skipped" || payload["status"] == "success" || payload["status"] == "completed") {
                guiObj.FsmMemory["ActiveRetext"] := false
            } else if (payload["status"] == "started" || (payload.Has("retext_started") && payload["retext_started"])) {
                guiObj.FsmMemory["ActiveRetext"] := true
            }
        } else if (payload.Has("retext_started") && payload["retext_started"]) {
            guiObj.FsmMemory["ActiveRetext"] := true
        }
    }
    return FSM_IDLE
}
ActionRetextDoneIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }

    statusStr := ""
    msgStr := "Retext skipped."
    retextStarted := false
    if (Type(payload) == "Map") {
        if (payload.Has("status"))
            statusStr := payload["status"]
        if (payload.Has("message"))
            msgStr := payload["message"]
        if (payload.Has("retext_started") && payload["retext_started"])
            retextStarted := true
    }

    if (statusStr == "skipped") {
        guiObj.CurrentStatusText := "Retext skipped"
        UpdateStatus(guiObj, "Retext skipped")
        KardenMsgBox(msgStr, "Kardenwort", "Iconi")
        guiObj.FsmMemory["ActiveRetext"] := false
        if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
            try {
                SetTimer(guiObj.TimerWorkerWatchdog, 0)
                guiObj.TimerWorkerWatchdog := ""
            } catch {
            }
        }
    } else if (statusStr == "success" || statusStr == "completed") {
        guiObj.CurrentStatusText := "Re-text complete"
        UpdateStatus(guiObj, "Re-text complete")
    } else {
        guiObj.CurrentStatusText := "Re-texting..."
        UpdateStatus(guiObj, "Re-texting...")
    }
    UpdateButtonState(guiObj)
}

ActionRetextFailedApply(guiObj, payload) {
    guiObj.FsmMemory["ActiveRetext"] := false
    return FSM_IDLE
}
ActionRetextFailedIO(guiObj, payload) {
    if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
        try {
            SetTimer(guiObj.TimerWorkerWatchdog, 0)
            guiObj.TimerWorkerWatchdog := ""
        } catch {
        }
    }
    if (G_FsmTestMode) {
        return
    }
    UpdateStatus(guiObj, "Re-text failed")
    if (payload != "") {
        KardenMsgBox("Failed to start re-texting:`n" payload, "Kardenwort Error", 16)
    }
    UpdateButtonState(guiObj)
}

ActionExportStartGuard(guiObj, payload) {
    return true
}
ActionExportStartApply(guiObj, payload) {
    guiObj.FsmMemory["ExportSelection"] := payload
    return FSM_EXPORTING
}
ActionExportStartIO(guiObj, payload) {
    if (guiObj.FsmMemory.Has("LastError")) {
        guiObj.FsmMemory.Delete("LastError")
    }
    guiObj.CurrentStatusText := "Exporting favorites..."
    UpdateStatus(guiObj, "Exporting favorites...")
    jsonStr := guiObj.FsmMemory["ExportSelection"]
    guiObj.FsmMemory.Delete("ExportSelection")

    ; Clean old favorites import log if present so watcher only tracks the new run
    if (guiObj.HasProp("ZID") && guiObj.ZID != "") {
        candFavLog := A_ScriptDir "\favorites\" guiObj.ZID "-import.log"
        if (FileExist(candFavLog)) {
            try {
                FileDelete(candFavLog)
            } catch {
            }
        }
    }

    tsvPathStr := StrReplace(guiObj.TsvPath, "\", "\\")
    manifest := '{"selected_row_ids": ' jsonStr ', "zid": "' guiObj.ZID '", "tsv_path": "' tsvPathStr '"}'
    tmpManifestFile := A_Temp "\karden_manifest_" guiObj.ZID "_send.json"
    try {
        FileAppend(manifest, tmpManifestFile, "UTF-8-RAW")
    } catch as e {
        FsmDispatch(guiObj, EV_EXPORT_FAILED, "Manifest write failed: " e.Message)
        return
    }

    traceId := guiObj.ZID ":export:selection"

    ; Try REST dispatch to Controller
    exportPayload := '{"session_zid": "' guiObj.ZID '", "selected_row_ids": ' jsonStr ', "language": "' guiObj.Lang '"}'
    if (SendControllerRequest("/session/export", exportPayload, &resText, 3)) {
        try {
            FileDelete(tmpManifestFile)
        } catch {
        }
        isAsync := InStr(resText, '"import_started": true') > 0
        showWindow := !(InStr(resText, '"show_window": false') > 0)
        logPath := ""
        if RegExMatch(resText, '"log":\s*"([^"]+)"', &match) {
            logPath := StrReplace(match[1], "\\", "\")
        }
        pid := 0
        if RegExMatch(resText, '"pid":\s*(\d+)', &match) {
            pid := Integer(match[1])
        }
        FsmDispatch(guiObj, EV_EXPORT_DONE, { isAsync: isAsync, logPath: logPath, pid: pid, showWindow: showWindow, status: "success", message: "" })
        return
    }

    cmd := '"' G_DeskPythonPath '" "' G_DeskScriptPath '" export --selection-manifest "' tmpManifestFile '" --language ' guiObj
        .Lang ' --zid ' guiObj.ZID ' --trace-id ' traceId
    try {
        exitCode := RunSilent(cmd, &outStr, &errJSON)
    } catch {
        exitCode := 1
        errJSON := "RunSilent failed"
    }
    try {
        FileDelete(tmpManifestFile)
    } catch {
    }

    if (exitCode == 0) {
        logPath := ""
        if RegExMatch(outStr, '"log":\s*"([^"]+)"', &match) {
            logPath := StrReplace(match[1], "\\", "\")
        }
        statusStr := ""
        if RegExMatch(outStr, '"status":\s*"([^"]+)"', &match) {
            statusStr := match[1]
        }
        msgStr := ""
        if RegExMatch(outStr, '"message":\s*"([^"]+)"', &match) {
            msgStr := StrReplace(match[1], "\\", "\")
        }
        pid := 0
        if RegExMatch(outStr, '"pid":\s*(\d+)', &match) {
            pid := Integer(match[1])
        }
        isAsync := InStr(outStr, '"import_started": true') > 0
        showWindow := !(InStr(outStr, '"show_window": false') > 0)
        FsmDispatch(guiObj, EV_EXPORT_DONE, { isAsync: isAsync, logPath: logPath, pid: pid, showWindow: showWindow, status: statusStr,
            message: msgStr })
    } else {
        FsmDispatch(guiObj, EV_EXPORT_FAILED, errJSON)
    }
}

StartImportWatcher(guiObj, logPath, pid := 0) {
    startTime := A_TickCount
    watcherFn := ""
    
    CheckImport() {
        if (!IsObject(guiObj) || !guiObj.HasProp("Hwnd")) {
            if (watcherFn)
                SetTimer(watcherFn, 0)
            return
        }
        
        elapsed := A_TickCount - startTime
        isProcessAlive := (pid > 0 && ProcessExist(pid))
        
        if (FileExist(logPath)) {
            try {
                content := FileRead(logPath, "UTF-8")
                if (content != "") {
                    lines := StrSplit(content, "`n", "`r")
                    ; Scan backwards from the latest line to find the most recent status entry
                    loop lines.Length {
                        idx := lines.Length - A_Index + 1
                        line := Trim(lines[idx])
                        if (line == "")
                            continue
                        
                        ; 1. Check for success in the latest entries
                        if (InStr(line, '"status": "success"') || InStr(line, '"status":"success"') || InStr(line, "[SUCCESS]")) {
                            SetTimer(watcherFn, 0)
                            if (guiObj.FsmMemory.Has("LastError")) {
                                guiObj.FsmMemory.Delete("LastError")
                            }
                            cardCount := ""
                            if RegExMatch(line, '"cards_imported":\s*(\d+)', &cMatch) {
                                cardCount := cMatch[1]
                            } else if RegExMatch(content, '"cards_imported":\s*(\d+)', &cMatch) {
                                cardCount := cMatch[1]
                            }
                            statusText := cardCount != "" ? "Imported " cardCount " cards to Anki" : "Anki import complete"
                            guiObj.CurrentStatusText := statusText
                            UpdateStatus(guiObj, statusText)
                            UpdateButtonState(guiObj)
                            return
                        }
                        
                        ; 2. Check for Anki not running error in the latest entries
                        if (InStr(line, "ERR_ANKI_NOT_RUNNING") || InStr(line, "Cannot connect to AnkiConnect")) {
                            if (isProcessAlive && elapsed < 20000) {
                                break ; Process is still running, keep polling
                            }
                            SetTimer(watcherFn, 0)
                            guiObj.FsmMemory["LastError"] := "Anki is closed"
                            UpdateStatus(guiObj, "Anki is closed")
                            UpdateButtonState(guiObj)
                            return
                        }
                        
                        ; 3. Check for general failure error in the latest entries
                        if (InStr(line, "ERR_") || InStr(line, "[ERROR]")) {
                            if (isProcessAlive && elapsed < 20000) {
                                break ; Process is still running, keep polling
                            }
                            SetTimer(watcherFn, 0)
                            errMsg := "Anki import failed"
                            if RegExMatch(line, '"message":\s*"([^"]+)"', &mMatch) {
                                errMsg := StrReplace(mMatch[1], "\\", "\")
                            }
                            guiObj.FsmMemory["LastError"] := errMsg
                            UpdateStatus(guiObj, errMsg)
                            UpdateButtonState(guiObj)
                            return
                        }
                    }
                }
            } catch {
            }
        }
        
        ; Stop watching after 20 seconds or if process exited and produced no terminal status
        if (elapsed > 20000 || (pid > 0 && elapsed > 2000 && !isProcessAlive)) {
            SetTimer(watcherFn, 0)
            if (FileExist(logPath)) {
                try {
                    content := FileRead(logPath, "UTF-8")
                    if (content != "") {
                        lines := StrSplit(content, "`n", "`r")
                        loop lines.Length {
                            idx := lines.Length - A_Index + 1
                            line := Trim(lines[idx])
                            if (line == "")
                                continue
                            
                            if (InStr(line, '"status": "success"') || InStr(line, '"status":"success"') || InStr(line, "[SUCCESS]")) {
                                if (guiObj.FsmMemory.Has("LastError")) {
                                    guiObj.FsmMemory.Delete("LastError")
                                }
                                cardCount := ""
                                if RegExMatch(line, '"cards_imported":\s*(\d+)', &cMatch) {
                                    cardCount := cMatch[1]
                                } else if RegExMatch(content, '"cards_imported":\s*(\d+)', &cMatch) {
                                    cardCount := cMatch[1]
                                }
                                statusText := cardCount != "" ? "Imported " cardCount " cards to Anki" : "Anki import complete"
                                guiObj.CurrentStatusText := statusText
                                UpdateStatus(guiObj, statusText)
                                UpdateButtonState(guiObj)
                                return
                            }
                            if (InStr(line, "ERR_ANKI_NOT_RUNNING") || InStr(line, "Cannot connect to AnkiConnect")) {
                                guiObj.FsmMemory["LastError"] := "Anki is closed"
                                UpdateStatus(guiObj, "Anki is closed")
                                UpdateButtonState(guiObj)
                                return
                            }
                            if (InStr(line, "ERR_") || InStr(line, "[ERROR]")) {
                                guiObj.FsmMemory["LastError"] := "Anki import failed"
                                UpdateStatus(guiObj, "Anki import failed")
                                UpdateButtonState(guiObj)
                                return
                            }
                        }
                    }
                } catch {
                }
            }
            UpdateStatus(guiObj, "Ready")
            UpdateButtonState(guiObj)
        }
    }
    
    watcherFn := CheckImport
    SetTimer(watcherFn, 400)
}

ActionExportDoneApply(guiObj, payload) {
    return FSM_IDLE
}
ActionExportDoneIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }

    showWindow := payload.HasProp("showWindow") ? payload.showWindow : 1

    if (payload.HasProp("status") && payload.status == "skipped") {
        msg := payload.HasProp("message") && payload.message != "" ? payload.message : "Export skipped."
        guiObj.CurrentStatusText := "Export skipped"
        UpdateStatus(guiObj, "Export skipped")
        KardenMsgBox(msg, "Kardenwort", "Iconi")
    } else {
        isAsync := payload.HasProp("isAsync") ? payload.isAsync : false
        if (isAsync) {
            statusText := "Exporting to Anki in background..."
            guiObj.CurrentStatusText := statusText
            UpdateStatus(guiObj, statusText)
            if (payload.HasProp("logPath") && payload.logPath != "") {
                StartImportWatcher(guiObj, payload.logPath, payload.HasProp("pid") ? payload.pid : 0)
            }
        } else {
            if (G_ShowInfoWindows && showWindow) {
                KardenMsgBox("Favorites exported.", "Kardenwort", "Iconi")
            }
            guiObj.CurrentStatusText := "Ready"
            UpdateStatus(guiObj, "Ready")
        }
    }
    UpdateButtonState(guiObj)
}

ActionExportFailedApply(guiObj, payload) {
    return FSM_IDLE
}
ActionExportFailedIO(guiObj, payload) {
    if (G_FsmTestMode) {
        return
    }
    if (payload != "" && (InStr(payload, "ERR_ANKI_NOT_RUNNING") || InStr(payload, "Cannot connect to AnkiConnect"))) {
        guiObj.FsmMemory["LastError"] := "Anki is closed"
        UpdateStatus(guiObj, "Anki is closed")
    } else {
        guiObj.FsmMemory["LastError"] := "Export failed"
        UpdateStatus(guiObj, "Export failed")
    }
    UpdateButtonState(guiObj)
}

ActionCloseApply(guiObj, payload) {
    return FSM_CLOSING
}
ActionCloseCancelApply(guiObj, payload) {
    return FSM_IDLE
}
ActionCloseCancelIO(guiObj, payload) {
    UpdateButtonState(guiObj)
}
ActionCloseIO(guiObj, payload) {
    if (guiObj.FsmMemory["PendingClose"]) {
        FsmDispatch(guiObj, EV_SAVE_CLICK)
        return
    }
    if (guiObj.FsmMemory["IsDirty"]) {
        if (G_AutoSaveOnClose) {
            ; Auto-save without prompting
            guiObj.FsmMemory["PendingClose"] := true
            FsmDispatch(guiObj, EV_SAVE_CLICK)
            return
        }
        res := "Cancel"
        if (G_FsmTestMode) {
            if (payload != "") {
                res := payload
            }
        } else {
            res := KardenMsgBox("You have unsaved edits. Save changes before closing?", "Kardenwort",
                "YesNoCancel Icon!")
        }
        if (res == "Cancel") {
            FsmDispatch(guiObj, EV_CLOSE_CANCEL)
            return
        } else if (res == "Yes") {
            guiObj.FsmMemory["PendingClose"] := true
            FsmDispatch(guiObj, EV_SAVE_CLICK)
            return
        }
    }
    if (G_FsmTestMode) {
        return
    }

    if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
        try {
            SetTimer(guiObj.TimerWorkerWatchdog, 0)
            guiObj.TimerWorkerWatchdog := ""
        } catch {
        }
    }
    if (guiObj.HasOwnProp("TimerFn")) {
        updatesDir := StrReplace(guiObj.TsvPath, ".tsv", ".updates")
        if (DirExist(updatesDir)) {
            try {
                WatchFolder(updatesDir, "**END")
            } catch {
            }
        }
    }
    if (guiObj.HasOwnProp("TsvPath") && guiObj.TsvPath != "") {
        updatesDir := StrReplace(guiObj.TsvPath, ".tsv", ".updates")
        if DirExist(updatesDir) {
            Loop Files, updatesDir "\\*.js"
            {
                try {
                    FileDelete(A_LoopFileFullPath)
                } catch {
                }
            }
        }
    }
    StopNativeSelectionSubscription(guiObj)
    guiObj.wb := ""
    guiObj.Destroy()
    global G_WindowCount
    G_WindowCount := Max(0, G_WindowCount - 1)
}

; ===================================================================================
; FSM Transition Table
; ===================================================================================
global G_FSM_TRANSITIONS := Map(
    FSM_LOADING, Map(
        EV_RENDER_DONE, { nextState: FSM_IDLE, guard: "ActionRenderDoneGuard", apply: "ActionRenderDoneApply", io: "ActionRenderDoneIO" },
        EV_RENDER_FAILED, { nextState: FSM_ERROR, guard: "ActionRenderFailedGuard", apply: "ActionRenderFailedApply",
            io: "ActionRenderFailedIO" },
        EV_FILE_CHANGED, { nextState: FSM_LOADING, guard: "ActionFileChangedLoadingGuard", apply: "ActionFileChangedLoadingApply",
            io: "ActionFileChangedLoadingIO" }
    ),
    FSM_IDLE, Map(
        EV_DIRTY, { nextState: FSM_IDLE, apply: "ActionDirtyApply", io: "ActionDirtyIO" },
        EV_CLEAN, { nextState: FSM_IDLE, apply: "ActionCleanApply", io: "ActionCleanIO" },
        EV_SAVE_CLICK, { nextState: FSM_SAVING, guard: "ActionSaveStartGuard", apply: "ActionSaveStartApply", io: "ActionSaveStartIO" },
        EV_FILE_CHANGED, { nextState: FSM_IDLE, guard: "ActionFileChangedGuard", apply: "ActionFileChangedApply", io: "ActionFileChangedIO" },
        EV_UPDATE_CLICK, { nextState: FSM_RELOADING, apply: "ActionUpdateClickApply", io: "ActionUpdateClickIO" },
        EV_REPROCESS_CLICK, { nextState: FSM_REPROCESSING, guard: "ActionReprocessStartGuard", apply: "ActionReprocessStartApply",
            io: "ActionReprocessStartIO" },
        EV_RETEXT_CLICK, { nextState: FSM_RETEXTING, guard: "ActionRetextStartGuard", apply: "ActionRetextStartApply",
            io: "ActionRetextStartIO" },
        EV_EXPORT_CLICK, { nextState: FSM_EXPORTING, guard: "ActionExportStartGuard", apply: "ActionExportStartApply",
            io: "ActionExportStartIO" },
        EV_CLOSE, { nextState: FSM_CLOSING, apply: "ActionCloseApply", io: "ActionCloseIO" }
    ),
    FSM_SAVING, Map(
        EV_SAVE_SUCCESS, { nextState: FSM_IDLE, apply: "ActionSaveSuccessApply", io: "ActionSaveSuccessIO" },
        EV_SAVE_FAILED, { nextState: FSM_IDLE, apply: "ActionSaveFailedApply", io: "ActionSaveFailedIO" }
    ),
    FSM_RELOADING, Map(
        EV_RELOAD_DONE, { nextState: FSM_IDLE, apply: "ActionReloadDoneApply", io: "ActionReloadDoneIO" },
        EV_RELOAD_FAILED, { nextState: FSM_IDLE, apply: "ActionReloadFailedApply", io: "ActionReloadFailedIO" }
    ),
    FSM_RETEXTING, Map(
        EV_RETEXT_DONE, { nextState: FSM_IDLE, apply: "ActionRetextDoneApply", io: "ActionRetextDoneIO" },
        EV_RETEXT_FAILED, { nextState: FSM_IDLE, apply: "ActionRetextFailedApply", io: "ActionRetextFailedIO" },
        EV_CLOSE, { nextState: FSM_CLOSING, apply: "ActionCloseApply", io: "ActionCloseIO" }
    ),
    FSM_REPROCESSING, Map(
        EV_REPROCESS_DONE, { nextState: FSM_IDLE, apply: "ActionReprocessDoneApply", io: "ActionReprocessDoneIO" },
        EV_REPROCESS_FAILED, { nextState: FSM_IDLE, apply: "ActionReprocessFailedApply", io: "ActionReprocessFailedIO" },
        EV_CLOSE, { nextState: FSM_CLOSING, apply: "ActionCloseApply", io: "ActionCloseIO" }
    ),
    FSM_EXPORTING, Map(
        EV_EXPORT_DONE, { nextState: FSM_IDLE, apply: "ActionExportDoneApply", io: "ActionExportDoneIO" },
        EV_EXPORT_FAILED, { nextState: FSM_IDLE, apply: "ActionExportFailedApply", io: "ActionExportFailedIO" },
        EV_CLOSE, { nextState: FSM_CLOSING, apply: "ActionCloseApply", io: "ActionCloseIO" }
    ),
    FSM_CLOSING, Map(
        EV_SAVE_CLICK, { nextState: FSM_SAVING, guard: "ActionSaveStartGuard", apply: "ActionSaveStartApply", io: "ActionSaveStartIO" },
        EV_CLOSE_CANCEL, { nextState: FSM_IDLE, apply: "ActionCloseCancelApply", io: "ActionCloseCancelIO" }
    ),
    FSM_ERROR, Map(
        EV_CLOSE, { nextState: FSM_ERROR, io: "ActionCloseIO" }
    )
)

FsmSelfCheck()
; ===================================================================================
; Configuration & Globals
; ===================================================================================
global G_ActiveWindows := Map()
global G_DeskPythonPath := ""
global G_DeskScriptPath := ""
global G_DefaultLanguage := "en"
global G_CurrentLang := "en"
global G_FileWatcherIntervalMs := 1000
global G_AutoUpdate := 0
global G_AutoSave := 0
global G_AutoSaveOnClose := 0
global G_MultiTapTimeout := 300
global G_TapSingleMode := "single"
global G_TapDoubleMode := "multi"
global G_OrdinaryColor := "#ffd700"
global G_PairedColor := "#9370db"
global G_DefaultZoom := "100"
global G_Theme := "dark"
global G_GuiBgColor := "0D0F12"
global G_GuiTextColor := "c0xE3E6EB"
global G_DwmDark := 1
global G_ShowInfoWindows := 1
global G_HoverHighlightMvp := "0"
global G_HoverHighlightMvpBookmarks := "3"
global G_HoverHighlightMvpRainbow := "0"
global G_KeyTogglePointer := "Alt"
global G_SplitGapLimit := "60"
global G_CloseDescendantsOnParentClose := 1
global G_AutoCloseOnNewLaunch := 0
global G_CascadeBatchWindows := 0
global G_OverrideSeqNum := ""
global G_LaunchInBrowser := 0

global G_PressCount := 0
global G_CapturedText := ""
global G_WindowCount := 0
global G_CascadeIndex := 0
global G_BaseX := ""
global G_BaseY := ""
global G_CurrentHIcon := 0
global langCodes := []
global langNames := Map()
global langInfo := Map()

LoadConfig() {
    configPath := A_ScriptDir "\config.ini"
    loop A_Args.Length {
        if (A_Args[A_Index] == "--config" && A_Index < A_Args.Length) {
            configPath := A_Args[A_Index + 1]
            break
        }
    }
    
    if !FileExist(configPath) {
        KardenMsgBox("Configuration file not found: " configPath, "Kardenwort Error", 16)
        ExitApp()
    }

    global G_DeskPythonPath := IniRead(configPath, "Paths", "DeskPythonPath", "")
    global G_DeskScriptPath := IniRead(configPath, "Paths", "DeskScriptPath", "")

    ; Resolve backend kardenwort-desk config.ini location
    deskConfigPath := ResolveDeskConfigPath()
    hasDeskConfig := (deskConfigPath != "")

    ; Mutable preferences are projected only from committed backend state.
    global G_CurrentLang := ""
    global G_DefaultLanguage := ""
    global G_AutoUpdate := 0
    global G_AutoSave := 0
    global G_AutoSaveOnClose := 0
    global G_FileWatcherIntervalMs := IniRead(configPath, "Settings", "FileWatcherIntervalMs", 1000)
    global G_StartupTimeoutMs := Integer(StripIniComment(IniRead(configPath, "Settings", "ControllerStartupTimeoutMs", 30000)))
    global G_StartupPollMs := Integer(StripIniComment(IniRead(configPath, "Settings", "ControllerStartupPollMs", 250)))
    global G_AutoInjectGracePeriodSec := IniRead(configPath, "Settings", "AutoInjectGracePeriodSec", 6)
    global G_AutoInjectMaxFileAgeDiffSec := IniRead(configPath, "Settings", "AutoInjectMaxFileAgeDiffSec", 10)

    global G_ShowInfoWindows := IniRead(configPath, "Settings", "ShowInfoWindows", 1)
    global G_MultiTapTimeout := IniRead(configPath, "Settings", "MultiTapTimeout", 300)
    global G_TapSingleMode := IniRead(configPath, "Hotkey", "TapSingleMode", "single")
    global G_TapDoubleMode := IniRead(configPath, "Hotkey", "TapDoubleMode", "multi")
    global G_OrdinaryColor := IniRead(configPath, "Highlight", "OrdinaryColor", "#ffd700")
    global G_PairedColor := IniRead(configPath, "Highlight", "PairedColor", "#9370db")

    global G_HoverHighlightMvp := IniRead(configPath, "Settings", "HoverHighlightMvp", "0")
    global G_HoverHighlightMvpBookmarks := IniRead(configPath, "Settings", "HoverHighlightMvpBookmarks", "3")
    global G_HoverHighlightMvpRainbow := IniRead(configPath, "Settings", "HoverHighlightMvpRainbow", "0")
    global G_KeyTogglePointer := IniRead(configPath, "Hotkey", "key_toggle_pointer", "Alt")
    global G_SplitGapLimit := IniRead(configPath, "Settings", "SplitGapLimit", "60")
    global G_CloseDescendantsOnParentClose := IniRead(configPath, "Settings", "CloseDescendantsOnParentClose", 1)
    global G_AutoCloseOnNewLaunch := IniRead(configPath, "Settings", "AutoCloseOnNewLaunch", 0)
    global G_CascadeBatchWindows := IniRead(configPath, "Settings", "CascadeBatchWindows", 0)

    ; 7. LaunchInBrowser (canonical: desk [ui] launch_in_browser)
    libVal := hasDeskConfig ? StrLower(StripIniComment(IniRead(deskConfigPath, "ui", "launch_in_browser", ""))) : ""
    if (libVal == "true" || libVal == "1") {
        global G_LaunchInBrowser := 1
    } else if (libVal == "false" || libVal == "0") {
        global G_LaunchInBrowser := 0
    } else {
        global G_LaunchInBrowser := IniRead(configPath, "Window", "LaunchInBrowser", 0)
    }
    global G_WebTabMode := "container"

    if (G_DeskPythonPath == "" || !FileExist(G_DeskPythonPath)) {
        KardenMsgBox("Python interpreter not found: " G_DeskPythonPath, "Kardenwort Error", 16)
        ExitApp()
    }
    if (G_DeskScriptPath == "" || !FileExist(G_DeskScriptPath)) {
        KardenMsgBox("Desk script not found: " G_DeskScriptPath, "Kardenwort Error", 16)
        ExitApp()
    }
    LoadServerConfig()
}

RegisterPointerToggleHotkeys() {
    global G_KeyTogglePointer
    if (G_KeyTogglePointer == "")
        return

    keys := StrSplit(G_KeyTogglePointer, " ")
    for k in keys {
        k := Trim(k)
        if (k == "")
            continue

        RegisterSingleHotkey(k)
    }
}

RegisterSingleHotkey(hkStr) {
    if InStr(hkStr, "+") {
        parts := StrSplit(hkStr, "+")

        allModifiers := true
        for p in parts {
            p := Trim(p)
            if !(p = "Ctrl" || p = "Alt" || p = "Shift" || p = "Win" || p = "LAlt" || p = "RAlt" || p = "LCtrl" || p =
                "RCtrl" || p = "LShift" || p = "RShift") {
                allModifiers := false
                break
            }
        }

        if (allModifiers) {
            if (parts.Length == 2) {
                p1 := parts[1]
                p2 := parts[2]
                RegisterAHKHotkey("~" GetModifierSymbol(p1) p2, p2)
                RegisterAHKHotkey("~" GetModifierSymbol(p2) p1, p1)
            } else if (parts.Length == 3) {
                p1 := parts[1]
                p2 := parts[2]
                p3 := parts[3]
                RegisterAHKHotkey("~" GetModifierSymbol(p1) GetModifierSymbol(p2) p3, p3)
                RegisterAHKHotkey("~" GetModifierSymbol(p1) GetModifierSymbol(p3) p2, p2)
                RegisterAHKHotkey("~" GetModifierSymbol(p2) GetModifierSymbol(p3) p1, p1)
            }
        } else {
            ahkHk := ""
            lastPart := parts[parts.Length]
            for i, p in parts {
                if (i < parts.Length) {
                    ahkHk .= GetModifierSymbol(p)
                }
            }
            ahkHk .= lastPart
            RegisterAHKHotkey(ahkHk, lastPart)
        }
    } else {
        hkPrefix := ""
        if (hkStr = "Alt" || hkStr = "Ctrl" || hkStr = "Shift" || hkStr = "Win" || hkStr = "LAlt" || hkStr = "RAlt" ||
            hkStr = "LCtrl" || hkStr = "RCtrl" || hkStr = "LShift" || hkStr = "RShift") {
            hkPrefix := "~"
        }
        RegisterAHKHotkey(hkPrefix hkStr, hkStr)
    }
}

GetModifierSymbol(modName) {
    if (modName = "Ctrl" || modName = "LCtrl" || modName = "RCtrl")
        return "^"
    if (modName = "Alt" || modName = "LAlt" || modName = "RAlt")
        return "!"
    if (modName = "Shift" || modName = "LShift" || modName = "RShift")
        return "+"
    if (modName = "Win")
        return "#"
    return ""
}

RegisterAHKHotkey(ahkHkName, keyToWait) {
    try {
        Hotkey(ahkHkName, OnToggleHotkeyPress.Bind(keyToWait))
    } catch Any as e {
        ; Ignore invalid hotkeys
    }
}

OnToggleHotkeyPress(keyToWait, thisHotkey) {
    activeHwnd := WinActive("A")
    if (!activeHwnd)
        return

    try {
        if (WinGetPID(activeHwnd) != ProcessExist())
            return
        if (WinGetClass(activeHwnd) != "AutoHotkeyGUI")
            return

        guiObj := GuiFromHwnd(activeHwnd)
        if (!guiObj || !guiObj.HasProp("wb"))
            return

        ToggleSelectableTextMode(guiObj, true)

        KeyWait(keyToWait)

        ToggleSelectableTextMode(guiObj, false)
    } catch {
        return
    }
}

InitializeTrayMenu() {
    global langCodes, langNames, langInfo
    configPath := A_ScriptDir "\config.ini"

    defaultLangInfo := Map(
        "en", { text: "En", bg: 0x008000, fg: 0xFFFFFF },
        "de", { text: "De", bg: 0x8B0000, fg: 0xFFFFFF },
        "ru", { text: "Ru", bg: 0x00008B, fg: 0xFFFFFF },
        "uk", { text: "Uk", bg: 0xFFD700, fg: 0x000000 }
    )

    try {
        langSection := IniRead(configPath, "Languages")
        for line in StrSplit(langSection, "`n") {
            if (line == "" || InStr(line, ";") == 1)
                continue
            parts := StrSplit(line, "=")
            code := Trim(parts[1])
            valStr := Trim(parts[2])

            if InStr(valStr, ",") {
                vals := StrSplit(valStr, ",")
                langNames[code] := Trim(vals[1])
                langInfo[code] := {
                    text: vals.Length >= 2 ? Trim(vals[2]) : StrUpper(code),
                    bg: vals.Length >= 3 ? Number(Trim(vals[3])) : (defaultLangInfo.Has(code) ? defaultLangInfo[code].bg :
                        0x808080),
                    fg: vals.Length >= 4 ? Number(Trim(vals[4])) : (defaultLangInfo.Has(code) ? defaultLangInfo[code].fg :
                        0xFFFFFF)
                }
            } else {
                langNames[code] := valStr
                langInfo[code] := defaultLangInfo.Has(code) ? defaultLangInfo[code] : { text: StrUpper(code), bg: 0x808080,
                    fg: 0xFFFFFF }
            }

            langCodes.Push(code)
        }
    } catch Any as e {
        KardenMsgBox("Error parsing [Languages] section in config.ini:`n" e.Message, "Config Error", "Icon!")
    }

    UpdateTrayMenu()
    UpdateTrayIcon()
}

global G_ServerEnabled := false
global G_ServerHost := "127.0.0.1"
global G_ServerPort := 18335
global G_ControllerPort := 18335
global G_ServerApiKey := ""
global G_ServerPID := 0
global G_ServerStatus := "Disabled"
global G_Startup := 0
global G_StartupGen := 0
global G_PendingBrowserLaunches := []
global G_StartupTimeoutMs := 30000
global G_StartupPollMs := 250
global G_DeliveryMode := "container"
global G_WebTabMode := "container"
global G_RestartTimer := 0
global G_RestartTimerGen := 0
global G_LastControllerError := ""
global G_RenderJsonMaxBytes := 67108864

ExtractParentDir(filePath) {
    normalized := RTrim(StrReplace(Trim(filePath), "/", "\"), "\")
    if !InStr(normalized, "\")
        return ""
    return RegExReplace(normalized, "\\[^\\]+$")
}

StripIniComment(rawVal) {
    return Trim(RegExReplace(String(rawVal), "\s*;.*$"))
}

UrlEncodeComponent(str) {
    buf := Buffer(StrPut(str, "UTF-8") - 1)
    StrPut(str, buf, "UTF-8")
    out := ""
    loop buf.Size {
        b := NumGet(buf, A_Index - 1, "UChar")
        if ((b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x2D || b == 0x5F || b == 0x2E || b == 0x7E)
            out .= Chr(b)
        else
            out .= Format("%{:02X}", b)
    }
    return out
}

FormatHttpHost(host) {
    clean := Trim(String(host))
    if (clean == "")
        clean := "127.0.0.1"
    return (InStr(clean, ":") && !InStr(clean, "[")) ? "[" . clean . "]" : clean
}

BuildEndpointBaseUrl(baseUrlOrHost, port := "") {
    raw := Trim(String(baseUrlOrHost))
    if (RegExMatch(raw, "i)^https?://"))
        return RTrim(raw, "/")
    return "http://" . FormatHttpHost(raw) . ":" . port
}

SanitizeDiagnostic(msg, secret := "") {
    global G_ServerApiKey
    out := Trim(RegExReplace(String(msg), "[\r\n]+", " "))
    key := (secret != "") ? secret : (IsSet(G_ServerApiKey) ? G_ServerApiKey : "")
    if (key != "")
        out := StrReplace(out, key, "[REDACTED]")
    return out
}

ResolveDeskConfigPath() {
    global G_DeskScriptPath
    if (IsSet(G_DeskScriptPath) && Trim(G_DeskScriptPath) != "") {
        deskDir := ExtractParentDir(G_DeskScriptPath)
        if (deskDir != "") {
            candidate := deskDir . "\config.ini"
            if FileExist(candidate)
                return candidate
        }
    }
    fallback := A_ScriptDir . "\..\..\20260629183335-kardenwort-desk\config.ini"
    return FileExist(fallback) ? fallback : ""
}

ResolveControllerEndpoint() {
    global G_ServerHost, G_ServerPort, G_ControllerPort, G_ServerApiKey
    host := Trim(G_ServerHost) != "" ? Trim(G_ServerHost) : "127.0.0.1"
    formattedHost := FormatHttpHost(host)
    port := G_ControllerPort ? Integer(G_ControllerPort) : (G_ServerPort ? Integer(G_ServerPort) : 18335)
    return { host: host, port: port, token: G_ServerApiKey, baseUrl: "http://" . formattedHost . ":" . port }
}

LoadServerConfig() {
    global G_DeskScriptPath, G_ServerEnabled, G_ServerHost, G_ServerPort, G_ControllerPort, G_ServerApiKey, G_ServerStatus
    global G_DeliveryMode, G_WebTabMode, G_LastControllerError
    deskConfigPath := ResolveDeskConfigPath()
    secretsConfigError := ""

    if (deskConfigPath != "" && FileExist(deskConfigPath)) {
        enabledStr := StrLower(StripIniComment(IniRead(deskConfigPath, "server", "enabled", "true")))
        G_ServerEnabled := (enabledStr == "true" || enabledStr == "1")
        G_ServerHost := StripIniComment(IniRead(deskConfigPath, "server", "host", "127.0.0.1"))
        G_ServerPort := StripIniComment(IniRead(deskConfigPath, "server", "port", 18335))
        G_ControllerPort := StripIniComment(IniRead(deskConfigPath, "server", "controller_port", G_ServerPort))
        G_ServerApiKey := Trim(IniRead(deskConfigPath, "server", "api_key", ""))
        if (G_ServerApiKey == "") {
            envSecretsFile := Trim(EnvGet("KARDENWORT_SECRETS_FILE"))
            envKwHome := Trim(EnvGet("KARDENWORT_HOME"))
            secretsPath := envSecretsFile
            isExplicitOverride := (secretsPath != "")
            if (secretsPath == "" && envKwHome != "") {
                secretsPath := RTrim(envKwHome, "\/") . "\secrets.ini"
                isExplicitOverride := true
            }
            if (secretsPath == "") {
                cfgSecrets := Trim(StripIniComment(IniRead(deskConfigPath, "secrets", "secrets_file", "")))
                if (cfgSecrets != "") {
                    secretsPath := cfgSecrets
                    isExplicitOverride := (StrReplace(cfgSecrets, "\", "/") != "~/.kardenwort/secrets.ini")
                }
            }
            userHome := EnvGet("USERPROFILE")
            defaultSecretsPath := (userHome != "") ? (RTrim(userHome, "\/") . "\.kardenwort\secrets.ini") : ""
            if (secretsPath == "") {
                secretsPath := defaultSecretsPath
            } else {
                if (secretsPath == "~") {
                    secretsPath := userHome
                } else if (SubStr(secretsPath, 1, 2) == "~/" || SubStr(secretsPath, 1, 2) == "~\") {
                    relPath := LTrim(SubStr(secretsPath, 3), "\/")
                    secretsPath := (relPath == "") ? userHome : (RTrim(userHome, "\/") . "\" . relPath)
                } else if (SubStr(secretsPath, 1, 1) == "~") {
                    secretsConfigError := SanitizeDiagnostic("Unsupported named-user tilde path in secrets configuration: " . secretsPath)
                    G_ServerApiKey := ""
                    secretsPath := ""
                } else if (!RegExMatch(secretsPath, "^(?:[A-Za-z]:[\\/]|\\\\)")) {
                    deskDir := ExtractParentDir(deskConfigPath)
                    if (deskDir != "")
                        secretsPath := RTrim(deskDir, "\/") . "\" . secretsPath
                }
                if (secretsPath != "")
                    secretsPath := StrReplace(secretsPath, "/", "\")
            }
            if (secretsPath != "") {
                attr := FileExist(secretsPath)
                if (attr != "" && InStr(attr, "D")) {
                    secretsConfigError := SanitizeDiagnostic("External secrets path is a directory: " . secretsPath)
                    G_ServerApiKey := ""
                } else if (attr == "") {
                    if (isExplicitOverride)
                        secretsConfigError := SanitizeDiagnostic("Configured external secrets file not found: " . secretsPath)
                    G_ServerApiKey := ""
                } else {
                    try {
                        rawText := FileRead(secretsPath, "UTF-8")
                    } catch as err {
                        secretsConfigError := SanitizeDiagnostic("Failed to read external secrets file " . secretsPath . ": " . err.Message)
                        rawText := ""
                    }
                    if (secretsConfigError == "") {
                        currentSection := ""
                        for rawLine in StrSplit(rawText, "`n", "`r") {
                            trimmedLine := Trim(rawLine)
                            if (trimmedLine == "" || SubStr(trimmedLine, 1, 1) == ";" || SubStr(trimmedLine, 1, 1) == "#")
                                continue
                            if (SubStr(trimmedLine, 1, 1) == "[") {
                                if (SubStr(trimmedLine, -1) != "]" || Trim(SubStr(trimmedLine, 2, StrLen(trimmedLine) - 2)) == "") {
                                    secretsConfigError := SanitizeDiagnostic("Malformed external secrets file (invalid section header): " . secretsPath)
                                    G_ServerApiKey := ""
                                    break
                                }
                                currentSection := StrLower(Trim(SubStr(trimmedLine, 2, StrLen(trimmedLine) - 2)))
                                continue
                            }
                            if (currentSection == "") {
                                secretsConfigError := SanitizeDiagnostic("Malformed external secrets file (missing section header): " . secretsPath)
                                G_ServerApiKey := ""
                                break
                            }
                            eqPos := InStr(rawLine, "=")
                            colonPos := InStr(rawLine, ":")
                            delimPos := 0
                            if (eqPos > 0 && colonPos > 0)
                                delimPos := Min(eqPos, colonPos)
                            else if (eqPos > 0)
                                delimPos := eqPos
                            else if (colonPos > 0)
                                delimPos := colonPos
                            if (currentSection == "server" && delimPos > 1) {
                                keyName := StrLower(Trim(SubStr(rawLine, 1, delimPos - 1)))
                                if (keyName == "api_key")
                                    G_ServerApiKey := Trim(SubStr(rawLine, delimPos + 1))
                            }
                        }
                    }
                }
            }
        }
        rawDeliveryMode := StrLower(StripIniComment(IniRead(deskConfigPath, "sentences_mode", "delivery_mode", "")))
        if (rawDeliveryMode == "") {
            rawWtm := StrLower(StripIniComment(IniRead(deskConfigPath, "sentences_mode", "web_tab_mode", "container")))
            G_DeliveryMode := (rawWtm == "tabs") ? "multi_window" : "container"
        } else {
            G_DeliveryMode := (rawDeliveryMode == "multi_window") ? "multi_window" : "container"
        }
        G_WebTabMode := (G_DeliveryMode == "container") ? "container" : "tabs"
    }

    if (secretsConfigError != "") {
        G_LastControllerError := secretsConfigError
        OutputDebug("LoadServerConfig failed: " . secretsConfigError)
        G_ServerStatus := G_ServerEnabled ? "Config error" : "Disabled"
    } else {
        G_LastControllerError := ""
        G_ServerStatus := G_ServerEnabled ? "Offline" : "Disabled"
    }
}

_ExtractHttpErrorCode(body) {
    try {
        parsed := JsonParse(body)
        if (parsed is Map && parsed.Has("error_code") && JsonIsString(parsed["error_code"]))
            return parsed["error_code"]
    } catch {
    }
    return ""
}

SendControllerRequest(endpoint, payloadJson, &responseJson, timeoutSec := 3, method := "POST") {
    global G_LastControllerError
    G_LastControllerError := ""
    ep := ResolveControllerEndpoint()
    url := ep.baseUrl . endpoint
    try {
        http := ComObject("WinHttp.WinHttpRequest.5.1")
        http.Open(method, url, false)
        http.SetTimeouts(1000, 1000, timeoutSec * 1000, timeoutSec * 1000)
        if (ep.token != "") {
            http.SetRequestHeader("X-API-Token", ep.token)
        }
        http.SetRequestHeader("Content-Type", "application/json; charset=utf-8")
        http.Send(payloadJson)
        if (http.Status == 200) {
            responseJson := http.ResponseText
            return true
        }
        errCode := _ExtractHttpErrorCode(http.ResponseText)
        G_LastControllerError := SanitizeDiagnostic("HTTP " http.Status (errCode != "" ? " " errCode : ""), ep.token)
        OutputDebug("SendControllerRequest failed (" endpoint "): " G_LastControllerError)
    } catch as err {
        G_LastControllerError := "Transport error: " SanitizeDiagnostic(err.Message, ep.token)
        OutputDebug("SendControllerRequest COM error (" endpoint "): " G_LastControllerError)
    }
    return false
}

_ParseOptionalSplitGapLimit(rawVal) {
    clean := Trim(StripIniComment(String(rawVal)))
    if (clean == "")
        return ""
    if (!RegExMatch(clean, "^\d+$")) {
        OutputDebug("Ignoring invalid SplitGapLimit value: " SanitizeDiagnostic(clean))
        return ""
    }
    return Integer(clean)
}

FetchHtmlViaHttp(targetLang, zid, textMode, sourceText, tsvPath, seqNum, isBypass, &outB64, &errJSON, &outChildren := [], responseMode := "html_b64") {
    outChildren := []
    global G_Theme, G_DefaultZoom, G_SplitGapLimit, G_WindowCount, G_RenderJsonMaxBytes
    if (Trim(targetLang) == "") {
        errJSON := "Committed language is unavailable"
        return 1
    }
    ep := ResolveControllerEndpoint()
    url := ep.baseUrl . "/api/v1/render"
    gapLimit := IsSet(G_SplitGapLimit) ? _ParseOptionalSplitGapLimit(G_SplitGapLimit) : ""
    effectiveResponseMode := (responseMode == "metadata" || responseMode == "html_b64" || responseMode == "full") ? responseMode : "html_b64"

    payload := "{"
        . '"session_zid": ' JSON_Stringify(zid)
        . ', "zid": ' JSON_Stringify(zid)
        . ', "language": ' JSON_Stringify(targetLang)
        . ', "text_mode": ' JSON_Stringify(textMode)
        . ', "theme": ' JSON_Stringify(G_Theme)
        . ', "zoom": ' JSON_Stringify(G_DefaultZoom)
        . ', "seq_num": ' (seqNum ? seqNum : 1)
        . (gapLimit is Integer ? ', "split_gap_limit": ' gapLimit : '')
        . ', "bypass_lang_check": ' (isBypass ? "true" : "false")
        . ', "response_mode": ' JSON_Stringify(effectiveResponseMode)
        . (tsvPath != "" ? ', "tsv": ' JSON_Stringify(tsvPath) : '')
        . (sourceText != "" ? ', "text": ' JSON_Stringify(sourceText) : '')
        . "}"

    winCount := IsSet(G_WindowCount) ? G_WindowCount : 0
    recvTimeout := 25000
    if (winCount > 20) {
        recvTimeout := 35000
    } else if (winCount > 10) {
        recvTimeout := 30000
    }

    try {
        http := ComObject("WinHttp.WinHttpRequest.5.1")
        http.Open("POST", url, false)
        http.SetTimeouts(1000, 1000, 10000, recvTimeout)
        if (ep.token != "") {
            http.SetRequestHeader("X-API-Token", ep.token)
        }
        http.SetRequestHeader("Content-Type", "application/json; charset=utf-8")
        http.Send(payload)

        if (http.Status == 200) {
            renderMaxBytes := (IsSet(G_RenderJsonMaxBytes) && (G_RenderJsonMaxBytes is Integer) && G_RenderJsonMaxBytes > 0) ? G_RenderJsonMaxBytes : 67108864
            parsed := JsonParse(http.ResponseText, renderMaxBytes)
            if (parsed is Map) {
                if (parsed.Has("status") && (!JsonIsString(parsed["status"]) || parsed["status"] != "success")) {
                    errJSON := "HTTP error: Render response status is not success"
                    return -1
                }
                dataObj := (parsed.Has("data") && (parsed["data"] is Map)) ? parsed["data"] : parsed
                if (dataObj.Has("children") && (dataObj["children"] is Array)) {
                    for childItem in dataObj["children"] {
                        if JsonIsString(childItem)
                            outChildren.Push(childItem)
                    }
                }
                if (effectiveResponseMode == "metadata") {
                    hasOk := dataObj.Has("ok") && JsonIsBool(dataObj["ok"]) && dataObj["ok"].value == true
                    hasZid := (dataObj.Has("session_zid") && JsonIsString(dataObj["session_zid"]) && dataObj["session_zid"] != "")
                        || (dataObj.Has("zid") && JsonIsString(dataObj["zid"]) && dataObj["zid"] != "")
                    if (hasOk || hasZid) {
                        return 0
                    }
                }
                if (dataObj.Has("html_b64") && JsonIsString(dataObj["html_b64"]) && dataObj["html_b64"] != "") {
                    outB64 := dataObj["html_b64"]
                    return 0
                }
                if (dataObj.Has("html") && JsonIsString(dataObj["html"]) && dataObj["html"] != "") {
                    outB64 := dataObj["html"]
                    return 0
                }
            }
        } else if (http.Status >= 400) {
            errJSON := http.ResponseText
            return http.Status
        }
    } catch as e {
        errJSON := "HTTP error: " SanitizeDiagnostic(e.Message, ep.token)
    }
    return -1
}

JSON_Stringify(val) {
    str := String(val)
    str := StrReplace(str, "\", "\\")
    str := StrReplace(str, '"', '\"')
    str := StrReplace(str, "`n", "\n")
    str := StrReplace(str, "`r", "\r")
    str := StrReplace(str, "`t", "\t")
    return '"' str '"'
}

CheckServerHealth(baseUrlOrHost, port := "") {
    try {
        http := ComObject("WinHttp.WinHttpRequest.5.1")
        http.Open("GET", BuildEndpointBaseUrl(baseUrlOrHost, port) . "/api/v1/health", false)
        http.SetTimeouts(1000, 1000, 1000, 1000)
        http.Send()
        if (http.Status == 200) {
            return InStr(http.ResponseText, '"ok":true') || InStr(http.ResponseText, '"ok": true')
        }
    } catch {
        return false
    }
    return false
}

ShutdownServerHttp(baseUrlOrHost, port := "", apiKey := "") {
    try {
        http := ComObject("WinHttp.WinHttpRequest.5.1")
        http.Open("POST", BuildEndpointBaseUrl(baseUrlOrHost, port) . "/api/v1/shutdown", false)
        http.SetTimeouts(1000, 1000, 2000, 2000)
        if (apiKey != "") {
            http.SetRequestHeader("X-API-Token", apiKey)
        }
        http.SetRequestHeader("Content-Type", "application/json")
        http.Send("{}")
        return (http.Status == 200)
    } catch {
        return false
    }
}

StartServerProcess() {
    global G_ServerEnabled, G_ServerStatus, G_LastControllerError, G_Startup, G_StartupTimeoutMs, G_StartupPollMs
    StopStartupReadiness()
    ep := ResolveControllerEndpoint()
    G_Startup := DeskStartup(ep.host, ep.port, ep.token, G_StartupTimeoutMs, G_StartupPollMs, CompleteStartupInitialization)
    if (!G_ServerEnabled) {
        G_Startup.Fail("Preferences unavailable (server disabled)")
        return
    }
    if (G_ServerStatus == "Config error") {
        configErr := (G_LastControllerError != "") ? G_LastControllerError : "Config error"
        G_Startup.Fail(configErr)
        G_ServerStatus := "Config error"
        UpdateTrayMenu()
        UpdateTrayIcon()
        return
    }
    if !EnsureControllerProcess() {
        G_Startup.Fail("Failed to start controller")
        return
    }
    G_Startup.Start()
}

EnsureControllerProcess() {
    global G_DeskPythonPath, G_DeskScriptPath, G_ServerPID
    ep := ResolveControllerEndpoint()
    if CheckServerHealth(ep.baseUrl)
        return true
    if (G_ServerPID && ProcessExist(G_ServerPID))
        return true
    deskDir := ExtractParentDir(G_DeskScriptPath)
    cmd := '"' . G_DeskPythonPath . '" "' . G_DeskScriptPath . '" controller'

    try {
        Run(cmd, deskDir, "Hide", &pid)
        G_ServerPID := pid
    } catch as e {
        return false
    }
    return true
}

CancelPendingRestart(expectedGen := 0) {
    global G_RestartTimer, G_RestartTimerGen
    currentGen := IsSet(G_RestartTimerGen) ? G_RestartTimerGen : 0
    if (expectedGen > 0 && currentGen != expectedGen) {
        return
    }
    if (IsSet(G_RestartTimer) && IsObject(G_RestartTimer)) {
        SetTimer(G_RestartTimer, 0)
    }
    G_RestartTimer := 0
    G_RestartTimerGen := 0
}

_IsProcessAlive(pid) {
    return (pid && ProcessExist(pid)) ? true : false
}

_FinishRestartStatus(statusText, expectedGen := 0) {
    global G_ServerStatus
    CancelPendingRestart(expectedGen)
    G_ServerStatus := statusText
    UpdateTrayMenu()
}

StopStartupReadiness() {
    global G_Startup, G_Initialized, G_StartupGen, G_PendingBrowserLaunches
    CancelPendingRestart()
    G_StartupGen += 1
    G_Initialized := false
    G_PendingBrowserLaunches := []
    SetTimer(CompleteStartupInitialization, 0)
    if IsObject(G_Startup)
        G_Startup.Stop()
}

RetryStartupPreferences() {
    global G_ServerEnabled, G_ServerStatus, G_Startup, G_StartupTimeoutMs, G_StartupPollMs
    if (G_ServerStatus == "Config error")
        LoadServerConfig()
    if (G_ServerEnabled) {
        StartServerProcess()
        return
    }
    StopStartupReadiness()
    ep := ResolveControllerEndpoint()
    G_Startup := DeskStartup(ep.host, ep.port, ep.token, G_StartupTimeoutMs, G_StartupPollMs, CompleteStartupInitialization)
    G_Startup.Start()
}

CompleteStartupInitialization() {
    global G_Initialized, G_BufferedArgs, G_PendingBrowserLaunches, G_Startup, G_StartupGen, G_CurrentLang
    G_Initialized := false
    gen := G_StartupGen
    loop {
        prior := A_IsCritical
        Critical
        try {
            if (!IsObject(G_Startup) || G_Startup.phase != "ready" || gen != G_StartupGen || Trim(G_CurrentLang) == "")
                return
            if (G_BufferedArgs.Length) {
                itemKind := "args"
                payload := G_BufferedArgs.RemoveAt(1)
            } else if (G_PendingBrowserLaunches.Length) {
                itemKind := "browser"
                payload := G_PendingBrowserLaunches.RemoveAt(1)
            } else {
                G_Initialized := true
                return
            }
        } finally Critical(prior ? prior : "Off")
        try {
            if (itemKind == "args") {
                ProcessArgs(payload)
            } else if (payload.gen == G_StartupGen && IsObject(G_Startup) && G_Startup.phase == "ready") {
                _ExecuteBrowserLaunch(payload.text, payload.mode, payload.zid)
            }
        } catch as err {
            OutputDebug("CompleteStartupInitialization item dispatch failed: " SanitizeDiagnostic(err.Message))
        }
    }
}

RestartServerProcess() {
    global G_ServerEnabled, G_ServerPID, G_ServerStatus, G_StartupGen, G_RestartTimer, G_RestartTimerGen
    StopStartupReadiness()
    restartGen := G_StartupGen
    LoadServerConfig()
    if (!G_ServerEnabled) {
        G_ServerStatus := "Disabled"
        UpdateTrayMenu()
        MsgBox("HTTP Server is disabled in Kardenwort Desk config.ini", "Kardenwort Desk", "Iconi")
        return
    }

    ; Graceful HTTP shutdown while tracking prior owned PID for release verification
    oldPid := G_ServerPID
    ep := ResolveControllerEndpoint()
    if (!ShutdownServerHttp(ep.baseUrl, "", ep.token)) {
        if (oldPid) {
            try Run('taskkill /F /PID ' . oldPid, , "Hide")
        }
    }
    if (restartGen != G_StartupGen) {
        return
    }

    G_ServerPID := 0
    G_ServerStatus := "Restarting..."
    UpdateTrayMenu()

    ; Generation-owned asynchronous port-release polling (up to 30s, non-blocking)
    deadline := DllCall("GetTickCount64", "UInt64") + 30000
    G_RestartTimerGen := restartGen
    G_RestartTimer := PollRestartPortRelease.Bind(restartGen, ep.baseUrl, deadline, oldPid)
    SetTimer(G_RestartTimer, 250)
}

PollRestartPortRelease(restartGen, baseUrl, deadline, oldPid := 0) {
    global G_StartupGen, G_ServerEnabled
    if (restartGen != G_StartupGen) {
        CancelPendingRestart(restartGen)
        return
    }
    if (!G_ServerEnabled) {
        _FinishRestartStatus("Disabled", restartGen)
        return
    }
    healthy := CheckServerHealth(baseUrl)
    if (restartGen != G_StartupGen) {
        CancelPendingRestart(restartGen)
        return
    }
    if (!healthy && !_IsProcessAlive(oldPid)) {
        CancelPendingRestart(restartGen)
        StartServerProcess()
        return
    }
    if (DllCall("GetTickCount64", "UInt64") >= deadline) {
        _FinishRestartStatus("Restart failed (port still busy)", restartGen)
    }
}

ResolveFullPath(baseDir, rawPath) {
    clean := StrReplace(Trim(String(rawPath)), "/", "\")
    if (clean == "")
        return ""
    combined := RegExMatch(clean, "^(?:[A-Za-z]:\\|\\\\)") ? clean : (RTrim(baseDir, "\") . "\" . clean)
    needed := DllCall("GetFullPathNameW", "Str", combined, "UInt", 0, "Ptr", 0, "Ptr", 0, "UInt")
    if (needed <= 0)
        return combined
    buf := Buffer(needed * 2, 0)
    DllCall("GetFullPathNameW", "Str", combined, "UInt", needed, "Ptr", buf, "Ptr", 0, "UInt")
    return RTrim(StrGet(buf, "UTF-16"), "\")
}

_ReadConfiguredResultsDir(deskConfigPath) {
    if (deskConfigPath == "" || !FileExist(deskConfigPath))
        return ""
    val := StripIniComment(IniRead(deskConfigPath, "project_structure", "generated_results_dir", ""))
    if (val != "")
        return val
    val := StripIniComment(IniRead(deskConfigPath, "server", "generated_results_dir", ""))
    if (val != "")
        return val
    return StripIniComment(IniRead(deskConfigPath, "settings", "results_dir", ""))
}

OpenServerLogsDir() {
    global G_DeskScriptPath
    deskConfigPath := ResolveDeskConfigPath()
    deskDir := (deskConfigPath != "") ? ExtractParentDir(deskConfigPath) : ExtractParentDir(G_DeskScriptPath)
    if (deskDir == "")
        return
    configuredDir := _ReadConfiguredResultsDir(deskConfigPath)
    resultsDir := ResolveFullPath(deskDir, configuredDir != "" ? configuredDir : "results")
    targetDir := (resultsDir != "" && DirExist(resultsDir)) ? resultsDir : deskDir
    try {
        Run('explorer.exe "' . targetDir . '"')
    } catch as err {
        OutputDebug("OpenServerLogsDir failed: " SanitizeDiagnostic(err.Message))
    }
}

OpenAdminPanel() {
    ep := ResolveControllerEndpoint()
    adminUrl := ep.baseUrl . "/admin"
    Run(adminUrl)
}

OnScriptExit(ExitReason, ExitCode) {
    global G_ServerEnabled, G_ServerPID
    StopStartupReadiness()
    if (G_ServerEnabled) {
        ep := ResolveControllerEndpoint()
        if (!ShutdownServerHttp(ep.baseUrl, "", ep.token)) {
            if (G_ServerPID) {
                try Run('taskkill /F /PID ' . G_ServerPID, , "Hide")
            }
        }
    }
}

UpdateTrayMenu() {
    global G_CurrentLang, langNames, langCodes, G_ServerEnabled, G_ServerStatus
    A_TrayMenu.Delete()
    label := G_CurrentLang != "" ? G_CurrentLang : "Unavailable"
    A_TrayMenu.Add("Current Language: " . label, (*) => 0)
    A_TrayMenu.Disable("1&")
    A_TrayMenu.Add("HTTP Server: " . G_ServerStatus, (*) => 0)
    A_TrayMenu.Disable("2&")

    A_TrayMenu.Add("Retry Loading Preferences", (*) => RetryStartupPreferences())
    if (G_ServerEnabled) {
        A_TrayMenu.Add("Open Admin Panel", (*) => OpenAdminPanel())
        A_TrayMenu.Add("Restart HTTP Server", (*) => RestartServerProcess())
        A_TrayMenu.Add("View Desk Logs", (*) => OpenServerLogsDir())
    }

    A_TrayMenu.Add() ; Separator

    for code in langCodes {
        name := langNames[code]
        A_TrayMenu.Add(name " (" code ")", ((c, *) => SetLanguage(c)).Bind(code))
    }

    A_TrayMenu.Add() ; Separator
    A_TrayMenu.AddStandard()
}

UpdateTrayIcon() {
    global G_CurrentLang, G_CurrentHIcon, langInfo

    info := { text: G_CurrentLang != "" ? StrUpper(G_CurrentLang) : "?", bg: 0x808080, fg: 0xFFFFFF }
    if langInfo.Has(G_CurrentLang) {
        info := langInfo[G_CurrentLang]
    }

    newHIcon := CreateIconFromText(info.text, info.bg, info.fg)
    if (newHIcon) {
        TraySetIcon("HICON:" . newHIcon)
        if (G_CurrentHIcon) {
            DllCall("DestroyIcon", "Ptr", G_CurrentHIcon)
        }
        G_CurrentHIcon := newHIcon
    }
}

CreateIconFromText(text, bgColor, textColor) {
    s := 16
    hDC := DllCall("GetDC", "Ptr", 0, "Ptr")
    hMemDC := DllCall("CreateCompatibleDC", "Ptr", hDC, "Ptr")
    hBitmap := DllCall("CreateCompatibleBitmap", "Ptr", hDC, "Int", s, "Int", s, "Ptr")
    hOldBitmap := DllCall("SelectObject", "Ptr", hMemDC, "Ptr", hBitmap, "Ptr")

    ; Draw background
    rect := Buffer(16, 0)
    NumPut("Int", 0, "Int", 0, "Int", s, "Int", s, rect)
    hBrush := DllCall("CreateSolidBrush", "UInt", bgColor, "Ptr")
    DllCall("FillRect", "Ptr", hMemDC, "Ptr", rect, "Ptr", hBrush)
    DllCall("DeleteObject", "Ptr", hBrush)

    ; Draw text
    DllCall("SetTextColor", "Ptr", hMemDC, "UInt", textColor)
    DllCall("SetBkMode", "Ptr", hMemDC, "Int", 1) ; Transparent

    hFont := DllCall("CreateFont", "Int", -11, "Int", 0, "Int", 0, "Int", 0, "Int", 700, "UInt", 0, "UInt", 0, "UInt",
        0, "UInt", 0, "UInt", 3, "UInt", 2, "UInt", 1, "UInt", 34, "Str", "Arial Narrow", "Ptr")
    hOldFont := DllCall("SelectObject", "Ptr", hMemDC, "Ptr", hFont, "Ptr")
    DllCall("DrawText", "Ptr", hMemDC, "Str", text, "Int", -1, "Ptr", rect, "UInt", 0x25)

    ; Create Icon
    iconInfo := Buffer(A_PtrSize == 8 ? 32 : 20, 0)
    NumPut("Int", 1, iconInfo, 0) ; fIcon = true
    hMask := DllCall("CreateCompatibleBitmap", "Ptr", hDC, "Int", s, "Int", s, "Ptr")
    NumPut("Ptr", hMask, iconInfo, A_PtrSize == 8 ? 16 : 12)
    NumPut("Ptr", hBitmap, iconInfo, A_PtrSize == 8 ? 24 : 16)

    hIcon := DllCall("CreateIconIndirect", "Ptr", iconInfo, "Ptr")

    ; Cleanup
    DllCall("SelectObject", "Ptr", hMemDC, "Ptr", hOldBitmap)
    DllCall("SelectObject", "Ptr", hMemDC, "Ptr", hOldFont)
    DllCall("DeleteObject", "Ptr", hMask)
    DllCall("DeleteObject", "Ptr", hBitmap)
    DllCall("DeleteObject", "Ptr", hFont)
    DllCall("DeleteDC", "Ptr", hMemDC)
    DllCall("ReleaseDC", "Ptr", 0, "Ptr", hDC)

    return hIcon
}

_ExtractConfigEnvelope(parsed) {
    if !(parsed is Map)
        throw ValueError("Config payload must be object")
    if parsed.Has("status") && (!JsonIsString(parsed["status"]) || parsed["status"] != "success")
        throw ValueError("Config response status is not success")
    envelope := parsed.Has("data") && (parsed["data"] is Map) ? parsed["data"] : parsed
    if envelope.Has("ok") && (!JsonIsBool(envelope["ok"]) || !envelope["ok"].value)
        throw ValueError("Config response ok is false")
    return envelope
}

_RequireStringPref(values, ui, key, pat) {
    if !values.Has(key) || !JsonIsString(values[key]) || !RegExMatch(values[key], "^" pat "$")
        throw ValueError("Invalid string pref: " key)
    v := values[key]
    if (ui is Map) && ui.Has(key) && (!JsonIsString(ui[key]) || ui[key] != v)
        throw ValueError("Inconsistent ui pref: " key)
    return v
}

_RequireIntPref(values, ui, key, minV, maxV) {
    if !values.Has(key) || Type(values[key]) != "Integer" || values[key] < minV || values[key] > maxV
        throw ValueError("Invalid int pref: " key)
    v := values[key]
    if (ui is Map) && ui.Has(key) && (Type(ui[key]) != "Integer" || ui[key] != v)
        throw ValueError("Inconsistent ui pref: " key)
    return v
}

_RequireBoolPref(values, ui, key) {
    if !values.Has(key) || !JsonIsBool(values[key])
        throw ValueError("Invalid bool pref: " key)
    v := values[key].value
    if (ui is Map) && ui.Has(key) && (!JsonIsBool(ui[key]) || ui[key].value != v)
        throw ValueError("Inconsistent ui pref: " key)
    return v
}

_ParseCommittedLanguageAck(response) {
    parsed := JsonParse(response)
    if !(parsed is Map)
        throw ValueError("Language acknowledgment must be object")
    if parsed.Has("status") && (!JsonIsString(parsed["status"]) || parsed["status"] != "success")
        throw ValueError("Language acknowledgment status is not success")
    env := parsed.Has("data") && (parsed["data"] is Map) ? parsed["data"] : parsed
    if !env.Has("language") || !JsonIsString(env["language"]) || !RegExMatch(env["language"], "^[a-z]{2,3}(-[a-z0-9]{2,8})*$")
        throw ValueError("Invalid committed language acknowledgment")
    return env["language"]
}

LoadCommittedPreferences(response?) {
    global G_CurrentLang, G_DefaultLanguage, G_AutoUpdate, G_AutoSave, G_AutoSaveOnClose
    global G_DefaultZoom, G_Theme, G_GuiBgColor, G_GuiTextColor, G_DwmDark, G_ServerStatus
    global G_LastControllerError
    if !IsSet(response) {
        response := ""
        if !SendControllerRequest("/api/v1/config", "", &response, 2, "GET") {
            errDetail := (IsSet(G_LastControllerError) && G_LastControllerError != "") ? SanitizeDiagnostic(G_LastControllerError) : ""
            if (StrLen(errDetail) > 120)
                errDetail := SubStr(errDetail, 1, 117) . "..."
            G_ServerStatus := errDetail != "" ? "Preferences unavailable (" . errDetail . ")" : "Preferences unavailable"
            OutputDebug("LoadCommittedPreferences failed: " G_ServerStatus)
            return false
        }
    }
    try {
        parsed := JsonParse(response)
        envelope := _ExtractConfigEnvelope(parsed)
        ui := envelope.Has("ui") && (envelope["ui"] is Map) ? envelope["ui"] : 0
        authority := ""
        if envelope.Has("state_authority") && JsonIsString(envelope["state_authority"])
            authority := envelope["state_authority"]
        else if (ui is Map) && ui.Has("state_authority") && JsonIsString(ui["state_authority"])
            authority := ui["state_authority"]
        if authority != "sqlite"
            throw ValueError("Unsupported state authority")
        if !envelope.Has("preferences") || !(envelope["preferences"] is Map) || !envelope["preferences"].Has("values") || !(envelope["preferences"]["values"] is Map)
            throw ValueError("Missing preferences.values object")
        values := envelope["preferences"]["values"]
        lang := _RequireStringPref(values, ui, "default_language", "[a-z]{2,3}(-[a-z0-9]{2,8})*")
        if lang == "und"
            throw ValueError("Language cannot be und")
        theme := _RequireStringPref(values, ui, "theme", "(dark|light|white|compact)")
        zoom := _RequireIntPref(values, ui, "default_zoom", 10, 500)
        autoUpdate := _RequireBoolPref(values, ui, "auto_inject_updates")
        autoSave := _RequireBoolPref(values, ui, "auto_save_on_edit")
        autoClose := _RequireBoolPref(values, ui, "auto_save_on_close")
    } catch as err {
        OutputDebug("LoadCommittedPreferences rejected snapshot: " SanitizeDiagnostic(err.Message))
        G_ServerStatus := "Preferences unavailable"
        return false
    }
    G_DefaultLanguage := lang
    G_CurrentLang := lang
    G_Theme := theme
    G_DefaultZoom := zoom
    G_AutoUpdate := autoUpdate
    G_AutoSave := autoSave
    G_AutoSaveOnClose := autoClose
    ProjectCommittedTheme(theme)
    return true
}

ProjectCommittedTheme(theme) {
    global G_GuiBgColor, G_GuiTextColor, G_DwmDark
    light := theme == "light" || theme == "white"
    G_GuiBgColor := light ? "F6F8FA" : "0D0F12"
    G_GuiTextColor := light ? "c0x24292F" : "c0xE3E6EB"
    G_DwmDark := light ? 0 : 1
    return true
}

SetLanguage(lang, notifyServer := true) {
    global G_Startup
    startup := 0
    if (IsSet(G_Startup) && IsObject(G_Startup) && G_Startup.phase == "waiting") {
        startup := G_Startup
        startup.Stop()
    }
    try return CommitLanguage(lang, notifyServer)
    finally {
        if IsObject(startup)
            G_Startup.Start()
    }

    CommitLanguage(lang, notifyServer) {
        global G_CurrentLang, G_DefaultLanguage, G_ServerStatus, G_Startup, G_LastControllerError
        if (notifyServer) {
            response := ""
            payload := '{"language": ' JSON_Stringify(lang) '}'
            if !SendControllerRequest("/api/v1/set-language", payload, &response, 2) {
                errDetail := (IsSet(G_LastControllerError) && G_LastControllerError != "") ? SanitizeDiagnostic(G_LastControllerError) : ""
                if (StrLen(errDetail) > 120)
                    errDetail := SubStr(errDetail, 1, 117) . "..."
                G_ServerStatus := errDetail != "" ? "Language not saved (" . errDetail . ")" : "Language not saved"
                OutputDebug("SetLanguage failed: " G_ServerStatus)
                UpdateTrayMenu()
                return false
            }
            try lang := _ParseCommittedLanguageAck(response)
            catch as err {
                OutputDebug("SetLanguage invalid ack: " SanitizeDiagnostic(err.Message))
                G_ServerStatus := "Language acknowledgment invalid"
                UpdateTrayMenu()
                return false
            }
            if lang == "und" {
                G_ServerStatus := "Language acknowledgment invalid"
                UpdateTrayMenu()
                return false
            }
        }
        if !LoadCommittedPreferences() {
            UpdateTrayMenu()
            return false
        }
        if (IsSet(G_Startup) && IsObject(G_Startup) && G_Startup.phase == "ready")
            G_ServerStatus := "Running"
        UpdateTrayMenu()
        UpdateTrayIcon()
        return true
    }
}

CycleLanguage() {
    global G_CurrentLang, langCodes
    if (!IsObject(langCodes) || langCodes.Length == 0)
        return false
    currentIndex := 0
    for i, code in langCodes {
        if (code == G_CurrentLang) {
            currentIndex := i
            break
        }
    }

    nextIndex := currentIndex + 1
    if (nextIndex > langCodes.Length)
        nextIndex := 1

    return SetLanguage(langCodes[nextIndex])
}

LaunchRestore(filePath) {
    SplitPath(filePath, &fileName, &fileDir)
    targetName := fileName != "" ? fileName : filePath
    RegExMatch(targetName, "(\d{14})", &mZid)
    if (!mZid) {
        if (!FileExist(filePath)) {
            KardenMsgBox("Restore target file not found: " filePath, "Kardenwort Error", 16)
            ExitApp()
        }
        KardenMsgBox("No valid 14-digit ZID prefix in restore file: " targetName, "Kardenwort Error", 16)
        ExitApp()
    }
    ZID := mZid[1]

    lang := G_DefaultLanguage
    RegExMatch(targetName, "\.([a-z]{2})\.(tsv|txt|srt)$", &mLang)
    if (mLang) {
        lang := mLang[1]
    }

    global G_CurrentLang
    if (Trim(lang) == "") {
        TrayTip("Committed language is unavailable. Cannot restore session.", "Kardenwort Error", 16)
        return 0
    }
    G_CurrentLang := lang
    UpdateTrayMenu()
    UpdateTrayIcon()

    if (!FileExist(filePath)) {
        ; FS-Free SQLite mode: no physical file on disk.
        ; Delegate directly to LaunchKardenwortWindow which renders from SQLite session ZID.
        return LaunchKardenwortWindow("", "single", ZID, filePath)
    }

    siblingTxt := ""
    if (SubStr(filePath, -4) == ".txt") {
        siblingTxt := filePath
    } else {
        altPath := RegExReplace(filePath, "\.tsv$", ".txt")
        if FileExist(altPath) {
            siblingTxt := altPath
        }
    }
    if (siblingTxt == "") {
        txtPattern := fileDir "\" ZID "-*.txt"
        loop files, txtPattern {
            siblingTxt := A_LoopFilePath
            break
        }
    }

    sourceText := ""
    if (siblingTxt != "" && FileExist(siblingTxt)) {
        sourceText := FileRead(siblingTxt, "UTF-8")
    }

    foundTsv := ""
    foundTsvPath := ""
    if (SubStr(filePath, -4) == ".tsv" && FileExist(filePath)) {
        foundTsvPath := filePath
        SplitPath(filePath, &foundTsv)
    } else {
        tsvPattern := fileDir "\" ZID "-*.tsv"
        loop files, tsvPattern {
            foundTsv := A_LoopFileName
            foundTsvPath := A_LoopFileFullPath
            break
        }
    }
    if (foundTsv != "") {
        RegExMatch(foundTsv, "\.([a-z]{2})\.tsv$", &mLangFound)
        if (mLangFound) {
            lang := mLangFound[1]
            global G_CurrentLang := lang
            UpdateTrayMenu()
            UpdateTrayIcon()
        }
    }

    inferredMode := "single"
    if (InStr(sourceText, "`n") || InStr(sourceText, "`r")) {
        inferredMode := "multi"
    }

    return LaunchKardenwortWindow(sourceText, inferredMode, ZID, foundTsvPath != "" ? foundTsvPath : filePath)
}

LaunchDesk(filePath, textMode) {
    if !FileExist(filePath) {
        KardenMsgBox("File not found: " filePath, "Kardenwort Error", 16)
        ExitApp()
    }

    sourceText := FileRead(filePath, "UTF-8")

    SplitPath(filePath, &fileName)
    lang := G_DefaultLanguage
    if (IsSet(G_OverrideLanguage) && G_OverrideLanguage != "") {
        lang := G_OverrideLanguage
    } else {
        RegExMatch(fileName, "\.([a-z]{2})\.(txt|srt)$", &mLang)
        if (mLang) {
            lang := mLang[1]
        }
    }

    global G_CurrentLang
    if (Trim(lang) == "") {
        TrayTip("Committed language is unavailable. Cannot launch session.", "Kardenwort Error", 16)
        return 0
    }
    G_CurrentLang := lang
    UpdateTrayMenu()
    UpdateTrayIcon()

    global G_OverrideZID
    presetZID := ""
    if (IsSet(G_OverrideZID) && G_OverrideZID != "") {
        presetZID := G_OverrideZID
        G_OverrideZID := "" ; Reset after use
    }

    return LaunchKardenwortWindow(sourceText, textMode, presetZID)
}

if (A_ScriptFullPath = A_LineFile) {
    ; Initialize configuration and tray menu
    LoadConfig()
    RegisterPointerToggleHotkeys()
    InitializeTrayMenu()
    OnExit(OnScriptExit)
    if (A_Args.Length > 0)
        G_BufferedArgs.Push(A_Args)
    StartServerProcess()
}

Receive_WM_COPYDATA(wParam, lParam, msg, hwnd) {
    global G_Initialized, G_BufferedArgs
    strPtr := NumGet(lParam, 2 * A_PtrSize, "Ptr")
    payload := StrGet(strPtr, "UTF-16")
    args := StrSplit(Trim(payload, "`n"), "`n")

    prior := A_IsCritical
    Critical
    try {
        G_BufferedArgs.Push(args)
        if G_Initialized {
            G_Initialized := false
            SetTimer(CompleteStartupInitialization, -10)
        }
    } finally Critical(prior ? prior : "Off")
    return true
}

ProcessArgs(argsArray) {
    if (argsArray.Length == 0)
        return

    actions := []
    textMode := "multi"
    currSeqNum := ""
    currZid := ""
    currLang := ""

    i := 1
    while (i <= argsArray.Length) {
        arg := argsArray[i]
        if (arg == "--set-language" && i < argsArray.Length) {
            SetLanguage(argsArray[i + 1], false)
            i += 2
        } else if (arg == "--seq-num" && i < argsArray.Length) {
            currSeqNum := argsArray[i + 1]
            i += 2
        } else if (arg == "--zid" && i < argsArray.Length) {
            currZid := argsArray[i + 1]
            i += 2
        } else if (arg == "--language" && i < argsArray.Length) {
            currLang := argsArray[i + 1]
            i += 2
        } else if (arg == "--text-mode" && i < argsArray.Length) {
            textMode := argsArray[i + 1]
            i += 2
        } else if (arg == "--restore" && i < argsArray.Length) {
            actions.Push({ type: "restore", target: argsArray[i + 1], seqNum: currSeqNum, zid: currZid, lang: currLang, mode: textMode })
            currSeqNum := ""
            currZid := ""
            currLang := ""
            i += 2
        } else if (arg == "--desk" && i < argsArray.Length) {
            actions.Push({ type: "desk", target: argsArray[i + 1], seqNum: currSeqNum, zid: currZid, lang: currLang, mode: textMode })
            currSeqNum := ""
            currZid := ""
            currLang := ""
            i += 2
        } else {
            i += 1
        }
    }

    if (actions.Length == 0)
        return

    lastHwnd := 0
    for act in actions {
        if (act.seqNum != "")
            global G_OverrideSeqNum := act.seqNum
        if (act.zid != "")
            global G_OverrideZID := act.zid
        if (act.lang != "")
            global G_OverrideLanguage := act.lang

        local hwnd := 0
        if (act.type == "restore") {
            if (G_LaunchInBrowser == 1 || G_LaunchInBrowser == "1") {
                childZid := ExtractZidFromPath(act.target)
                seqNum := (act.seqNum != "") ? act.seqNum : 1
                targetUrl := BuildDeskBrowserUrl(childZid, seqNum)
                Run(targetUrl)
            } else {
                hwnd := LaunchRestore(act.target)
            }
        } else if (act.type == "desk") {
            if (G_LaunchInBrowser == 1 || G_LaunchInBrowser == "1") {
                LaunchBrowserTab(act.target, act.mode, act.zid)
            } else {
                hwnd := LaunchDesk(act.target, act.mode)
            }
        }

        if (hwnd) {
            lastHwnd := hwnd
        }
    }

    if (lastHwnd && WinExist("ahk_id " lastHwnd)) {
        WinActivate("ahk_id " lastHwnd)
    }
}

; ===================================================================================
; Execution Utilities
; ===================================================================================
RunSilent(cmd, &stdout := "", &stderr := "") {
    tmpOut := A_Temp "\karden_out_" A_Now "_" A_TickCount "_" ProcessExist() ".txt"
    tmpErr := A_Temp "\karden_err_" A_Now "_" A_TickCount "_" ProcessExist() ".txt"

    fullCmd := 'cmd.exe /c "' cmd ' > "' tmpOut '" 2> "' tmpErr '"'

    shell := ComObject("WScript.Shell")
    exitCode := shell.Run(fullCmd, 0, true)

    if FileExist(tmpOut) {
        try {
            stdout := FileRead(tmpOut, "UTF-8")
        } catch {
            stdout := ""
        }
        try {
            FileDelete(tmpOut)
        } catch {
        }
    }
    if FileExist(tmpErr) {
        try {
            stderr := FileRead(tmpErr, "UTF-8")
        } catch {
            stderr := ""
        }
        try {
            FileDelete(tmpErr)
        } catch {
        }
    }
    return exitCode
}

GetCascadeCoords(&x, &y, effectiveIndex := "") {
    global G_CascadeIndex
    idx := (effectiveIndex !== "") ? effectiveIndex : G_CascadeIndex
    x := 50 + Mod(idx, 15) * 30
    y := 50 + Mod(idx, 15) * 30
}

ApplyZoom(wb) {
    global G_DefaultZoom
    try {
        if (G_DefaultZoom != "100" && G_DefaultZoom != "") {
            wb.ExecWB(63, 2, Integer(G_DefaultZoom), 0)
        }
    }
}

GetActiveKardenwortWindows() {
    global G_ActiveWindows
    active := []
    deadKeys := []
    for sessionID, hwnd in G_ActiveWindows {
        if WinExist("ahk_id " hwnd) {
            active.Push({ sessionID: sessionID, hwnd: hwnd })
        } else {
            deadKeys.Push(sessionID)
        }
    }
    for k in deadKeys {
        G_ActiveWindows.Delete(k)
    }
    return active
}

CloseAllActiveWindows() {
    global G_ActiveWindows, G_WindowCount, G_CascadeIndex
    activeList := GetActiveKardenwortWindows()
    for item in activeList {
        try {
            g := GuiFromHwnd(item.hwnd)
            if (g) {
                GuiClose(g)
            } else {
                WinClose("ahk_id " item.hwnd)
            }
        } catch {
        }
    }

    loop 10 {
        remaining := GetActiveKardenwortWindows()
        if (remaining.Length == 0)
            break
        Sleep(50)
    }

    remaining := GetActiveKardenwortWindows()
    if (remaining.Length > 0) {
        return false
    }

    G_ActiveWindows.Clear()
    G_WindowCount := 0
    G_CascadeIndex := 0
    try {
        RegWrite(0, "REG_DWORD", "HKEY_CURRENT_USER\Software\Kardenwort", "WindowCount")
    } catch {
    }
    return true
}

SetWindowAppId(hwnd, appId) {
    if (!hwnd || appId == "")
        return false
    static IID_IPropertyStore := "{886d8eeb-8cf2-4446-8d02-cdba1dbdcf99}"
    static pkeyAppId := 0
    if (!pkeyAppId) {
        pkeyAppId := Buffer(20, 0)
        DllCall("ole32\CLSIDFromString", "WStr", "{9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3}", "Ptr", pkeyAppId)
        NumPut("UInt", 5, pkeyAppId, 16)
    }

    iidBuf := Buffer(16, 0)
    DllCall("ole32\CLSIDFromString", "WStr", IID_IPropertyStore, "Ptr", iidBuf)

    local pPropStore := 0
    hr := DllCall("shell32\SHGetPropertyStoreForWindow", "Ptr", hwnd, "Ptr", iidBuf, "Ptr*", &pPropStore, "Int")
    if (hr != 0 || !pPropStore)
        return false

    ; PROPVARIANT for VT_LPWSTR (vt = 31)
    propVar := Buffer(24, 0)
    NumPut("UShort", 31, propVar, 0)
    NumPut("Ptr", StrPtr(appId), propVar, 8)

    ; IPropertyStore::SetValue (index 6)
    hrSet := ComCall(6, pPropStore, "Ptr", pkeyAppId, "Ptr", propVar)
    ; IPropertyStore::Commit (index 7)
    hrCommit := ComCall(7, pPropStore)

    ObjRelease(pPropStore)
    return (hrSet == 0 && hrCommit == 0)
}

ApplyWindowAndClassIcons(hwnd, hIconSmall, hIconBig) {
    if (!hwnd)
        return false
    if (hIconSmall) {
        DllCall("SendMessage", "Ptr", hwnd, "UInt", 0x80, "Ptr", 0, "Ptr", hIconSmall, "Ptr")
        DllCall(A_PtrSize == 8 ? "SetClassLongPtr" : "SetClassLong", "Ptr", hwnd, "Int", -34, "Ptr", hIconSmall, "Ptr")
    }
    if (hIconBig) {
        DllCall("SendMessage", "Ptr", hwnd, "UInt", 0x80, "Ptr", 1, "Ptr", hIconBig, "Ptr")
        DllCall(A_PtrSize == 8 ? "SetClassLongPtr" : "SetClassLong", "Ptr", hwnd, "Int", -14, "Ptr", hIconBig, "Ptr")
    }
    return true
}

ExtractZidFromPath(pathOrZid) {
    local fileName := ""
    SplitPath(pathOrZid, &fileName)
    targetName := (fileName != "") ? fileName : pathOrZid
    if RegExMatch(targetName, "(\d{14}(?:-\d+)?)", &mZid) {
        return mZid[1]
    }
    return pathOrZid
}

BuildDeskBrowserUrl(sessionIdentifier, seqNum := 1) {
    global G_Theme
    ep := ResolveControllerEndpoint()
    return ep.baseUrl . "/?session_zid=" . UrlEncodeComponent(String(sessionIdentifier)) . "&seq_num=" . UrlEncodeComponent(String(seqNum)) . "&theme=" . UrlEncodeComponent(String(G_Theme))
}

BuildVerifyLanguageUrl(sessionIdentifier) {
    global G_Theme
    ep := ResolveControllerEndpoint()
    return ep.baseUrl . "/verify-language?session_zid=" . UrlEncodeComponent(String(sessionIdentifier)) . "&theme=" . UrlEncodeComponent(String(G_Theme))
}

LaunchBrowserTab(sourceText, textMode, presetZID := "") {
    global G_Startup, G_StartupGen, G_PendingBrowserLaunches, G_CurrentLang, G_ServerEnabled
    if (textMode == "single") {
        sourceText := CleanClipboardText(sourceText)
    }
    ZID := presetZID != "" ? presetZID : A_Now
    ep := ResolveControllerEndpoint()
    healthy := CheckServerHealth(ep.baseUrl)
    prior := A_IsCritical
    Critical
    try {
        readyNow := healthy && IsObject(G_Startup) && G_Startup.phase == "ready" && Trim(G_CurrentLang) != ""
    } finally Critical(prior ? prior : "Off")
    if (readyNow) {
        return _ExecuteBrowserLaunch(sourceText, textMode, ZID)
    }
    if (!G_ServerEnabled) {
        TrayTip("Desk server is disabled or offline. Cannot open in browser.", "Kardenwort Error", 16)
        return false
    }
    needStart := false
    prior := A_IsCritical
    Critical
    try {
        needStart := !IsObject(G_Startup) || G_Startup.phase != "waiting"
    } finally Critical(prior ? prior : "Off")
    if (needStart) {
        StartServerProcess()
    }
    action := "fail"
    prior := A_IsCritical
    Critical
    try {
        if (IsObject(G_Startup) && G_Startup.phase == "ready" && Trim(G_CurrentLang) != "") {
            action := "launch"
        } else if (IsObject(G_Startup) && G_Startup.phase == "waiting") {
            G_PendingBrowserLaunches.Push({ text: sourceText, mode: textMode, zid: ZID, gen: G_StartupGen })
            action := "queued"
        }
    } finally Critical(prior ? prior : "Off")
    if (action == "launch") {
        return _ExecuteBrowserLaunch(sourceText, textMode, ZID)
    }
    if (action == "queued") {
        return true
    }
    TrayTip("Local controller server is not responding at " . ep.host . ":" . ep.port, "Kardenwort Error", 16)
    return false
}

_ExecuteBrowserLaunch(sourceText, textMode, ZID) {
    global G_CurrentLang
    if (Trim(G_CurrentLang) == "") {
        TrayTip("Committed language is unavailable. Cannot open in browser.", "Kardenwort Error", 16)
        return false
    }

    ; Initialize session via HTTP render fast-path so session data and tsv are prepared
    local outB64 := "", errJSON := "", outChildren := []
    status := FetchHtmlViaHttp(G_CurrentLang, ZID, textMode, sourceText, "", 1, false, &outB64, &errJSON, &outChildren, "metadata")
    if (status != 0 && status != 200) {
        if (status == 422 && InStr(errJSON, "LANGUAGE_MISMATCH")) {
            ; Language mismatch detected: Open dedicated standalone language verification page
            verifyUrl := BuildVerifyLanguageUrl(ZID)
            Run(verifyUrl)
            return true
        }
        TrayTip("Failed to initialize session: " . errJSON, "Kardenwort Error", 16)
        return false
    }

    ; If child sessions were generated (Sentences Mode) and delivery_mode != "container", add all child tabs
    deliveryMode := (IsSet(G_DeliveryMode) && G_DeliveryMode != "") ? G_DeliveryMode : ((IsSet(G_WebTabMode) && G_WebTabMode == "tabs") ? "multi_window" : "container")

    ; Construct target URL for master tab (Window 1) or container tab (Sentence 1 = 2)
    initialSeq := (deliveryMode == "container" && outChildren.Length > 0) ? 2 : 1
    mainUrl := BuildDeskBrowserUrl(ZID, initialSeq)
    allUrls := [mainUrl]

    if (outChildren.Length > 0 && deliveryMode != "container") {
        childSeq := 2
        i := 1
        while (i <= outChildren.Length) {
            arg := outChildren[i]
            if (arg == "--seq-num" && i < outChildren.Length) {
                childSeq := outChildren[i + 1]
                i += 2
            } else if (arg == "--restore" && i < outChildren.Length) {
                targetPath := outChildren[i + 1]
                childZid := ExtractZidFromPath(targetPath)
                childUrl := BuildDeskBrowserUrl(childZid, childSeq)
                allUrls.Push(childUrl)
                childSeq += 1
                i += 2
            } else {
                i += 1
            }
        }
    }

    ; Spawn all tabs (Master window 1 + daughter windows) via controller API
    spawnPayload := '{"urls": ['
    for idx, u in allUrls {
        spawnPayload .= (idx > 1 ? ', ' : '') . JSON_Stringify(u)
    }
    spawnPayload .= ']}'
    resJson := ""
    if (!SendControllerRequest("/api/v1/spawn-tabs", spawnPayload, &resJson, 5)) {
        for u in allUrls {
            Sleep(80)
            Run(u)
        }
    }
    return true
}

LaunchKardenwortWindow(sourceText, textMode, presetZID := "", tsvPath := "") {
    return _LaunchKardenwortWindowInternal(sourceText, textMode, presetZID, tsvPath)
}

_LaunchKardenwortWindowInternal(sourceText, textMode, presetZID := "", tsvPath := "") {
    global G_CurrentLang
    if (Trim(G_CurrentLang) == "") {
        TrayTip("Committed language is unavailable. Cannot render session.", "Kardenwort Error", 16)
        return 0
    }
    if (textMode == "single") {
        sourceText := CleanClipboardText(sourceText)
    }
    ZID := presetZID != "" ? presetZID : A_Now

    activeWindows := GetActiveKardenwortWindows()
    global G_WindowCount
    G_WindowCount := activeWindows.Length

    ; Pre-Flight Concurrent Session Guard (only for fresh text captures, not for restore / child sessions)
    if (tsvPath == "") {
        if (activeWindows.Length > 0) {
            global G_AutoCloseOnNewLaunch
            if (G_AutoCloseOnNewLaunch == 1 || G_AutoCloseOnNewLaunch == "1") {
                if (!CloseAllActiveWindows()) {
                    return
                }
            } else {
                promptMsg := "An active Kardenwort session is already open.`n`nClose the current window to analyze the new text?"
                choice := KardenMsgBox(promptMsg, "Kardenwort Session", "YesNoCancel")
                if (choice == "Yes") {
                    if (!CloseAllActiveWindows()) {
                        return
                    }
                } else if (choice == "No") {
                    firstHwnd := activeWindows[1].hwnd
                    if WinExist("ahk_id " firstHwnd) {
                        WinActivate("ahk_id " firstHwnd)
                    }
                    return
                } else {
                    return
                }
            }
        }
    }

    local seqNum
    global G_OverrideSeqNum
    if (G_OverrideSeqNum != "") {
        seqNum := G_OverrideSeqNum
        G_OverrideSeqNum := ""
        try {
            RegWrite(seqNum, "REG_DWORD", "HKEY_CURRENT_USER\Software\Kardenwort", "WindowCount")
        } catch {
        }
    } else {
        seqNum := GetSequenceNumber()
    }

    global G_ActiveWindows
    sessionID := (tsvPath != "" ? tsvPath : ZID) . "#" . seqNum
    if (G_ActiveWindows.Has(sessionID)) {
        hwnd := G_ActiveWindows[sessionID]
        if WinExist("ahk_id " hwnd) {
            WinActivate("ahk_id " hwnd)
            return
        } else {
            G_ActiveWindows.Delete(sessionID)
        }
    }

    lang := G_CurrentLang

    guiTitle := "Kardenwort - " lang " (" textMode ")"

    ; Create GUI immediately for instant visual responsiveness
    local iconPath := A_ScriptDir "\..\assets\numbers\" seqNum ".ico"
    local hIconSmall := 0, hIconBig := 0
    MyGui := Gui("+Resize +MinSize400x300", guiTitle)
    SetWindowAppId(MyGui.Hwnd, "Kardenwort.Window." seqNum)
    if (FileExist(iconPath)) {
        hIconSmall := LoadPicture(iconPath, "w16 h16", &imageTypeSmall := 1)
        hIconBig := LoadPicture(iconPath, "w32 h32", &imageTypeBig := 1)
    }
    MyGui.hIconSmall := hIconSmall
    MyGui.hIconBig := hIconBig
    ApplyWindowAndClassIcons(MyGui.Hwnd, hIconSmall, hIconBig)
    MyGui.BackColor := G_GuiBgColor
    DllCall("dwmapi\DwmSetWindowAttribute", "Ptr", MyGui.Hwnd, "UInt", 20, "Ptr*", G_DwmDark, "UInt", 4)
    MyGui.OnEvent("Close", GuiClose)
    MyGui.OnEvent("Size", GuiSize)
    MyGui.OnEvent("Escape", GuiEscape)

    ; ActiveX Explorer
    wvc := MyGui.Add("ActiveX", "x0 y0 w800 h600 +Hidden -E0x200", "Shell.Explorer")
    wb := wvc.Value

    ; Store references on GUI object
    MyGui.wb := wb
    MyGui.wvc := wvc

    MyGui.ZID := ZID
    MyGui.Lang := lang
    MyGui.TextMode := textMode
    MyGui.SourceText := sourceText
    MyGui.TsvPath := tsvPath
    MyGui.SessionID := sessionID
    MyGui.SelectionConsumerID := CreateSelectionConsumerID(MyGui.Hwnd)
    MyGui.SeqNum := seqNum
    MyGui.selectableTextMode := false
    MyGui.persistentSelectableTextMode := false
    FsmInit(MyGui)

    configPath := A_ScriptDir "\config.ini"
    initX := Trim(StrSplit(IniRead(configPath, "Window", "X", ""), ";")[1])
    initY := Trim(StrSplit(IniRead(configPath, "Window", "Y", ""), ";")[1])
    initW := Trim(StrSplit(IniRead(configPath, "Window", "Width", "1143"), ";")[1])
    initH := Trim(StrSplit(IniRead(configPath, "Window", "Height", "957"), ";")[1])

    global G_WindowCount, G_CascadeIndex, G_BaseX, G_BaseY, G_CascadeBatchWindows
    effectiveIndex := G_CascadeIndex
    if (G_WindowCount == 0 || G_CascadeBatchWindows == 0 || G_CascadeBatchWindows == "0") {
        if (G_WindowCount == 0) {
            G_CascadeIndex := 0
        }
        if (initX == "" || initY == "") {
            if (G_BaseX !== "" && G_BaseY !== "") {
                showStr := "x" G_BaseX " y" G_BaseY " w" initW " h" initH
            } else {
                GetCascadeCoords(&x, &y, 0)
                showStr := "x" x " y" y " w" initW " h" initH
            }
        } else {
            showStr := "x" initX " y" initY " w" initW " h" initH
        }
    } else {
        if (G_BaseX !== "" && G_BaseY !== "") {
            cascadeOffset := Mod(effectiveIndex, 15) * 30
            x := G_BaseX + cascadeOffset
            y := G_BaseY + cascadeOffset
            showStr := "x" x " y" y " w" initW " h" initH
        } else {
            GetCascadeCoords(&x, &y, effectiveIndex)
            showStr := "x" x " y" y " w" initW " h" initH
        }
    }

    MyGui.Show(showStr)
    SetWindowAppId(MyGui.Hwnd, "Kardenwort.Window." seqNum)
    ApplyWindowAndClassIcons(MyGui.Hwnd, MyGui.hIconSmall, MyGui.hIconBig)
    MyGui.GetClientPos(, , &clientWidth, &clientHeight)
    GuiSize(MyGui, 0, clientWidth, clientHeight)
    if (G_WindowCount == 0) {
        MyGui.GetPos(&outX, &outY)
        G_BaseX := outX
        G_BaseY := outY
    }
    G_WindowCount += 1
    G_CascadeIndex += 1

    G_ActiveWindows[sessionID] := MyGui.Hwnd

    ; Fetch HTML from Python core
    UpdateStatus(MyGui, "Invoking backend analysis...")

    tmpTextFile := A_Temp "\karden_input_" ZID "_" A_TickCount ".txt"
    try {
        FileDelete(tmpTextFile)
    } catch {
    }
    try {
        FileAppend(sourceText, tmpTextFile, "UTF-8-RAW")
    } catch as e {
        UpdateStatus(MyGui, "Input write failed")
        KardenMsgBox("Failed to write temporary text input:`n" e.Message, "Kardenwort Error", 16)
        return
    }

    BuildRenderCmd(targetLang, isBypass := false) {
        if (Trim(targetLang) == "") {
            throw ValueError("Committed language is unavailable")
        }
        c := '"' G_DeskPythonPath '" "' G_DeskScriptPath '" render --language ' targetLang ' --zid ' ZID ' --trace-id ' ZID ':render:init' ' --text-mode ' textMode ' --zoom ' G_DefaultZoom ' --theme ' G_Theme ' --split-gap-limit ' G_SplitGapLimit ' --seq-num ' seqNum
        if (tsvPath != "") {
            c .= ' --tsv "' tsvPath '"'
        }
        if (isBypass) {
            c .= ' --bypass-lang-check'
        }
        c .= ' < "' tmpTextFile '"'
        return c
    }

    cmd := BuildRenderCmd(lang, false)
    exitCode := 1
    outB64 := ""
    errJSON := ""
    outChildren := []

    global G_ServerEnabled, G_ServerStatus
    isServerActive := G_ServerEnabled || (G_ServerStatus == "Running" || G_ServerStatus == "Running (Unconfirmed)")

    if (isServerActive) {
        httpExit := FetchHtmlViaHttp(lang, ZID, textMode, sourceText, tsvPath, seqNum, false, &outB64, &errJSON, &outChildren)
        if (httpExit == 0) {
            exitCode := 0
        } else {
            exitCode := httpExit
        }
    } else {
        ; Standalone CLI path
        try {
            exitCode := RunSilent(cmd, &outB64, &errJSON)
        } catch as e {
            errJSON := "RunSilent threw an exception: " e.Message
        }
    }

    if (exitCode != 0 && InStr(errJSON, "LANGUAGE_MISMATCH")) {
        detectedLang := ""
        expectedLang := lang
        if RegExMatch(errJSON, '"detected_language":\s*"([^"]+)"', &mDet)
            detectedLang := mDet[1]
        if RegExMatch(errJSON, '"expected_language":\s*"([^"]+)"', &mExp)
            expectedLang := mExp[1]

        detLabel := langNames.Has(detectedLang) ? langNames[detectedLang] " (" detectedLang ")" : detectedLang
        expLabel := langNames.Has(expectedLang) ? langNames[expectedLang] " (" expectedLang ")" : expectedLang
        detName := langNames.Has(detectedLang) ? langNames[detectedLang] : detectedLang

        promptMsg := "The text appears to be " detLabel ", but the active profile is " expLabel ".`n`nSwitch language to " detName "?"

        choice := KardenMsgBox(promptMsg, "Language Verification", "YesNoCancel")
        if (choice == "Yes" && detectedLang != "") {
            if (!SetLanguage(detectedLang)) {
                UpdateStatus(MyGui, "Failed to switch language to " detectedLang)
                errJSON := "Failed to commit language switch to " detectedLang
                exitCode := 1
            } else {
                lang := detectedLang
                MyGui.Lang := detectedLang
                MyGui.Title := "Kardenwort - " lang " (" textMode ")"
                UpdateStatus(MyGui, "Invoking backend analysis (" lang ")...")
                if (isServerActive) {
                    httpExit := FetchHtmlViaHttp(lang, ZID, textMode, sourceText, tsvPath, seqNum, false, &outB64, &errJSON, &outChildren)
                    if (httpExit == 0) {
                        exitCode := 0
                    } else {
                        exitCode := httpExit
                    }
                } else {
                    cmd := BuildRenderCmd(lang, false)
                    try {
                        exitCode := RunSilent(cmd, &outB64, &errJSON)
                    } catch as e {
                        errJSON := "Execution failed: " e.Message
                    }
                }
            }
        } else if (choice == "No") {
            if (isServerActive) {
                httpExit := FetchHtmlViaHttp(lang, ZID, textMode, sourceText, tsvPath, seqNum, true, &outB64, &errJSON, &outChildren)
                if (httpExit == 0) {
                    exitCode := 0
                } else {
                    exitCode := httpExit
                }
            } else {
                cmdBypass := BuildRenderCmd(lang, true)
                try {
                    exitCode := RunSilent(cmdBypass, &outB64, &errJSON)
                } catch as e {
                    errJSON := "Bypass execution failed: " e.Message
                }
            }
        } else {
            try FileDelete(tmpTextFile)
            GuiClose(MyGui)
            return
        }
    }

    try {
        FileDelete(tmpTextFile)
    } catch {
    }

    if (exitCode != 0) {
        FsmDispatch(MyGui, EV_RENDER_FAILED, errJSON)
    } else {
        FsmDispatch(MyGui, EV_RENDER_DONE, { outB64: outB64 })
        if (outChildren.Length > 0) {
            childPaths := []
            i := 1
            while (i <= outChildren.Length) {
                if ((outChildren[i] == "--restore" || outChildren[i] == "--desk") && i < outChildren.Length) {
                    childPaths.Push(outChildren[i + 1])
                    i += 2
                } else {
                    i += 1
                }
            }
            if (childPaths.Length > 0) {
                MyGui.Children := childPaths
            }
            SetTimer(ProcessArgs.Bind(outChildren), -10)
        }
    }
    return MyGui.Hwnd
}

CreateSelectionConsumerID(windowHwnd) {
    static windowSequence := 0
    windowSequence += 1
    return DllCall("GetCurrentProcessId") ":" windowHwnd ":" A_TickCount ":" windowSequence
}

StopNativeSelectionSubscription(guiObj) {
    if (!guiObj.HasProp("SelectionConsumerID")) {
        return
    }
    try {
        if (guiObj.wb.document.parentWindow.stopSelectionBridge()) {
            return
        }
    } catch as err {
        OutputDebug("Selection bridge unavailable during disposal: " err.Message)
    }
    payload := '{"session_zid":"' guiObj.ZID '","client_id":"' guiObj.SelectionConsumerID '","close":true}'
    if (!SendControllerRequest("/internal/selection", payload, &response, 2)) {
        UpdateStatus(guiObj, "Subscription disposal failed; server expiry will clean up")
    }
}

OnAhkCall(guiObj, action, value) {
    global G_LastControllerError
    if (action == "get_shared_selection") {
        if (SendControllerRequest("/internal/selection", value, &response, 2)) {
            return response
        }
        errDetail := (IsSet(G_LastControllerError) && G_LastControllerError != "") ? SanitizeDiagnostic(G_LastControllerError) : ""
        errMsg := errDetail != "" ? "Selection synchronization unavailable (" . errDetail . ")" : "Selection synchronization unavailable"
        OutputDebug("OnAhkCall get_shared_selection failed: " errMsg)
        return '{"ok":false,"error":' . JSON_Stringify(errMsg) . '}'
    }

    if (action == "persist_selection") {
        if (SendControllerRequest("/session/save", value, &response, 2)) {
            return response
        }
        errDetail := (IsSet(G_LastControllerError) && G_LastControllerError != "") ? SanitizeDiagnostic(G_LastControllerError) : ""
        errMsg := errDetail != "" ? "Selection persistence failed; changes retained (" . errDetail . ")" : "Selection persistence failed; changes retained"
        OutputDebug("OnAhkCall persist_selection failed: " errMsg)
        return '{"ok":false,"error":' . JSON_Stringify(errMsg) . '}'
    }

    if (action == "close") {
        GuiClose(guiObj)
        return
    }
    if (action == "play") {
        parts := StrSplit(value, "`n", "`r", 4)
        if (parts.Length >= 4) {
            python_path := parts[1]
            cli_path := parts[2]
            lang := parts[3]
            text := parts[4]
            if (text != "" && lang != "" && cli_path != "" && python_path != "") {
                safeText := StrReplace(text, '"', '\"')
                cmd := '"' python_path '" "' cli_path '" -- "' safeText '" "' lang '"'
                try {
                    Run(cmd, "", "Hide")
                } catch as err {
                    OutputDebug("OnAhkCall play failed: " SanitizeDiagnostic(err.Message))
                }
            }
        }
        return
    }
    if (action == "JS_Error") {
        KardenMsgBox("JavaScript Error: " value, "Kardenwort JS Error", 16)
        return
    }
    if (action == "dirty") {
        if (value == "true") {
            FsmDispatch(guiObj, EV_DIRTY)
        } else {
            FsmDispatch(guiObj, EV_CLEAN)
        }
    }
    if (action == "finished") {
        try {
            guiObj.FsmMemory["LastMTime"] := FileGetTime(guiObj.TsvPath)
        } catch {
        }
        guiObj.FsmMemory["PendingUpdate"] := false
        guiObj.FsmMemory["IsProgressive"] := false

        ; Cancel watchdog timer if running
        if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
            try {
                SetTimer(guiObj.TimerWorkerWatchdog, 0)
                guiObj.TimerWorkerWatchdog := ""
            } catch {
            }
        }

        ; Delete the .updates directory now that the worker is finished
        updatesDir := RegExReplace(guiObj.TsvPath, "(?i)\.tsv$", ".updates")
        DelayedDelete() {
            if DirExist(updatesDir) {
                Loop Files, updatesDir "\\*.js"
                {
                    try {
                        FileDelete(A_LoopFileFullPath)
                    } catch {
                    }
                }
            }
        }
        SetTimer(DelayedDelete, -5000)

        if (guiObj.FsmMemory.Has("ActiveRetext")) {
            guiObj.FsmMemory["ActiveRetext"] := false
        }
        if (guiObj.FsmMemory.Has("ActiveReprocess")) {
            guiObj.FsmMemory["ActiveReprocess"] := false
        }
        guiObj.CurrentStatusText := "Ready"
        UpdateButtonState(guiObj)


    }
}

UpdateButtonState(guiObj) {
    if (!guiObj.HasProp("FsmState") || !guiObj.HasProp("FsmMemory")) {
        return
    }

    try {
        if (guiObj.FsmState == FSM_RELOADING || guiObj.FsmState == FSM_REPROCESSING || guiObj.FsmState == FSM_RETEXTING ||
            guiObj.FsmState == FSM_LOADING || guiObj.FsmState == FSM_SAVING || guiObj.FsmState == FSM_CLOSING) {
            guiObj.GetClientPos(, , &clientWidth, &clientHeight)
            LayoutButtons(guiObj, clientWidth, clientHeight)
            return
        }

        if (guiObj.FsmState == FSM_EXPORTING) {
            UpdateStatus(guiObj, "Exporting favorites...")
            guiObj.GetClientPos(, , &clientWidth, &clientHeight)
            LayoutButtons(guiObj, clientWidth, clientHeight)
            return
        }
    } catch {
        return ; Ignore if window is destroyed
    }

    isDirty := guiObj.FsmMemory.Has("IsDirty") && guiObj.FsmMemory["IsDirty"]
    pending := guiObj.FsmMemory.Has("PendingUpdate") && guiObj.FsmMemory["PendingUpdate"]

    if (guiObj.FsmMemory.Has("ActiveReprocess") && guiObj.FsmMemory["ActiveReprocess"]) {
        UpdateStatus(guiObj, "Re-processing...")
    } else if (guiObj.FsmMemory.Has("ActiveRetext") && guiObj.FsmMemory["ActiveRetext"]) {
        UpdateStatus(guiObj, "Re-texting...")
    } else if (guiObj.FsmMemory.Has("LastError") && guiObj.FsmMemory["LastError"] != "") {
        UpdateStatus(guiObj, guiObj.FsmMemory["LastError"])
    } else if (guiObj.HasProp("CurrentStatusText") && guiObj.CurrentStatusText != "" && guiObj.CurrentStatusText != "Ready") {
        UpdateStatus(guiObj, guiObj.CurrentStatusText)
    } else if (isDirty && pending) {
        UpdateStatus(guiObj, "Unsaved edits + update ready")
    } else if (isDirty && !pending) {
        UpdateStatus(guiObj, "Unsaved edits")
    } else if (!isDirty && pending) {
        UpdateStatus(guiObj, "Data ready. Click Update to refresh.")
    } else {
        UpdateStatus(guiObj, "Ready")
    }

    try {
        guiObj.GetClientPos(, , &clientWidth, &clientHeight)
        LayoutButtons(guiObj, clientWidth, clientHeight)
    }
}

OnUpdateClick(guiObj, *) {
    try {
        guiObj.wb.document.parentWindow.commitActiveEdit()
    } catch {
    }
    FsmDispatch(guiObj, EV_UPDATE_CLICK)
}

OnSaveClick(guiObj, *) {
    try {
        guiObj.wb.document.parentWindow.commitActiveEdit()
    } catch {
    }
    FsmDispatch(guiObj, EV_SAVE_CLICK)
}

OnSendToAnkiClick(guiObj, *) {
    try {
        guiObj.wb.document.parentWindow.commitActiveEdit()
    } catch {
    }
    try {
        jsonStr := guiObj.wb.document.parentWindow.getSelectedRows()
    } catch {
        jsonStr := ""
    }
    if (jsonStr == "" || jsonStr == "[]") {
        KardenMsgBox("Please select rows to export.", "Kardenwort", 48)
        UpdateStatus(guiObj, "Ready")
        return
    }
    FsmDispatch(guiObj, EV_EXPORT_CLICK, jsonStr)
}

OnDeleteClick(guiObj, *) {
    try {
        guiObj.wb.document.parentWindow.cancelActiveEdit()
    } catch {
    }
    try {
        guiObj.wb.document.parentWindow.deleteSelectedRows()
        FsmDispatch(guiObj, EV_DIRTY)
    } catch {
    }
}

OnRetextClick(guiObj, *) {
    try {
        guiObj.wb.document.parentWindow.commitActiveEdit()
    } catch {
    }
    try {
        guiObj.wb.document.parentWindow.clearMVPBookmarks()
    } catch {
    }
    try {
        jsonStr := guiObj.wb.document.parentWindow.getSelectedRows()
    } catch {
        jsonStr := "[]"
    }
    if (jsonStr == "") {
        jsonStr := "[]"
    }
    FsmDispatch(guiObj, EV_RETEXT_CLICK, jsonStr)
}

OnReprocessClick(guiObj, *) {
    try {
        guiObj.wb.document.parentWindow.commitActiveEdit()
    } catch {
    }
    try {
        jsonStr := guiObj.wb.document.parentWindow.getSelectedRows()
    } catch {
        jsonStr := ""
    }
    if (jsonStr == "" || jsonStr == "[]") {
        KardenMsgBox("Please select rows to re-process.", "Kardenwort", 48)
        UpdateStatus(guiObj, "Ready")
        return
    }
    FsmDispatch(guiObj, EV_REPROCESS_CLICK, jsonStr)
}

OnPointerToggleClick(guiObj, *) {
    ToggleSelectableTextMode(guiObj, "", true)
}

ToggleSelectableTextMode(guiObj, state := "", isPersistent := false) {
    currState := guiObj.HasProp("selectableTextMode") ? guiObj.selectableTextMode : false

    if (isPersistent) {
        pState := (state !== "") ? state : !(guiObj.HasProp("persistentSelectableTextMode") ? guiObj.persistentSelectableTextMode :
            false)
        guiObj.persistentSelectableTextMode := pState
        newState := pState
    } else {
        if (state !== "") {
            if (state) {
                newState := true
            } else {
                newState := guiObj.HasProp("persistentSelectableTextMode") ? guiObj.persistentSelectableTextMode :
                    false
            }
        } else {
            newState := !currState
        }
    }

    if (currState == newState) {
        UpdateButtonText(guiObj, newState)
        return
    }

    guiObj.selectableTextMode := newState
    UpdateButtonText(guiObj, newState)
    UpdateWebViewMode(guiObj, newState)
}

UpdateButtonText(guiObj, state) {
}

UpdateWebViewMode(guiObj, state) {
    try {
        if (guiObj.wb && guiObj.wb.document && guiObj.wb.document.parentWindow) {
            guiObj.wb.document.parentWindow.setSelectableTextMode(state ? true : false)
        }
    } catch {
        ; Ignore if webview is not ready yet
    }
}

PerformReload(guiObj, &outB64, &errJSON) {
    tmpTextFile := A_Temp "\karden_input_" guiObj.ZID "_" A_TickCount ".txt"
    try {
        FileDelete(tmpTextFile)
    } catch {
    }
    try {
        FileAppend(guiObj.SourceText, tmpTextFile, "UTF-8-RAW")
    } catch as e {
        return 1
    }
    cmd := '"' G_DeskPythonPath '" "' G_DeskScriptPath '" render --language ' guiObj.Lang ' --zid ' guiObj.ZID ' --trace-id ' guiObj.ZID ':render:reload' ' --text-mode ' guiObj
        .TextMode ' --zoom ' G_DefaultZoom ' --theme ' G_Theme ' --split-gap-limit ' G_SplitGapLimit ' < "' tmpTextFile '"'
    if (guiObj.HasProp("TsvPath") && guiObj.TsvPath != "") {
        cmd := cmd ' --tsv "' guiObj.TsvPath '"'
    }
    try {
        exitCode := RunSilent(cmd, &outB64, &errJSON)
    } catch {
        exitCode := 1
    }
    try {
        FileDelete(tmpTextFile)
    } catch {
    }
    return exitCode
}

WorkerWatchdogTimeout(guiObj) {
    if (!IsObject(guiObj) || !guiObj.HasProp("FsmMemory")) {
        return
    }
    isActiveReprocess := guiObj.FsmMemory.Has("ActiveReprocess") && guiObj.FsmMemory["ActiveReprocess"]
    isActiveRetext := guiObj.FsmMemory.Has("ActiveRetext") && guiObj.FsmMemory["ActiveRetext"]
    if (isActiveReprocess || isActiveRetext) {
        guiObj.FsmMemory["ActiveReprocess"] := false
        guiObj.FsmMemory["ActiveRetext"] := false
        guiObj.FsmMemory["PendingUpdate"] := false
        if (guiObj.HasProp("TimerWorkerWatchdog")) {
            guiObj.TimerWorkerWatchdog := ""
        }
        UpdateStatus(guiObj, "Operation timed out / completed")
        UpdateButtonState(guiObj)
    }
}

WatchFile(guiObj, Folder := "", Changes := "") {
    if (guiObj.FsmState != FSM_IDLE) {
        return
    }

    try {
        hwnd := guiObj.Hwnd
    } catch {
        hwnd := 0
    }
    if (hwnd == 0 || !WinExist("ahk_id " hwnd) || !guiObj.HasProp("wb") || !IsObject(guiObj.wb)) {
        if (guiObj.HasProp("TimerFn")) {
            updatesDir := RegExReplace(guiObj.TsvPath, "(?i)\.tsv$", ".updates")
            if (DirExist(updatesDir)) {
                try {
                    WatchFolder(updatesDir, "**END")
                } catch {
                }
            }
        }
        return
    }

    currentMTime := ""
    try {
        if (guiObj.HasProp("TsvPath") && guiObj.TsvPath != "" && FileExist(guiObj.TsvPath)) {
            currentMTime := FileGetTime(guiObj.TsvPath)
        }
    } catch {
        currentMTime := ""
    }

    try {
        candidateDirs := []
        updatesDir := RegExReplace(guiObj.TsvPath, "(?i)\.tsv$", ".updates")
        if (updatesDir != "" && DirExist(updatesDir)) {
            candidateDirs.Push(updatesDir)
        }

        if (guiObj.HasProp("ZID") && guiObj.ZID != "") {
            tsvDir := ""
            if (guiObj.HasProp("TsvPath") && guiObj.TsvPath != "") {
                SplitPath(guiObj.TsvPath, , &tsvDir)
            }
            if (tsvDir != "" && DirExist(tsvDir)) {
                Loop Files, tsvDir "\" guiObj.ZID "*.updates", "D"
                {
                    matchedDir := A_LoopFileFullPath
                    isAlreadyAdded := false
                    for index, d in candidateDirs {
                        if (d = matchedDir) {
                            isAlreadyAdded := true
                            break
                        }
                    }
                    if (!isAlreadyAdded) {
                        candidateDirs.Push(matchedDir)
                    }
                }
            }
        }

        jsFiles := []
        for index, uDir in candidateDirs {
            if (DirExist(uDir)) {
                Loop Files, uDir "\*.js"
                {
                    jsFiles.Push(A_LoopFileFullPath)
                }
            }
        }
            
            updatesEvaluated := false
            if (jsFiles.Length > 0) {
                updatesEvaluated := true
                SortedFiles := ""
                for index, filePath in jsFiles {
                    SortedFiles .= filePath "`n"
                }
                SortedFiles := Sort(RTrim(SortedFiles, "`n"))
                jsFiles := StrSplit(SortedFiles, "`n")
                
                terminalDetected := false
                failedDetected := false
                lastErrorCode := ""
                lastErrorMessage := ""
                for index, filePath in jsFiles {
                    if (filePath == "") {
                        continue
                    }
                    jsCode := ""
                    try {
                        jsCode := FileRead(filePath, "UTF-8")
                    } catch {
                    }
                    if (jsCode != "") {
                        if (RegExMatch(jsCode, 'i)"stage"\s*:\s*"(finished|enrichment|translated_text|saved)"')
                            || RegExMatch(jsCode, 'i)"status"\s*:\s*"(failed|partial_persisted)"')) {
                            terminalDetected := true
                        }
                        if (RegExMatch(jsCode, 'i)"status"\s*:\s*"failed"')) {
                            failedDetected := true
                            if (RegExMatch(jsCode, 'i)"code"\s*:\s*"([^"]+)"', &mCode)) {
                                lastErrorCode := mCode[1]
                            }
                            if (RegExMatch(jsCode, 'i)"message"\s*:\s*"([^"]+)"', &mMsg)) {
                                lastErrorMessage := mMsg[1]
                            }
                        }
                    }
                    if (!guiObj.FsmMemory["IsLazy"] && jsCode != "") {
                        try {
                            guiObj.wb.document.parentWindow.eval(jsCode)
                        } catch {
                        }
                    }
                    try {
                        FileDelete(filePath)
                    } catch {
                    }
                }

                if (terminalDetected) {
                    if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
                        try {
                            SetTimer(guiObj.TimerWorkerWatchdog, 0)
                            guiObj.TimerWorkerWatchdog := ""
                        } catch {
                        }
                    }
                    try {
                        if (FileExist(guiObj.TsvPath)) {
                            guiObj.FsmMemory["LastMTime"] := FileGetTime(guiObj.TsvPath)
                        }
                    } catch {
                    }
                    guiObj.FsmMemory["PendingUpdate"] := false
                    guiObj.FsmMemory["IsProgressive"] := false

                    if (failedDetected) {
                        errMsg := ""
                        if (lastErrorMessage != "") {
                            errMsg := lastErrorMessage
                        } else if (lastErrorCode != "") {
                            errMsg := lastErrorCode
                        } else {
                            errMsg := "Operation failed"
                        }
                        if (guiObj.FsmMemory.Has("ActiveReprocess") && guiObj.FsmMemory["ActiveReprocess"]) {
                            if (!InStr(errMsg, "Re-word failed")) {
                                errMsg := "Re-word failed: " . errMsg
                            }
                        }
                        if (guiObj.FsmMemory.Has("ActiveRetext") && guiObj.FsmMemory["ActiveRetext"]) {
                            if (!InStr(errMsg, "Re-text failed")) {
                                errMsg := "Re-text failed: " . errMsg
                            }
                        }
                        guiObj.FsmMemory["LastError"] := errMsg
                    } else {
                        if (guiObj.FsmMemory.Has("LastError")) {
                            guiObj.FsmMemory.Delete("LastError")
                        }
                    }

                    if (guiObj.FsmMemory.Has("ActiveRetext") && guiObj.FsmMemory["ActiveRetext"]) {
                        guiObj.FsmMemory["ActiveRetext"] := false
                        guiObj.CurrentStatusText := "Ready"
                        UpdateStatus(guiObj, "Ready")
                    }
                    if (guiObj.FsmMemory.Has("ActiveReprocess") && guiObj.FsmMemory["ActiveReprocess"]) {
                        guiObj.FsmMemory["ActiveReprocess"] := false
                        guiObj.CurrentStatusText := "Ready"
                        UpdateStatus(guiObj, "Ready")
                    }
                    UpdateButtonState(guiObj)
                } else if (guiObj.HasProp("TimerWorkerWatchdog") && guiObj.TimerWorkerWatchdog) {
                    ; Re-arm watchdog timer on receiving non-terminal progress deltas
                    try {
                        SetTimer(guiObj.TimerWorkerWatchdog, -90000)
                    } catch {
                    }
                }

                try {
                    if (FileExist(guiObj.TsvPath)) {
                        guiObj.FsmMemory["LastMTime"] := FileGetTime(guiObj.TsvPath)
                    }
                } catch {
                }
            }
    } catch {
    }

    try {
        if (guiObj.FsmMemory.Has("LastError") && guiObj.FsmMemory["LastError"] == "Anki is closed" && guiObj.HasProp("ZID") && guiObj.ZID != "") {
            favLogPath := ""
            candLog := A_ScriptDir "\favorites\" guiObj.ZID "-import.log"
            if (FileExist(candLog)) {
                favLogPath := candLog
            } else if (guiObj.HasProp("TsvPath") && guiObj.TsvPath != "") {
                SplitPath(guiObj.TsvPath, , &tsvDir)
                candLog2 := tsvDir "\" guiObj.ZID "-import.log"
                if (FileExist(candLog2)) {
                    favLogPath := candLog2
                }
            }
            if (favLogPath != "" && FileExist(favLogPath)) {
                logContent := FileRead(favLogPath, "UTF-8")
                if (logContent != "") {
                    logLines := StrSplit(logContent, "`n", "`r")
                    loop logLines.Length {
                        lIdx := logLines.Length - A_Index + 1
                        lText := Trim(logLines[lIdx])
                        if (lText == "")
                            continue
                        if (InStr(lText, '"status": "success"') || InStr(lText, '"status":"success"') || InStr(lText, "[SUCCESS]")) {
                            guiObj.FsmMemory.Delete("LastError")
                            cCount := ""
                            if RegExMatch(lText, '"cards_imported":\s*(\d+)', &cm) {
                                cCount := cm[1]
                            } else if RegExMatch(logContent, '"cards_imported":\s*(\d+)', &cm) {
                                cCount := cm[1]
                            }
                            sText := cCount != "" ? "Imported " cCount " cards to Anki" : "Anki import complete"
                            guiObj.CurrentStatusText := sText
                            UpdateStatus(guiObj, sText)
                            UpdateButtonState(guiObj)
                            break
                        }
                        if (InStr(lText, "ERR_") || InStr(lText, "[ERROR]")) {
                            break
                        }
                    }
                }
            }
        }
    } catch {
    }

    if (updatesEvaluated) {
        return
    }

    FsmDispatch(guiObj, EV_FILE_CHANGED, currentMTime)
}

GuiClose(thisGui) {
    global G_ActiveWindows
    global G_CloseDescendantsOnParentClose
    if (thisGui.HasProp("TimerWorkerWatchdog") && thisGui.TimerWorkerWatchdog) {
        try {
            SetTimer(thisGui.TimerWorkerWatchdog, 0)
            thisGui.TimerWorkerWatchdog := ""
        } catch {
        }
    }
    if (G_CloseDescendantsOnParentClose && thisGui.HasProp("Children") && !(thisGui.HasProp("IsStub") && thisGui.IsStub)) {
        closedHwnds := Map()
        childRecords := []
        for childSessionID in thisGui.Children {
            try {
                normChild := StrLower(StrReplace(childSessionID, "/", "\"))
                childZid := ""
                if RegExMatch(childSessionID, "(\d{14})", &mZid) {
                    childZid := mZid[1]
                }
                for actKey, actHwnd in G_ActiveWindows {
                    if (actHwnd == thisGui.Hwnd || closedHwnds.Has(actHwnd)) {
                        continue
                    }
                    normActKey := StrLower(StrReplace(actKey, "/", "\"))
                    actZid := ""
                    if RegExMatch(actKey, "(\d{14})", &mActZid) {
                        actZid := mActZid[1]
                    }

                    isMatch := false
                    if (actKey == childSessionID || normActKey == normChild) {
                        isMatch := true
                    } else if (InStr(normActKey, normChild . "#") == 1 || InStr(actKey, childSessionID . "#") == 1) {
                        isMatch := true
                    } else if (childZid != "" && actZid != "" && childZid == actZid) {
                        isMatch := true
                    }

                    if (isMatch) {
                        closedHwnds[actHwnd] := true
                        seqNum := 0
                        if RegExMatch(actKey, "#(\d+)$", &mSeq) {
                            seqNum := Integer(mSeq[1])
                        }
                        childRecords.Push({ seq: seqNum, hwnd: actHwnd })
                    }
                }
            } catch {
            }
        }

        ; Sort child records ascending by sequence number (2 -> 3 -> 4...)
        i := 1
        while (i <= childRecords.Length) {
            j := i
            while (j > 1 && childRecords[j - 1].seq > childRecords[j].seq) {
                tmp := childRecords[j - 1]
                childRecords[j - 1] := childRecords[j]
                childRecords[j] := tmp
                j -= 1
            }
            i += 1
        }

        for item in childRecords {
            try {
                if WinExist("ahk_id " item.hwnd) {
                    WinClose("ahk_id " item.hwnd)
                }
            } catch {
            }
        }
    }
    try {
        thisGui.wb.document.parentWindow.commitActiveEdit()
    } catch {
    }
    if (thisGui.HasProp("SessionID") && G_ActiveWindows.Has(thisGui.SessionID)) {
        G_ActiveWindows.Delete(thisGui.SessionID)
    }
    if (thisGui.HasProp("TsvPath") && thisGui.TsvPath != "") {
        updatesDir := RegExReplace(thisGui.TsvPath, "(?i)\.tsv$", ".updates")
        if DirExist(updatesDir) {
            Loop Files, updatesDir "\\*.js"
            {
                try {
                    FileDelete(A_LoopFileFullPath)
                } catch {
                }
            }
        }
    }
    FsmDispatch(thisGui, EV_CLOSE)
    return 1
}

LayoutButtons(thisGui, Width, Height) {
    try {
        thisGui.wvc.Move(0, 0, Width, Height)
    }
}

GuiSize(thisGui, MinMax, Width, Height) {
    if (MinMax == -1)
        return
    LayoutButtons(thisGui, Width, Height)

    try {
        if (MinMax == 1) {
            thisGui.wb.document.body.classList.add("maximized")
        } else {
            thisGui.wb.document.body.classList.remove("maximized")
        }
    } catch {
    }
}

; ===================================================================================
; Hotkey & SmartAction Routing
; ===================================================================================
HandleSmartAction() {
    global G_PressCount, G_CapturedText, G_TapSingleMode, G_TapDoubleMode, G_LaunchInBrowser, G_CurrentLang
    Taps := G_PressCount
    G_PressCount := 0
    if (Trim(G_CurrentLang) == "") {
        TrayTip("Committed language is unavailable. Launch cancelled.", "Kardenwort Error", 16)
        return false
    }

    textMode := G_TapSingleMode
    if (Taps >= 2) {
        textMode := G_TapDoubleMode
    }

    ; Release Alt, Control, and Shift to avoid Modifier Bleed
    KeyWait "Alt"
    KeyWait "Control"
    KeyWait "Shift"

    if (G_LaunchInBrowser == 1 || G_LaunchInBrowser == "1") {
        return LaunchBrowserTab(G_CapturedText, textMode)
    }

    LaunchKardenwortWindow(G_CapturedText, textMode)
    return true
}

TriggerLanguageCapture(lang) {
    global G_CurrentLang
    if (!SetLanguage(lang) || Trim(G_CurrentLang) == "") {
        TrayTip("Failed to switch language to " lang ". Capture cancelled.", "Kardenwort Error", 16)
        return false
    }
    return TriggerSmartAction()
}

#MaxThreadsPerHotkey 2
; Register global hotkey Ctrl+Alt+Shift+F1 (current tray-menu language)
^+!F1::
{
    TriggerSmartAction()
}

; Register global hotkey Ctrl+Alt+Shift+F2 (English)
^+!F2::
{
    TriggerLanguageCapture("en")
}

; Register global hotkey Ctrl+Alt+Shift+F3 (German)
^+!F3::
{
    TriggerLanguageCapture("de")
}
#MaxThreadsPerHotkey 1

TriggerSmartAction() {
    global G_PressCount, G_CapturedText, G_MultiTapTimeout, G_CurrentLang
    if (Trim(G_CurrentLang) == "") {
        TrayTip("Committed language is unavailable. Capture cancelled.", "Kardenwort Error", 16)
        return false
    }
    G_PressCount += 1
    if (G_PressCount == 1) {
        ; Use SmartCopy to securely grab selected text
        if SmartCopy(0.5, true) {
            G_CapturedText := A_Clipboard
            SetTimer(HandleSmartAction, -G_MultiTapTimeout)
            return true
        } else {
            G_PressCount := 0
            TrayTip("No text selected", "Kardenwort", 16)
            return false
        }
    }
    return true
}

; Register GUI hotkeys Ctrl+S and F5 for saving/updating in active Kardenwort windows
#HotIf WinActive("Kardenwort - ahk_class AutoHotkeyGUI")
^s::
F5:: {
    activeHwnd := WinActive("A")
    if (activeHwnd) {
        guiObj := GuiFromHwnd(activeHwnd)
        if (guiObj) {
            if (!guiObj.FsmMemory["IsDirty"] && guiObj.FsmMemory["PendingUpdate"]) {
                OnUpdateClick(guiObj)
            } else {
                OnSaveClick(guiObj)
            }
        }
    }
}
#HotIf

; Dynamic mouse trigger: Left Click held + Middle Click double-tap to cycle language
~LButton & MButton:: {
    if (A_PriorHotkey == "~LButton & MButton" && A_TimeSincePriorHotkey < G_MultiTapTimeout) {
        if CycleLanguage()
            TrayTip("Kardenwort language: " G_CurrentLang, "Kardenwort", 1)
    }
}

GetElementText(el) {
    if (!IsObject(el))
        return ""
    try {
        val := el.innerHTML
        if (val !== "")
            return val
    } catch {
    }
    try {
        val := el.textContent
        if (val !== "")
            return val
    } catch {
    }
    return ""
}

GuiEscape(thisGui) {
    try {
        el := thisGui.wb.document.activeElement
        if (el && el.tagName == "INPUT" && InStr(el.className, "edit-input")) {
            thisGui.wb.document.parentWindow.cancelActiveEdit()
            return
        }
        thisGui.wb.document.parentWindow.clearAllSelectionsAndNotify()
    } catch {
    }
}
#HotIf WinActive("Kardenwort - ahk_class AutoHotkeyGUI")
$Enter::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            el := g.wb.document.activeElement
            if (el && el.tagName == "INPUT" && InStr(el.className, "edit-input")) {
                g.wb.document.parentWindow.commitActiveEdit()
                return
            }
        }
    } catch {
    }
    Send("{Enter}")
}

$Esc::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            el := g.wb.document.activeElement
            if (el && el.tagName == "INPUT" && InStr(el.className, "edit-input")) {
                g.wb.document.parentWindow.cancelActiveEdit()
                return
            }
            try {
                if (g.wb.document.parentWindow.clearMVPBookmarks()) {
                    return
                }
            } catch {
            }
        }
    } catch {
    }
    Send("{Esc}")
}

$F2::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            el := g.wb.document.activeElement
            if (el && el.tagName == "INPUT" && InStr(el.className, "edit-input")) {
                return
            }
            g.wb.document.parentWindow.editFocusedCell()
            return
        }
    } catch {
    }
    Send("{F2}")
}

$F4::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            ToggleSelectableTextMode(g, "", true)
            return
        }
    } catch {
    }
    Send("{F4}")
}

$Delete::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            el := g.wb.document.activeElement
            if (el && el.tagName == "INPUT" && InStr(el.className, "edit-input")) {
                Send("{Delete}")
                return
            }
            OnDeleteClick(g)
            return
        }
    } catch {
    }
    Send("{Delete}")
}

$^a::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            el := g.wb.document.activeElement
            if (el && el.tagName == "INPUT" && InStr(el.className, "edit-input")) {
                g.wb.document.parentWindow.selectAllInActiveEdit()
                return
            }
            ; Select all table rows
            g.wb.document.parentWindow.selectAllRows()
            return
        }
    } catch {
    }
    Send("^a")
}

$^c::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            g.wb.document.parentWindow.copySelection()
            return
        }
    } catch {
    }
    Send("^c")
}

$^z::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            el := g.wb.document.activeElement
            if (el && el.tagName == "INPUT" && InStr(el.className, "edit-input")) {
                Send("^z")
                return
            }
            g.wb.document.parentWindow.undo()
            try {
                if (g.wb.document.parentWindow.isDirty()) {
                    FsmDispatch(g, EV_DIRTY)
                } else {
                    FsmDispatch(g, EV_CLEAN)
                }
            } catch {
            }
            return
        }
    } catch {
    }
    Send("^z")
}

$^y::
{
    activeHwnd := WinActive("A")
    try {
        g := GuiFromHwnd(activeHwnd)
        if (g && g.HasProp("wb")) {
            el := g.wb.document.activeElement
            if (el && el.tagName == "INPUT" && InStr(el.className, "edit-input")) {
                Send("^y")
                return
            }
            g.wb.document.parentWindow.redo()
            try {
                if (g.wb.document.parentWindow.isDirty()) {
                    FsmDispatch(g, EV_DIRTY)
                } else {
                    FsmDispatch(g, EV_CLEAN)
                }
            } catch {
            }
            return
        }
    } catch {
    }
    Send("^y")
}
#HotIf

UpdateStatus(guiObj, text) {
    if (!guiObj.HasOwnProp("StatusLog")) {
        guiObj.StatusLog := []
    }
    timeStr := FormatTime(A_Now, "HH:mm:ss")
    guiObj.StatusLog.InsertAt(1, "[" timeStr "] " text)
    if (guiObj.StatusLog.Length > 15) {
        guiObj.StatusLog.Pop()
    }
    guiObj.CurrentStatusText := text
    try {
        if (guiObj.HasProp("TsvPath") && guiObj.TsvPath != "") {
            SplitPath(guiObj.TsvPath, &fileName)
        } else {
            fileName := ""
        }
    } catch {
        fileName := ""
    }
    try {
        if (fileName != "") {
            guiObj.Title := "Kardenwort - " guiObj.Lang " (" guiObj.TextMode ") - " fileName " - " text
        } else {
            guiObj.Title := "Kardenwort - " guiObj.Lang " (" guiObj.TextMode ") - " text
        }
    } catch {
        ; Ignore if window is destroyed
    }

    if (G_FsmTestMode) {
        return
    }
}

InjectHoverHighlightMvp(guiObj, bookmarksN) {
    try {
        doc := guiObj.wb.document
        if (!doc)
            return

        try {
            doc.parentWindow.__mvpBookmarks := bookmarksN
        } catch {
        }

        if (doc.getElementById("hl-mvp-style"))
            return

        styleEl := doc.createElement("style")
        styleEl.id := "hl-mvp-style"
        styleEl.type := "text/css"

        css := ""
        css .= "body.theme-dark #source-container span.word.hl-mvp-pin,"
        css .= "body.theme-dark #translation-container span.word.hl-mvp-pin,"
        css .= "body.theme-dark #source-container span.word.hl-mvp-hover,"
        css .= "body.theme-dark #translation-container span.word.hl-mvp-hover,"
        css .= "body.theme-white #source-container span.word.hl-mvp-pin,"
        css .= "body.theme-white #translation-container span.word.hl-mvp-pin,"
        css .= "body.theme-white #source-container span.word.hl-mvp-hover,"
        css .= "body.theme-white #translation-container span.word.hl-mvp-hover {"
        css .= "  border: 2px solid #39c5ff !important;"
        css .= "  border-radius: 4px !important;"
        css .= "  margin: -2px !important;"
        css .= "}"
        css .= "body.theme-light #source-container span.word.hl-mvp-pin,"
        css .= "body.theme-light #translation-container span.word.hl-mvp-pin,"
        css .= "body.theme-light #source-container span.word.hl-mvp-hover,"
        css .= "body.theme-light #translation-container span.word.hl-mvp-hover {"
        css .= "  border: 2px solid #0969da !important;"
        css .= "  border-radius: 4px !important;"
        css .= "  margin: -2px !important;"
        css .= "}"

        colorsDark := ["#39d353", "#b78cf7", "#ff9c3a", "#ff79c6", "#f2ca30", "#39c5ff", "#ff7b72", "#a5b4fc"]
        colorsLight := ["#1a7f37", "#8250df", "#bc4c00", "#cf222e", "#b08800", "#0891b2", "#e11d48", "#7c3aed"]
        loop bookmarksN {
            i := A_Index - 1
            colorIdx := Mod(i, 8) + 1
            cDark := colorsDark[colorIdx]
            cLight := colorsLight[colorIdx]

            css .= "body.theme-dark #source-container span.word.hl-mvp-pin-" i ","
            css .= "body.theme-dark #translation-container span.word.hl-mvp-pin-" i ","
            css .= "body.theme-white #source-container span.word.hl-mvp-pin-" i ","
            css .= "body.theme-white #translation-container span.word.hl-mvp-pin-" i " {"
            css .= "  border: 2px solid " cDark " !important;"
            css .= "  border-radius: 4px !important;"
            css .= "  margin: -2px !important;"
            css .= "}"
            css .= "body.theme-light #source-container span.word.hl-mvp-pin-" i ","
            css .= "body.theme-light #translation-container span.word.hl-mvp-pin-" i " {"
            css .= "  border: 2px solid " cLight " !important;"
            css .= "  border-radius: 4px !important;"
            css .= "  margin: -2px !important;"
            css .= "}"
        }
        css .= "#source-container span.word,"
        css .= "#translation-container span.word {"
        css .= "  cursor: pointer;"
        css .= "}"
        css .= "body.theme-dark #translation-container span.word:hover {"
        css .= "  background-color: rgba(255, 255, 255, 0.1);"
        css .= "  border-radius: 4px;"
        css .= "}"
        css .= "#source-container span.word,"
        css .= "#source-container span.word * {"
        css .= "  border: none !important;"
        css .= "  outline: none !important;"
        css .= "  font-family: inherit !important;"
        css .= "  font-size: inherit !important;"
        css .= "  font-weight: inherit !important;"
        css .= "}"
        css .= "body.theme-light #translation-container span.word:hover,"
        css .= "body.theme-white #translation-container span.word:hover {"
        css .= "  background-color: rgba(0, 0, 0, 0.06);"
        css .= "  border-radius: 4px;"
        css .= "}"
        css .= "body.text-selection-mode-active .source-text,"
        css .= "body.text-selection-mode-active .source-text *,"
        css .= "body.text-selection-mode-active #source-container,"
        css .= "body.text-selection-mode-active #source-container *,"
        css .= "body.text-selection-mode-active #translation-container,"
        css .= "body.text-selection-mode-active #translation-container *,"
        css .= "body.text-selection-mode-active #lemma-table,"
        css .= "body.text-selection-mode-active #lemma-table *,"
        css .= "body.text-selection-mode-active #lemma-table td,"
        css .= "body.text-selection-mode-active #lemma-table th {"
        css .= "  -webkit-user-select: text !important;"
        css .= "  -moz-user-select: text !important;"
        css .= "  -ms-user-select: text !important;"
        css .= "  user-select: text !important;"
        css .= "  cursor: text !important;"
        css .= "}"
        css .= "body.text-selection-mode-active #lemma-table tr:hover td {"
        css .= "  background: transparent !important;"
        css .= "}"
        css .= "body.text-selection-mode-active #lemma-table tr.selected td {"
        css .= "  background: transparent !important;"
        css .= "  color: inherit !important;"
        css .= "}"
        css .= "body.text-selection-mode-active span.word,"
        css .= "body.text-selection-mode-active span.token,"
        css .= "body.text-selection-mode-active #source-container span.word,"
        css .= "body.text-selection-mode-active #translation-container span.word,"
        css .= "body.text-selection-mode-active #source-container span.token,"
        css .= "body.text-selection-mode-active #translation-container span.token {"
        css .= "  cursor: text !important;"
        css .= "  background-color: transparent !important;"
        css .= "  background: transparent !important;"
        css .= "  color: inherit !important;"
        css .= "  border: none !important;"
        css .= "  outline: none !important;"
        css .= "  padding: 0 !important;"
        css .= "  margin: 0 !important;"
        css .= "  text-decoration: none !important;"
        css .= "  border-radius: 0 !important;"
        css .= "  box-shadow: none !important;"
        css .= "}"
        css .= "body.text-selection-mode-active span.word:hover,"
        css .= "body.text-selection-mode-active #translation-container span.word:hover {"
        css .= "  background-color: transparent !important;"
        css .= "}"

        try {
            styleEl.appendChild(doc.createTextNode(css))
        } catch {
            try {
                styleEl.text := css
            } catch {
                try {
                    styleEl.styleSheet.cssText := css
                } catch {
                }
            }
        }

        try {
            doc.head.appendChild(styleEl)
        } catch {
            doc.body.appendChild(styleEl)
        }

        scriptEl := doc.createElement("script")
        scriptEl.id := "hl-mvp-script"
        scriptEl.type := "text/javascript"
        scriptEl.setAttribute("data-bookmarks", bookmarksN)
        scriptEl.setAttribute("data-rainbow", G_HoverHighlightMvpRainbow)

        js := ""
        js .= "(function() {"
        js .= "  try {"
        js .= "  function addEvent(el, type, fn) {"
        js .= "    if (el.addEventListener) el.addEventListener(type, fn, false);"
        js .= "    else if (el.attachEvent) el.attachEvent('on' + type, fn);"
        js .= "    else el['on' + type] = fn;"
        js .= "  }"
        js .= "  function addClass(el, name) {"
        js .= "    try { if (el && el.classList) el.classList.add(name); } catch(e) {}"
        js .= "  }"
        js .= "  function removeClass(el, name) {"
        js .= "    try { if (el && el.classList) el.classList.remove(name); } catch(e) {}"
        js .= "  }"
        js .= "  function isAttached(el) {"
        js .= "    while (el) {"
        js .= "      if (el === document.documentElement) return true;"
        js .= "      el = el.parentNode;"
        js .= "    }"
        js .= "    return false;"
        js .= "  }"
        js .= "  function escapeHtml(str) {"
        js .= "    if (!str) return '';"
        js .= "    return str"
        js .= "      .replace(new RegExp(String.fromCharCode(38), 'g'), '&amp;')"
        js .= "      .replace(new RegExp(String.fromCharCode(60), 'g'), '&lt;')"
        js .= "      .replace(new RegExp(String.fromCharCode(62), 'g'), '&gt;')"
        js .= "      .replace(new RegExp(String.fromCharCode(34), 'g'), '&quot;')"
        js .= "      .replace(new RegExp(String.fromCharCode(39), 'g'), '&#039;');"
        js .= "  }"
        js .= "  var bookmarks = [];"
        js .= "  var sourceSpansArray = [];"
        js .= "  var transSpansArray = [];"
        js .= "  var N = 3;"
        js .= "  var isIndexBuilt = false;"
        js .= "  var rainbowMode = false;"
        js .= "  var scriptEl = document.getElementById('hl-mvp-script');"
        js .= "  if (scriptEl) {"
        js .= "    var dr = scriptEl.getAttribute('data-rainbow');"
        js .= "    if (dr === '1') rainbowMode = true;"
        js .= "  }"
        js .= "  if (window.__mvpBookmarks) N = parseInt(window.__mvpBookmarks, 10);"
        js .= "  else {"
        js .= "    if (scriptEl) {"
        js .= "      var db = scriptEl.getAttribute('data-bookmarks');"
        js .= "      if (db) N = parseInt(db, 10);"
        js .= "    }"
        js .= "  }"
        js .= "  if (isNaN(N) || N < 1) N = 3;"
        js .= "  function refreshBookmarkClasses() {"
        js .= "    for (var i = 0; i < sourceSpansArray.length; i++) {"
        js .= "      var span = sourceSpansArray[i];"
        js .= "      removeClass(span, 'hl-mvp-pin');"
        js .= "      if (rainbowMode) {"
        js .= "        for (var k = 0; k < N; k++) {"
        js .= "          removeClass(span, 'hl-mvp-pin-' + k);"
        js .= "        }"
        js .= "      }"
        js .= "    }"
        js .= "    for (var j = 0; j < transSpansArray.length; j++) {"
        js .= "      var span = transSpansArray[j];"
        js .= "      removeClass(span, 'hl-mvp-pin');"
        js .= "      if (rainbowMode) {"
        js .= "        for (var k = 0; k < N; k++) {"
        js .= "          removeClass(span, 'hl-mvp-pin-' + k);"
        js .= "        }"
        js .= "      }"
        js .= "    }"
        js .= "    for (var m = 0; m < bookmarks.length; m++) {"
        js .= "      var b = bookmarks[m];"
        js .= "      if (b.srcSpan) {"
        js .= "        addClass(b.srcSpan, 'hl-mvp-pin');"
        js .= "        if (rainbowMode && b.slot !== undefined) {"
        js .= "          addClass(b.srcSpan, 'hl-mvp-pin-' + b.slot);"
        js .= "        }"
        js .= "      }"
        js .= "      if (b.transSpan) {"
        js .= "        addClass(b.transSpan, 'hl-mvp-pin');"
        js .= "        if (rainbowMode && b.slot !== undefined) {"
        js .= "          addClass(b.transSpan, 'hl-mvp-pin-' + b.slot);"
        js .= "        }"
        js .= "      }"
        js .= "    }"
        js .= "  }"
        js .= "  function tokenizeText(text) {"
        js .= "    var rx;"
        js .= "    try {"
        js .= "      rx = new RegExp('([\\p{L}0-9\\x27]+)', 'gu');"
        js .= "    } catch(e) {"
        js .= "      rx = new RegExp('([a-zA-Z0-9\\x27\\u0400-\\u04FF\\u00C0-\\u017F]+)', 'g');"
        js .= "    }"
        js .= "    return text.split(rx);"
        js .= "  }"
        js .= "  function tokenizeTranslation() {"
        js .= "    var tc = document.getElementById('translation-container');"
        js .= "    if (!tc) return;"
        js .= "    var divs = tc.getElementsByTagName('div');"
        js .= "    for (var i = 0; i < divs.length; i++) {"
        js .= "      var div = divs[i];"
        js .= "      var firstChild = div.firstChild;"
        js .=
            "      if (firstChild && firstChild.nodeType === 1 && firstChild.tagName === 'SPAN' && firstChild.classList && firstChild.classList.contains('word')) {"
        js .= "        if (firstChild.classList.contains('hl-mvp')) continue;"
        js .= "        var childSpans = div.getElementsByTagName('span');"
        js .= "        for (var j = 0; j < childSpans.length; j++) {"
        js .= "          var span = childSpans[j];"
        js .= "          if (span.classList && span.classList.contains('word')) {"
        js .= "            addClass(span, 'hl-mvp');"
        js .= "            span.setAttribute('data-line-idx', i);"
        js .= "          }"
        js .= "        }"
        js .= "      } else {"
        js .= "        var text = div.textContent || div.innerText || '';"
        js .= "        var parts = tokenizeText(text);"
        js .= "        var html = '';"
        js .= "        for (var k = 0; k < parts.length; k++) {"
        js .= "          var part = parts[k];"
        js .= "          if (!part) continue;"
        js .= "          if (k % 2 === 1) {"
        js .= "            var lc = part.toLowerCase();"
        js .=
            "            html += '<span class=`"word hl-mvp`" data-lower-clean=`"' + escapeHtml(lc) + '`" data-line-idx=`"' + i + '`">' + escapeHtml(part) + '</span>';"
        js .= "          } else {"
        js .= "            html += escapeHtml(part);"
        js .= "          }"
        js .= "        }"
        js .= "        div.innerHTML = html;"
        js .= "      }"
        js .= "    }"
        js .= "  }"
        js .= "  function buildLcIndex() {"
        js .= "    sourceSpansArray = [];"
        js .= "    transSpansArray = [];"
        js .= "    var sc = document.getElementById('source-container');"
        js .= "    if (sc) {"
        js .= "      var srcSpans = sc.getElementsByTagName('span');"
        js .= "      if (srcSpans.length > 0) isIndexBuilt = true;"
        js .= "      for (var i = 0; i < srcSpans.length; i++) {"
        js .= "        var span = srcSpans[i];"
        js .= "        if (span.classList && span.classList.contains('word')) {"
        js .= "          span.setAttribute('data-mvp-idx', sourceSpansArray.length);"
        js .= "          span.setAttribute('data-mvp-type', 'source');"
        js .= "          sourceSpansArray.push(span);"
        js .= "        }"
        js .= "      }"
        js .= "    }"
        js .= "    var tc = document.getElementById('translation-container');"
        js .= "    if (tc) {"
        js .= "      var transSpans = tc.getElementsByTagName('span');"
        js .= "      for (var j = 0; j < transSpans.length; j++) {"
        js .= "        var span = transSpans[j];"
        js .= "        if (span.classList && span.classList.contains('hl-mvp')) {"
        js .= "          span.setAttribute('data-mvp-idx', transSpansArray.length);"
        js .= "          span.setAttribute('data-mvp-type', 'trans');"
        js .= "          transSpansArray.push(span);"
        js .= "        }"
        js .= "      }"
        js .= "    }"
        js .= "  }"
        js .= "  function getTargetIdx(idx, isSource) {"
        js .= "    var sourceArray = isSource ? sourceSpansArray : transSpansArray;"
        js .= "    var targetArray = isSource ? transSpansArray : sourceSpansArray;"
        js .= "    var span = sourceArray[idx];"
        js .= "    var lineIdx = span.getAttribute('data-line-idx');"
        js .= "    if (!lineIdx) return -1;"
        js .= "    var sourceLineSpans = [];"
        js .= "    var sourcePos = 0;"
        js .= "    for (var i = 0; i < sourceArray.length; i++) {"
        js .= "      if (sourceArray[i].getAttribute('data-line-idx') === lineIdx) {"
        js .= "        sourceLineSpans.push(i);"
        js .= "        if (i === idx) sourcePos = sourceLineSpans.length - 1;"
        js .= "      }"
        js .= "    }"
        js .= "    var targetLineSpans = [];"
        js .= "    for (var j = 0; j < targetArray.length; j++) {"
        js .= "      if (targetArray[j].getAttribute('data-line-idx') === lineIdx) {"
        js .= "        targetLineSpans.push(j);"
        js .= "      }"
        js .= "    }"
        js .= "    if (targetLineSpans.length === 0) return -1;"
        js .= "    if (sourceLineSpans.length <= 1 || targetLineSpans.length <= 1) return targetLineSpans[0];"
        js .= "    var ratio = sourcePos / (sourceLineSpans.length - 1);"
        js .= "    var targetPos = Math.round(ratio * (targetLineSpans.length - 1));"
        js .= "    return targetLineSpans[targetPos];"
        js .= "  }"
        js .= "  function wireEvents() {"
        js .= "    var ensureIndex = function() {"
        js .= "      if (!isIndexBuilt) buildLcIndex();"
        js .= "    };"
        js .= "    var handleMouseOver = function() {"
        js .= "      if (window.__selectableTextMode) return;"
        js .= "      ensureIndex();"
        js .= "      var idxStr = this.getAttribute('data-mvp-idx');"
        js .= "      if (idxStr !== null && idxStr !== '') {"
        js .= "        var idx = parseInt(idxStr, 10);"
        js .= "        var isSource = (this.getAttribute('data-mvp-type') === 'source');"
        js .= "        var targetIdx = getTargetIdx(idx, isSource);"
        js .= "        var targetSpan = isSource ? transSpansArray[targetIdx] : sourceSpansArray[targetIdx];"
        js .= "        if (targetSpan) {"
        js .= "          addClass(targetSpan, 'hl-mvp-hover');"
        js .= "        }"
        js .= "      }"
        js .= "    };"
        js .= "    var handleMouseOut = function() {"
        js .= "      if (window.__selectableTextMode) return;"
        js .= "      ensureIndex();"
        js .= "      var idxStr = this.getAttribute('data-mvp-idx');"
        js .= "      if (idxStr !== null && idxStr !== '') {"
        js .= "        var idx = parseInt(idxStr, 10);"
        js .= "        var isSource = (this.getAttribute('data-mvp-type') === 'source');"
        js .= "        var targetIdx = getTargetIdx(idx, isSource);"
        js .= "        var targetSpan = isSource ? transSpansArray[targetIdx] : sourceSpansArray[targetIdx];"
        js .= "        if (targetSpan && !targetSpan.classList.contains('hl-mvp-pin')) {"
        js .= "          removeClass(targetSpan, 'hl-mvp-hover');"
        js .= "        }"
        js .= "      }"
        js .= "    };"
        js .= "    var handleClick = function(e) {"
        js .= "      if (window.__selectableTextMode) return;"
        js .= "      ensureIndex();"
        js .= "      e = e || window.event;"
        js .= "      var btn = (e.button !== undefined) ? e.button : e.which;"
        js .= "      if (btn !== 0 && btn !== 1) return;"
        js .= "      var idxStr = this.getAttribute('data-mvp-idx');"
        js .= "      if (idxStr === null || idxStr === '') return;"
        js .= "      var idx = parseInt(idxStr, 10);"
        js .= "      var isSource = (this.getAttribute('data-mvp-type') === 'source');"
        js .= "      var bKey = (isSource ? 's' : 't') + idxStr;"
        js .= "      var bIdx = -1;"
        js .= "      for (var i = 0; i < bookmarks.length; i++) {"
        js .= "        if (bookmarks[i].srcSpan === this || bookmarks[i].transSpan === this) { bIdx = i; break; }"
        js .= "      }"
        js .= "      var targetIdx = getTargetIdx(idx, isSource);"
        js .= "      var srcSpan = isSource ? sourceSpansArray[idx] : sourceSpansArray[targetIdx];"
        js .= "      var transSpan = isSource ? transSpansArray[targetIdx] : transSpansArray[idx];"
        js .= "      if (bIdx !== -1) {"
        js .= "        var entry = bookmarks[bIdx];"
        js .= "        if (entry.srcSpan) removeClass(entry.srcSpan, 'hl-mvp-hover');"
        js .= "        if (entry.transSpan) removeClass(entry.transSpan, 'hl-mvp-hover');"
        js .= "        bookmarks.splice(bIdx, 1);"
        js .= "      } else {"
        js .= "        while (bookmarks.length >= N) {"
        js .= "          var oldest = bookmarks.shift();"
        js .= "          if (oldest.srcSpan) removeClass(oldest.srcSpan, 'hl-mvp-hover');"
        js .= "          if (oldest.transSpan) removeClass(oldest.transSpan, 'hl-mvp-hover');"
        js .= "        }"
        js .= "        var slot = 0;"
        js .= "        if (rainbowMode) {"
        js .= "          var usedSlots = {};"
        js .= "          for (var i = 0; i < bookmarks.length; i++) {"
        js .= "            if (bookmarks[i].slot !== undefined) {"
        js .= "              usedSlots[bookmarks[i].slot] = true;"
        js .= "            }"
        js .= "          }"
        js .= "          for (var s = 0; s < N; s++) {"
        js .= "            if (!usedSlots[s]) {"
        js .= "              slot = s;"
        js .= "              break;"
        js .= "            }"
        js .= "          }"
        js .= "        }"
        js .= "        bookmarks.push({ idx: bKey, srcSpan: srcSpan, transSpan: transSpan, slot: slot });"
        js .= "      }"
        js .= "      refreshBookmarkClasses();"
        js .= "    };"
        js .= "    var handleSelectStart = function(e) {"
        js .= "      if (window.__selectableTextMode) return true;"
        js .= "      e = e || window.event;"
        js .= "      if (e.preventDefault) e.preventDefault();"
        js .= "      if (e.returnValue !== undefined) e.returnValue = false;"
        js .= "      return false;"
        js .= "    };"
        js .= "    var sc = document.getElementById('source-container');"
        js .= "    if (sc) {"
        js .= "      var srcSpans = sc.getElementsByTagName('span');"
        js .= "      for (var i = 0; i < srcSpans.length; i++) {"
        js .= "        var span = srcSpans[i];"
        js .= "        if (span.classList && span.classList.contains('word')) {"
        js .= "          if (span.getAttribute('data-mvp-wired')) continue;"
        js .= "          span.setAttribute('data-mvp-wired', '1');"
        js .= "          addEvent(span, 'mouseover', handleMouseOver);"
        js .= "          addEvent(span, 'mouseout', handleMouseOut);"
        js .= "          addEvent(span, 'click', handleClick);"
        js .= "          addEvent(span, 'selectstart', handleSelectStart);"
        js .= "        }"
        js .= "      }"
        js .= "    }"
        js .= "    var tc = document.getElementById('translation-container');"
        js .= "    if (tc) {"
        js .= "      var transSpans = tc.getElementsByTagName('span');"
        js .= "      for (var j = 0; j < transSpans.length; j++) {"
        js .= "        var span = transSpans[j];"
        js .= "        if (span.classList && span.classList.contains('hl-mvp')) {"
        js .= "          if (span.getAttribute('data-mvp-wired')) continue;"
        js .= "          span.setAttribute('data-mvp-wired', '1');"
        js .= "          addEvent(span, 'mouseover', handleMouseOver);"
        js .= "          addEvent(span, 'mouseout', handleMouseOut);"
        js .= "          addEvent(span, 'click', handleClick);"
        js .= "          addEvent(span, 'selectstart', handleSelectStart);"
        js .= "        }"
        js .= "      }"
        js .= "    }"
        js .= "  }"
        js .= "  window.clearMVPBookmarks = function() {"
        js .= "    var cleared = false;"
        js .= "    if (bookmarks && bookmarks.length > 0) {"
        js .= "      cleared = true;"
        js .= "      for (var i = 0; i < bookmarks.length; i++) {"
        js .= "        var entry = bookmarks[i];"
        js .= "        try {"
        js .= "          if (entry.srcSpan && isAttached(entry.srcSpan)) {"
        js .= "            removeClass(entry.srcSpan, 'hl-mvp-hover');"
        js .= "          }"
        js .= "        } catch(e) {}"
        js .= "        try {"
        js .= "          if (entry.transSpan && isAttached(entry.transSpan)) {"
        js .= "            removeClass(entry.transSpan, 'hl-mvp-hover');"
        js .= "          }"
        js .= "        } catch(e) {}"
        js .= "      }"
        js .= "      bookmarks = [];"
        js .= "      refreshBookmarkClasses();"
        js .= "    }"
        js .= "    if (cleared) document.body.className = document.body.className;"
        js .= "    return cleared;"
        js .= "  };"
        js .= "  window.getBookmarkIndices = function() {"
        js .= "    var indices = [];"
        js .= "    if (bookmarks) {"
        js .= "      for (var i = 0; i < bookmarks.length; i++) {"
        js .= "        indices.push(bookmarks[i].idx);"
        js .= "      }"
        js .= "    }"
        js .= "    return indices.join(',');"
        js .= "  };"
        js .= "  window.restoreBookmarksByIndices = function(indicesStr) {"
        js .= "    bookmarks = [];"
        js .= "    if (!indicesStr) {"
        js .= "      refreshBookmarkClasses();"
        js .= "      return;"
        js .= "    }"
        js .= "    var indices = indicesStr.split(',');"
        js .= "    if (!isIndexBuilt) buildLcIndex();"
        js .= "    for (var i = 0; i < indices.length; i++) {"
        js .= "      var bKey = indices[i];"
        js .= "      if (bKey === '') continue;"
        js .= "      var prefix = bKey.charAt(0);"
        js .= "      var idx, isSource;"
        js .= "      if (prefix === 's' || prefix === 't') {"
        js .= "        idx = parseInt(bKey.substring(1), 10);"
        js .= "        isSource = (prefix === 's');"
        js .= "      } else {"
        js .= "        idx = parseInt(bKey, 10);"
        js .= "        isSource = true;"
        js .= "      }"
        js .= "      var targetIdx = getTargetIdx(idx, isSource);"
        js .= "      var srcSpan = isSource ? sourceSpansArray[idx] : sourceSpansArray[targetIdx];"
        js .= "      var transSpan = isSource ? transSpansArray[targetIdx] : transSpansArray[idx];"
        js .= "      var slot = 0;"
        js .= "      if (rainbowMode) {"
        js .= "        var usedSlots = {};"
        js .= "        for (var m = 0; m < bookmarks.length; m++) {"
        js .= "          if (bookmarks[m].slot !== undefined) {"
        js .= "            usedSlots[bookmarks[m].slot] = true;"
        js .= "          }"
        js .= "        }"
        js .= "        for (var s = 0; s < N; s++) {"
        js .= "          if (!usedSlots[s]) {"
        js .= "            slot = s;"
        js .= "            break;"
        js .= "          }"
        js .= "        }"
        js .= "      }"
        js .= "      bookmarks.push({ idx: bKey, srcSpan: srcSpan, transSpan: transSpan, slot: slot });"
        js .= "    }"
        js .= "    refreshBookmarkClasses();"
        js .= "  };"
        js .= "  addEvent(document, 'keydown', function(e) {"
        js .= "    e = e || window.event;"
        js .= "    var code = e.keyCode || e.which;"
        js .= "    if (code === 27 || e.key === 'Escape') {"
        js .= "      window.clearMVPBookmarks();"
        js .= "    }"
        js .= "  });"
        js .= "  window.setSelectableTextMode = function(active) {"
        js .= "    window.__selectableTextMode = !!active;"
        js .= "    if (active) {"
        js .= "      addClass(document.body, 'text-selection-mode-active');"
        js .= "    } else {"
        js .= "      removeClass(document.body, 'text-selection-mode-active');"
        js .= "    }"
        js .= "    document.body.className = document.body.className;"
        js .= "  };"
        js .= "  window.setSelectableTextMode(" (guiObj.selectableTextMode ? "true" : "false") ");"
        js .= "  setTimeout(function() {"
        js .= "    window.rebindMVPBookmarks = function() {"
        js .= "      tokenizeTranslation();"
        js .= "      buildLcIndex();"
        js .= "      wireEvents();"
        js .= "    };"
        js .= "    window.rebindMVPBookmarks();"
        js .= "  }, 50);"
        js .= "  } catch(err) {"
        js .= "    if (window.ahkCall) {"
        js .= "      window.ahkCall('JS_Error', err.name + ': ' + err.message + ' at ' + (err.stack || 'no stack'));"
        js .= "    } else {"
        js .= "      alert('JS Error: ' + err.message);"
        js .= "    }"
        js .= "  }"
        js .= "})();"

        scriptEl.text := js
        doc.body.appendChild(scriptEl)
    } catch Any as e {
        if (IsSet(G_FsmTestMode) && G_FsmTestMode) {
            FileAppend("ERROR: Injection failed: " e.Message " at line " e.Line " in " e.File "`n", "test_results.txt")
            return
        }
        KardenMsgBox("Injection failed: " e.Message "`nLine: " e.Line "`nFile: " e.File, "Kardenwort Error", 16)
    }
}

; ===================================================================================
; Window Sequence Numbering for Cascade Launches
; ===================================================================================
GetSequenceNumber() {
    local hMutex := DllCall("CreateMutex", "Ptr", 0, "Int", 0, "Str", "KardenwortWindowMutex", "Ptr")
    DllCall("WaitForSingleObject", "Ptr", hMutex, "UInt", 5000)

    local count := RegRead("HKEY_CURRENT_USER\Software\Kardenwort", "WindowCount", 0)
    local lastTime := RegRead("HKEY_CURRENT_USER\Software\Kardenwort", "LastLaunchTime", 0)

    ; If last launch was more than 5 seconds ago, and no windows exist, reset to 1
    local hwnds := WinGetList("ahk_class AutoHotkeyGUI ahk_pid " ProcessExist())
    local actualCount := 0
    for index, hwnd in hwnds {
        try {
            if InStr(WinGetTitle("ahk_id " hwnd), "Kardenwort - ")
                actualCount++
        }
    }

    if (actualCount == 0) {
        count := 0
    }

    count++
    if (count > 20)
        count := 20

    RegWrite(count, "REG_DWORD", "HKEY_CURRENT_USER\Software\Kardenwort", "WindowCount")
    RegWrite(A_TickCount, "REG_DWORD", "HKEY_CURRENT_USER\Software\Kardenwort", "LastLaunchTime")

    DllCall("ReleaseMutex", "Ptr", hMutex)
    DllCall("CloseHandle", "Ptr", hMutex)

    return count
}

; ===================================================================================
; Custom GUI MsgBox Replacement
; ===================================================================================
KardenMsgBox(Text, Title := "Kardenwort", Options := "") {
    local result := "OK"
    local ownerOpt := ""
    if (IsSet(MyGui)) {
        try {
            if (MyGui.Hwnd)
                ownerOpt := " +Owner" . MyGui.Hwnd
        } catch {
            ownerOpt := ""
        }
    }
    local mGui := Gui("+AlwaysOnTop -MinimizeBox -MaximizeBox" . ownerOpt, Title)

    if (IsSet(G_GuiBgColor))
        mGui.BackColor := G_GuiBgColor
    if (IsSet(G_DwmDark))
        DllCall("dwmapi\DwmSetWindowAttribute", "Ptr", mGui.Hwnd, "UInt", 20, "Ptr*", G_DwmDark, "UInt", 4)

    local textColor := IsSet(G_GuiTextColor) ? G_GuiTextColor : ""

    mGui.OnEvent("Escape", (*) => Close("Cancel"))
    mGui.OnEvent("Close", (*) => Close("Cancel"))

    ; Parse options
    local hasYesNoCancel := InStr(String(Options), "YesNoCancel")

    ; Fixed dimensions to unify size
    local boxW := hasYesNoCancel ? 380 : 350
    local boxH := hasYesNoCancel ? 160 : 140

    mGui.MarginX := 20
    mGui.MarginY := 20

    ; Add a text control with Center and Wrap
    mGui.Add("Text", "w" . (boxW - 40) . " h" . (boxH - 70) . " Center " . textColor, Text)

    local btnW := 80
    local btnH := 30
    local btnY := boxH - 45

    local btnOpts := "Center +Border +0x200 " . textColor

    if (hasYesNoCancel) {
        local spacing := 10
        local totalW := (btnW * 3) + (spacing * 2)
        local startX := (boxW - totalW) / 2

        mGui.Add("Text", "x" . startX . " y" . btnY . " w" . btnW . " h" . btnH . " " . btnOpts, "Yes").OnEvent("Click",
            (*) => Close("Yes"))
        mGui.Add("Text", "x" . (startX + btnW + spacing) . " y" . btnY . " w" . btnW . " h" . btnH . " " . btnOpts,
        "No").OnEvent("Click", (*) => Close("No"))
        mGui.Add("Text", "x" . (startX + (btnW + spacing) * 2) . " y" . btnY . " w" . btnW . " h" . btnH . " " .
        btnOpts, "Cancel").OnEvent("Click", (*) => Close("Cancel"))
    } else {
        local startX := (boxW - btnW) / 2
        mGui.Add("Text", "x" . startX . " y" . btnY . " w" . btnW . " h" . btnH . " " . btnOpts, "OK").OnEvent("Click",
            (*) => Close("OK"))
    }

    Close(res) {
        result := res
        mGui.Destroy()
    }

    mGui.Show("w" . boxW . " h" . boxH)
    WinWaitClose(mGui)
    return result
}
