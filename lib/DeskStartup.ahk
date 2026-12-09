; Own one asynchronous, read-only preference request until startup resolves.
class DeskStartup {
    FormatHost(host) {
        if (InStr(host, ":") && !InStr(host, "["))
            return "[" host "]"
        return host
    }

    __New(host, port, token, timeoutMs, pollMs, onReady := 0) {
        if (timeoutMs < 100 || pollMs < 10 || pollMs > timeoutMs)
            throw ValueError("Invalid controller readiness timing")
        this.url := "http://" this.FormatHost(host) ":" port "/api/v1/config"
        this.token := token
        this.timeoutMs := timeoutMs
        this.pollMs := pollMs
        this.phase := "stopped"
        this.gen := 0
        this.request := 0
        this.requestGen := 0
        this.timer := 0
        this.readyTimer := 0
        this.onReady := onReady
    }

    Start() {
        this.Stop()
        this.gen += 1
        this.timer := ObjBindMethod(this, "Poll")
        this.phase := "waiting"
        this.deadline := DllCall("GetTickCount64", "UInt64") + this.timeoutMs
        this.Project("Waiting for committed preferences")
        SetTimer(this.timer, this.pollMs)
        this.Poll()
    }

    Stop() {
        this.gen += 1
        this.phase := "stopped"
        if IsObject(this.timer)
            SetTimer(this.timer, 0)
        if IsObject(this.readyTimer)
            SetTimer(this.readyTimer, 0)
        this.timer := 0
        this.readyTimer := 0
        this.AbortRequest()
    }

    AbortRequest() {
        request := this.request
        this.request := 0
        if !IsObject(request)
            return
        try request.Abort()
        catch as err
            OutputDebug("Desk startup request cancellation: " err.Message)
    }

    Poll() {
        ; No blocking Send/Wait: protect the state/projection from timer interruption.
        prior := A_IsCritical
        Critical
        try this.PollCurrent()
        finally Critical(prior ? prior : "Off")
    }

    PollCurrent() {
        if this.phase != "waiting"
            return
        if DllCall("GetTickCount64", "UInt64") >= this.deadline {
            this.Fail("Preferences unavailable (startup deadline)")
            return
        }
        if !IsObject(this.request) {
            try {
                this.BeginRequest()
            } catch as err {
                OutputDebug("Desk startup BeginRequest error: " err.Message)
                this.AbortRequest()
            }
            return
        }
        try complete := this.request.WaitForResponse(0)
        catch as err {
            ; Connection refusal during controller boot is transient until deadline.
            this.AbortRequest()
            return
        }
        if complete
            this.Receive()
    }

    BeginRequest() {
        remaining := this.deadline - DllCall("GetTickCount64", "UInt64")
        recvTimeout := Max(1000, Min(5000, remaining))
        request := ComObject("WinHttp.WinHttpRequest.5.1")
        this.request := request
        this.requestGen := this.gen
        request.Open("GET", this.url, true)
        request.SetTimeouts(500, 500, 1000, recvTimeout)
        if this.token != ""
            request.SetRequestHeader("X-API-Token", this.token)
        request.Send()
    }

    ReadResponse(request) {
        try {
            return { ok: true, status: request.Status, body: request.ResponseText }
        } catch as err {
            OutputDebug("Desk startup Receive COM error: " err.Message)
            return { ok: false, status: 0, body: "" }
        }
    }

    ApplyReady() {
        try {
            this.Project("Running")
            this.phase := "ready"
            if IsObject(this.onReady) {
                this.readyTimer := ObjBindMethod(this, "NotifyReady")
                SetTimer(this.readyTimer, -1)
            }
        } catch as err {
            OutputDebug("Desk startup tray projection error: " err.Message)
            this.Stop()
            this.phase := "failed"
            global G_ServerStatus := "Tray projection failed"
            try UpdateTrayMenu()
        }
    }

    Receive() {
        request := this.request
        reqGen := this.requestGen
        this.request := 0
        if (reqGen != this.gen || this.phase != "waiting")
            return
        resp := this.ReadResponse(request)
        if !resp.ok || resp.status == 503
            return
        if resp.status != 200 {
            this.Fail("Preferences unavailable (HTTP " resp.status ")")
            return
        }
        if !LoadCommittedPreferences(resp.body) {
            this.Fail("Preferences unavailable (invalid snapshot)")
            return
        }
        SetTimer(this.timer, 0)
        this.timer := 0
        this.ApplyReady()
    }

    Fail(message) {
        this.Stop()
        this.phase := "failed"
        try this.Project(message)
        catch as err
            OutputDebug("Desk startup failure projection error: " err.Message)
    }

    NotifyReady() {
        this.readyTimer := 0
        if this.phase == "ready"
            this.onReady.Call()
    }

    Project(message) {
        global G_ServerStatus
        G_ServerStatus := message
        UpdateTrayMenu()
        UpdateTrayIcon()
    }
}
