function widget:GetInfo()
    return {
        name      = "Resource Forecast",
        desc      = "Live metal/energy stall warning + build-queue preview",
        author    = "Armis71 + Claude",
        date      = "2026",
        license   = "GPLv2",
        layer     = 0,
        enabled   = true,
        drawScreen = true,
    }
end
local fontSize = 15
local windowW = 360
local windowH = 300
local scanIntervalFrames = 15
local epsilon = 1e-6
local URGENT_SECS  = 10
local WARN_SECS     = 30
local WATCH_SECS    = 60
local metalIconPath  = "LuaUI/Images/BAR_metal.png"
local energyIconPath = "LuaUI/Images/BAR_energy.png"
local savedX = Spring.GetConfigFloat("eco_preview_window_x", 1400)
local savedY = Spring.GetConfigFloat("eco_preview_window_y", 400)
local box = {
    x1 = savedX,
    y1 = savedY,
    x2 = savedX + windowW,
    y2 = savedY + windowH,
}
local dragging = false
local dragOffsetX = 0
local dragOffsetY = 0
local sectionsCollapsed = Spring.GetConfigInt("eco_preview_sections_collapsed", 0) == 1
local compactMode = Spring.GetConfigInt("eco_preview_compact", 1) == 1
local COMPACT_W = 250
local function ToggleSize()
    compactMode = not compactMode
    Spring.SetConfigInt("eco_preview_compact", compactMode and 1 or 0)
    box.x2 = box.x1 + (compactMode and COMPACT_W or windowW)
    Spring.Echo("[Resource Forecast] Size: " .. (compactMode and "compact" or "normal"))
end
local toggleRects = {
    sections = { x1 = 0, y1 = 0, x2 = 0, y2 = 0 },
    size     = { x1 = 0, y1 = 0, x2 = 0, y2 = 0 },
}
local function PointInRect(mx, my, r)
    return mx >= r.x1 and mx <= r.x2 and my >= r.y1 and my <= r.y2
end
WG.EcoPreview_UIVisible = true
WG.EcoPreview_ToggleUI = function()
    WG.EcoPreview_UIVisible = not WG.EcoPreview_UIVisible
end
local res = {
    metal  = { stock = 0, cap = 0, pull = 0, income = 0, expense = 0, net = 0 },
    energy = { stock = 0, cap = 0, pull = 0, income = 0, expense = 0, net = 0 },
}
local buildingEntries = {}
local buildingMetalTotal = 0
local buildingEnergyTotal = 0
local queuedEntries = {}
local queuedMetalTotal = 0
local queuedEnergyTotal = 0
local buildPreview = { active = false, label = nil, mRate = 0, eRate = 0 }
local function ScanResources()
    local teamID = Spring.GetMyTeamID()
    local curM, capM, pullM, incM, expM = Spring.GetTeamResources(teamID, "metal")
    res.metal.stock   = curM or 0
    res.metal.cap     = capM or 0
    res.metal.pull    = pullM or 0
    res.metal.income  = incM or 0
    res.metal.expense = expM or 0
    res.metal.net     = (incM or 0) - (expM or 0)
    local curE, capE, pullE, incE, expE = Spring.GetTeamResources(teamID, "energy")
    res.energy.stock   = curE or 0
    res.energy.cap     = capE or 0
    res.energy.pull    = pullE or 0
    res.energy.income  = incE or 0
    res.energy.expense = expE or 0
    res.energy.net     = (incE or 0) - (expE or 0)
end
local STABLE_BAND_FRACTION = 0.05
local STABLE_BAND_FLOOR = 2
local function ComputeForecast(r)
    local net = r.net
    local band = math.max(STABLE_BAND_FLOOR, (r.income or 0) * STABLE_BAND_FRACTION)
    if net < -band then
        if r.stock <= 0 then
            return "stall", 0
        end
        return "stall", r.stock / (-net)
    elseif net > band then
        if r.cap and r.cap > 0 and r.stock < r.cap then
            return "filling", (r.cap - r.stock) / net
        end
        return "wasting", nil
    end
    return "stable", nil
end
local QUEUE_SCAN_DEPTH = 24
local function UnitLabel(ud)
    if ud.translatedHumanName and ud.translatedHumanName ~= "" then
        return ud.translatedHumanName
    end
    if ud.humanName and ud.humanName ~= "" then
        return ud.humanName
    end
    return ud.name or "Unknown"
end
local function ScanQueuedBuilds()
    for i = #queuedEntries, 1, -1 do queuedEntries[i] = nil end
    for i = #buildingEntries, 1, -1 do buildingEntries[i] = nil end
    queuedMetalTotal = 0
    queuedEnergyTotal = 0
    buildingMetalTotal = 0
    buildingEnergyTotal = 0
    local queuedByLabel = {}
    local queuedOrder = {}
    local seenBuildSites = {}
    local buildingByLabel = {}
    local buildingOrder = {}
    local unitBuildee = {}
    local buildeeBuildPower = {}
    local buildeeDefID = {}
    local teamID = Spring.GetMyTeamID()
    local units = Spring.GetTeamUnits(teamID)
    for i = 1, #units do
        local unitID = units[i]
        local udid = Spring.GetUnitDefID(unitID)
        local ud = UnitDefs[udid]
        if ud and ud.buildOptions and #ud.buildOptions > 0 then
            local buildeeUnitID = Spring.GetUnitIsBuilding(unitID)
            unitBuildee[unitID] = buildeeUnitID
            if buildeeUnitID then
                local bp = ud.buildSpeed
                if not bp or bp <= 0 then bp = 1 end
                buildeeBuildPower[buildeeUnitID] = (buildeeBuildPower[buildeeUnitID] or 0) + bp
                if not buildeeDefID[buildeeUnitID] then
                    buildeeDefID[buildeeUnitID] = Spring.GetUnitDefID(buildeeUnitID)
                end
            end
        end
    end
    for buildeeUnitID, totalBuildPower in pairs(buildeeBuildPower) do
        local tdef = UnitDefs[buildeeDefID[buildeeUnitID]]
        if tdef then
            local buildTime = tdef.buildTime
            if not buildTime or buildTime <= 0 then buildTime = 1 end
            local mRate = (tdef.metalCost or 0) / buildTime * totalBuildPower
            local eRate = (tdef.energyCost or 0) / buildTime * totalBuildPower
            local label = UnitLabel(tdef)
            local entry = buildingByLabel[label]
            if not entry then
                entry = { label = label, count = 0, mTotal = 0, eTotal = 0 }
                buildingByLabel[label] = entry
                table.insert(buildingOrder, entry)
            end
            entry.count = entry.count + 1
            entry.mTotal = entry.mTotal + mRate
            entry.eTotal = entry.eTotal + eRate
            buildingMetalTotal = buildingMetalTotal + mRate
            buildingEnergyTotal = buildingEnergyTotal + eRate
        end
    end
    for i = 1, #units do
        local unitID = units[i]
        local udid = Spring.GetUnitDefID(unitID)
        local ud = UnitDefs[udid]
        if ud and ud.buildOptions and #ud.buildOptions > 0 then
            local buildeeUnitID = unitBuildee[unitID]
            local activeBuildDefID = buildeeUnitID and buildeeDefID[buildeeUnitID] or nil
            local bp = ud.buildSpeed
            if not bp or bp <= 0 then bp = 1 end
            local cmds = Spring.GetCommandQueue(unitID, QUEUE_SCAN_DEPTH)
            if cmds then
                for cmdIndex, cmd in ipairs(cmds) do
                    if cmd.id and cmd.id < 0 then
                        local targetDefID = -cmd.id
                        local isTheActiveOne = (cmdIndex == 1 and activeBuildDefID and targetDefID == activeBuildDefID)
                        if not isTheActiveOne then
                            local tdef = UnitDefs[targetDefID]
                            if tdef then
                                local dedupKey = nil
                                if cmd.params and cmd.params[1] and cmd.params[3] then
                                    dedupKey = targetDefID .. ":" .. math.floor(cmd.params[1] + 0.5) .. ":" .. math.floor(cmd.params[3] + 0.5)
                                end
                                if not dedupKey or not seenBuildSites[dedupKey] then
                                    if dedupKey then seenBuildSites[dedupKey] = true end
                                    local buildTime = tdef.buildTime
                                    if not buildTime or buildTime <= 0 then buildTime = 1 end
                                    local mRate = (tdef.metalCost or 0) / buildTime * bp
                                    local eRate = (tdef.energyCost or 0) / buildTime * bp
                                    local label = UnitLabel(tdef)
                                    local entry = queuedByLabel[label]
                                    if not entry then
                                        entry = { label = label, count = 0, mTotal = 0, eTotal = 0 }
                                        queuedByLabel[label] = entry
                                        table.insert(queuedOrder, entry)
                                    end
                                    entry.count = entry.count + 1
                                    entry.mTotal = entry.mTotal + mRate
                                    entry.eTotal = entry.eTotal + eRate
                                    queuedMetalTotal = queuedMetalTotal + mRate
                                    queuedEnergyTotal = queuedEnergyTotal + eRate
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    table.sort(buildingOrder, function(a, b) return a.mTotal > b.mTotal end)
    for i, entry in ipairs(buildingOrder) do
        buildingEntries[i] = entry
    end
    table.sort(queuedOrder, function(a, b) return a.mTotal > b.mTotal end)
    for i, entry in ipairs(queuedOrder) do
        queuedEntries[i] = entry
    end
end
local function ScanBuildPreview()
    local _, cmdID = Spring.GetActiveCommand()
    if not cmdID then
        local _, defaultCmdID = Spring.GetDefaultCommand()
        cmdID = defaultCmdID
    end
    if not cmdID or cmdID >= 0 then
        buildPreview.active = false
        return
    end
    local targetDefID = -cmdID
    local tdef = UnitDefs[targetDefID]
    if not tdef then
        buildPreview.active = false
        return
    end
    local buildTime = tdef.buildTime
    if not buildTime or buildTime <= 0 then buildTime = 1 end
    local totalBuildPower = 0
    local selected = Spring.GetSelectedUnits()
    for i = 1, #selected do
        local udid = Spring.GetUnitDefID(selected[i])
        local ud = UnitDefs[udid]
        if ud and ud.isBuilder and ud.buildSpeed then
            totalBuildPower = totalBuildPower + ud.buildSpeed
        end
    end
    if totalBuildPower <= 0 then totalBuildPower = 1 end
    buildPreview.active = true
    buildPreview.label = UnitLabel(tdef)
    buildPreview.mRate = (tdef.metalCost or 0) / buildTime * totalBuildPower
    buildPreview.eRate = (tdef.energyCost or 0) / buildTime * totalBuildPower
end
local function ComputeBuildImpact()
    if not buildPreview.active then return nil end
    local hypoMetal  = { stock = res.metal.stock,  cap = res.metal.cap,  income = res.metal.income,  net = res.metal.income  - (res.metal.expense  + buildPreview.mRate) }
    local hypoEnergy = { stock = res.energy.stock, cap = res.energy.cap, income = res.energy.income, net = res.energy.income - (res.energy.expense + buildPreview.eRate) }
    local statusM, secM = ComputeForecast(hypoMetal)
    local statusE, secE = ComputeForecast(hypoEnergy)
    return {
        label = buildPreview.label,
        mRate = buildPreview.mRate,
        eRate = buildPreview.eRate,
        statusM = statusM, secM = secM,
        statusE = statusE, secE = secE,
    }
end
function widget:GameFrame(f)
    if f % scanIntervalFrames == 0 then
        ScanResources()
        ScanQueuedBuilds()
    end
end
function widget:Initialize()
    ScanResources()
    ScanQueuedBuilds()
    local function CenterWindow()
        local curVsx, curVsy = Spring.GetViewGeometry()
        local w = box.x2 - box.x1
        local h = box.y2 - box.y1
        box.x1 = (curVsx - w) * 0.5
        box.y1 = (curVsy - h) * 0.5
        box.x2 = box.x1 + w
        box.y2 = box.y1 + h
        Spring.SetConfigFloat("eco_preview_window_x", box.x1)
        Spring.SetConfigFloat("eco_preview_window_y", box.y1)
        Spring.Echo("[Resource Forecast] Window re-centered.")
        return true
    end
    widgetHandler:AddAction("resourceforecastcenter", CenterWindow, nil, "t")
    widgetHandler:AddAction("ecopreviewcenter", CenterWindow, nil, "t")
    local function SizeAction()
        ToggleSize()
        return true
    end
    widgetHandler:AddAction("resourceforecastsize", SizeAction, nil, "t")
    widgetHandler:AddAction("ecopreviewsize", SizeAction, nil, "t")
end
function widget:Shutdown()
    widgetHandler:RemoveAction("resourceforecastcenter")
    widgetHandler:RemoveAction("ecopreviewcenter")
    widgetHandler:RemoveAction("resourceforecastsize")
    widgetHandler:RemoveAction("ecopreviewsize")
end
local function PointInBox(mx, my)
    return mx >= box.x1 and mx <= box.x2 and my >= box.y1 and my <= box.y2
end
function widget:MousePress(mx, my, button)
    if not WG.EcoPreview_UIVisible then return false end
    if button ~= 1 then return false end
    if PointInRect(mx, my, toggleRects.size) then
        ToggleSize()
        return true
    end
    if PointInRect(mx, my, toggleRects.sections) then
        sectionsCollapsed = not sectionsCollapsed
        Spring.SetConfigInt("eco_preview_sections_collapsed", sectionsCollapsed and 1 or 0)
        return true
    end
    if PointInBox(mx, my) then
        dragging = true
        dragOffsetX = mx - box.x1
        dragOffsetY = my - box.y1
        return true
    end
    return false
end
function widget:MouseMove(mx, my, dx, dy, button)
    if dragging and button == 1 then
        local w = box.x2 - box.x1
        local h = box.y2 - box.y1
        box.x1 = mx - dragOffsetX
        box.y1 = my - dragOffsetY
        box.x2 = box.x1 + w
        box.y2 = box.y1 + h
        return true
    end
end
function widget:MouseRelease(mx, my, button)
    if dragging and button == 1 then
        dragging = false
        Spring.SetConfigFloat("eco_preview_window_x", box.x1)
        Spring.SetConfigFloat("eco_preview_window_y", box.y1)
        return true
    end
end
local function BorderVerts(x1, y1, x2, y2)
    gl.Vertex(x1, y1); gl.Vertex(x2, y1)
    gl.Vertex(x2, y1); gl.Vertex(x2, y2)
    gl.Vertex(x2, y2); gl.Vertex(x1, y2)
    gl.Vertex(x1, y2); gl.Vertex(x1, y1)
end
local function StatusColor(status, seconds)
    if status == "stall" then
        if seconds <= URGENT_SECS then return 1.0, 0.2, 0.2 end
        if seconds <= WARN_SECS  then return 1.0, 0.55, 0.15 end
        if seconds <= WATCH_SECS then return 1.0, 0.9, 0.2 end
        return 1.0, 0.75, 0.2
    elseif status == "filling" then
        if seconds <= URGENT_SECS then return 1.0, 0.55, 0.15 end
        if seconds <= WARN_SECS  then return 1.0, 0.8, 0.25 end
        if seconds <= WATCH_SECS then return 0.7, 0.85, 0.6 end
        return 0.55, 0.8, 0.95
    elseif status == "wasting" then
        return 1.0, 0.45, 0.15
    end
    return 0.25, 1.0, 0.4
end
local function FormatDuration(seconds)
    seconds = math.floor(seconds + 0.5)
    if seconds < 60 then
        return string.format("%ds", seconds)
    elseif seconds < 3600 then
        local m = math.floor(seconds / 60)
        local s = seconds % 60
        return string.format("%dm %ds", m, s)
    else
        local h = math.floor(seconds / 3600)
        local m = math.floor((seconds % 3600) / 60)
        return string.format("%dh %dm", h, m)
    end
end
local function StatusText(status, seconds)
    if status == "stall" then
        return "Stall in " .. FormatDuration(seconds)
    elseif status == "filling" then
        if seconds < 0.5 then
            return "Full"
        end
        return "Full in " .. FormatDuration(seconds)
    elseif status == "wasting" then
        return "Wasting now"
    end
    return "Stable"
end
local function DrawResourceBlock(iconPath, label, r, x1, xRight, y)
    gl.Color(1, 1, 1, 1)
    gl.Texture(iconPath)
    gl.TexRect(x1, y - 10, x1 + 20, y + 10)
    gl.Texture(false)
    gl.Text(label, x1 + 26, y, fontSize, "o")
    local status, seconds = ComputeForecast(r)
    local cr, cg, cb = StatusColor(status, seconds)
    gl.Color(cr, cg, cb, 1)
    gl.Text(StatusText(status, seconds), xRight, y, fontSize, "ro")
    y = y - 20
    gl.Color(0.85, 0.85, 0.85, 1)
    gl.Text(string.format("Stock: %.0f / %.0f", r.stock, r.cap), x1, y, fontSize - 2, "lo")
    y = y - 16
    gl.Text(string.format("Income %.1f  -  Expense %.1f", r.income, r.expense), x1, y, fontSize - 2, "lo")
    y = y - 16
    local netColor = r.net < -epsilon and {1, 0.5, 0.5} or (r.net > epsilon and {0.5, 1, 0.6} or {0.8, 0.8, 0.8})
    gl.Color(netColor[1], netColor[2], netColor[3], 1)
    gl.Text(string.format("Net: %+.1f/s", r.net), x1, y, fontSize - 2, "lo")
    if r.pull > r.expense + 0.5 then
        gl.Color(1, 0.6, 0.2, 1)
        gl.Text(string.format("Throttled (wanted %.1f/s)", r.pull), xRight, y, fontSize - 3, "ro")
    end
    y = y - 16
    return y - 6
end
local SIZE_BTN = 14
local function DrawSizeButton()
    local r = toggleRects.size
    r.x2 = box.x2 - 7
    r.x1 = r.x2 - SIZE_BTN
    r.y2 = box.y2 - 6
    r.y1 = r.y2 - SIZE_BTN
    local mx, my = Spring.GetMouseState()
    local hover = mx and PointInRect(mx, my, r)
    r.hover = hover
    gl.Color(1, 1, 1, hover and 0.22 or 0.08)
    gl.Rect(r.x1, r.y1, r.x2, r.y2)
    gl.Color(1, 1, 1, hover and 1 or 0.8)
    local i = 3.5
    if compactMode then
        gl.Rect(r.x1 + i, r.y2 - i - 2, r.x2 - i, r.y2 - i)
        gl.Rect(r.x1 + i, r.y1 + i, r.x2 - i, r.y1 + i + 1)
        gl.Rect(r.x1 + i, r.y1 + i, r.x1 + i + 1, r.y2 - i)
        gl.Rect(r.x2 - i - 1, r.y1 + i, r.x2 - i, r.y2 - i)
    else
        gl.Rect(r.x1 + i, r.y1 + i, r.x2 - i, r.y1 + i + 2)
    end
end
local function DrawSizeTooltip()
    local r = toggleRects.size
    if not r.hover then return end
    local line1 = compactMode and "Switch to normal size" or "Switch to compact size"
    local line2 = "or type /resourceforecastsize"
    local f1, f2, pad = 12, 10, 5
    local w = math.max(gl.GetTextWidth(line1) * f1, gl.GetTextWidth(line2) * f2) + pad * 2
    local h = f1 + f2 + pad * 2 + 3
    local tx2 = r.x2
    local tx1 = tx2 - w
    if tx1 < 2 then tx1 = 2; tx2 = tx1 + w end
    local ty1 = r.y2 + 4
    local _, vsy = Spring.GetViewGeometry()
    if vsy and ty1 + h > vsy - 2 then ty1 = r.y1 - 4 - h end
    local ty2 = ty1 + h
    gl.Color(0, 0, 0, 0.85)
    gl.Rect(tx1, ty1, tx2, ty2)
    gl.Color(1, 1, 1, 0.25)
    gl.Rect(tx1, ty2 - 1, tx2, ty2)
    gl.Rect(tx1, ty1, tx2, ty1 + 1)
    gl.Rect(tx1, ty1, tx1 + 1, ty2)
    gl.Rect(tx2 - 1, ty1, tx2, ty2)
    gl.Color(1, 1, 1, 1)
    gl.Text(line1, tx1 + pad, ty2 - pad - f1 + 2, f1, "o")
    gl.Color(0.7, 0.7, 0.7, 1)
    gl.Text(line2, tx1 + pad, ty1 + pad, f2, "o")
end
local C_PAD     = 8
local C_TITLE   = 12
local C_HEAD    = 13
local C_TEXT    = 11
local C_ROW     = 13
local C_MAXROWS = 3
local function TextW(text, size)
    return gl.GetTextWidth(text) * size
end
local function FitText(text, size, maxW)
    if maxW <= 0 then return "" end
    if TextW(text, size) <= maxW then return text end
    local n = #text
    while n > 1 do
        n = n - 1
        local t = text:sub(1, n) .. ".."
        if TextW(t, size) <= maxW then return t end
    end
    return ""
end
local function CompactResource(iconPath, label, r, x1, xRight, y)
    gl.Color(1, 1, 1, 1)
    gl.Texture(iconPath)
    gl.TexRect(x1, y - 2, x1 + 13, y + 11)
    gl.Texture(false)
    gl.Text(label, x1 + 17, y, C_HEAD, "o")
    local status, seconds = ComputeForecast(r)
    local statusStr = StatusText(status, seconds)
    local cr, cg, cb = StatusColor(status, seconds)
    gl.Color(cr, cg, cb, 1)
    gl.Text(statusStr, xRight, y, C_HEAD, "ro")
    if r.pull > r.expense + 0.5 then
        local left  = x1 + 17 + TextW(label, C_HEAD) + 6
        local right = xRight - TextW(statusStr, C_HEAD) - 6
        local t = FitText(string.format("thr %.0f/s", r.pull), C_TEXT - 1, right - left)
        if t ~= "" then
            gl.Color(1, 0.6, 0.2, 1)
            gl.Text(t, (left + right) * 0.5, y + 1, C_TEXT - 1, "oc")
        end
    end
    y = y - C_ROW - 1
    local netStr = string.format("Net %+.1f/s", r.net)
    local netW = TextW(netStr, C_TEXT)
    local left = string.format("%.0f / %.0f   +%.1f  -%.1f", r.stock, r.cap, r.income, r.expense)
    gl.Color(0.85, 0.85, 0.85, 1)
    gl.Text(FitText(left, C_TEXT, xRight - netW - 8 - x1), x1, y, C_TEXT, "o")
    if r.net < -epsilon then gl.Color(1, 0.5, 0.5, 1)
    elseif r.net > epsilon then gl.Color(0.5, 1, 0.6, 1)
    else gl.Color(0.8, 0.8, 0.8, 1) end
    gl.Text(netStr, xRight, y, C_TEXT, "ro")
    return y - C_ROW - 3
end
local function CompactSection(title, color, rowColor, entries, mTot, eTot, emptyText, x1, xRight, y)
    local totStr = (#entries > 0) and string.format("%.1fm  %.1fe", mTot, eTot) or ""
    gl.Color(color[1], color[2], color[3], 1)
    gl.Text(title, x1, y, C_TEXT + 1, "o")
    if totStr ~= "" then
        gl.Text(totStr, xRight, y, C_TEXT, "ro")
    end
    y = y - C_ROW
    if #entries == 0 then
        gl.Color(0.65, 0.65, 0.65, 1)
        gl.Text(emptyText, x1 + 6, y, C_TEXT, "o")
        return y - C_ROW
    end
    for i = 1, math.min(#entries, C_MAXROWS) do
        local e = entries[i]
        local rate = string.format("%.1fm  %.1fe", e.mTotal, e.eTotal)
        local rateW = TextW(rate, C_TEXT)
        gl.Color(rowColor[1], rowColor[2], rowColor[3], 1)
        gl.Text(FitText(string.format("%dx %s", e.count, e.label), C_TEXT, xRight - rateW - 8 - (x1 + 6)), x1 + 6, y, C_TEXT, "o")
        gl.Text(rate, xRight, y, C_TEXT, "ro")
        y = y - C_ROW
    end
    if #entries > C_MAXROWS then
        gl.Color(0.6, 0.6, 0.6, 1)
        gl.Text(string.format("+%d more", #entries - C_MAXROWS), x1 + 6, y, C_TEXT - 1, "o")
        y = y - C_ROW
    end
    return y
end
local C_BUILDING = { 1.0, 0.75, 0.3 }
local C_BUILDING_ROW = { 0.95, 0.88, 0.75 }
local C_QUEUED = { 0.55, 0.78, 1.0 }
local C_QUEUED_ROW = { 0.8, 0.87, 0.95 }
local function DrawCompactPanel()
    box.x2 = box.x1 + COMPACT_W
    local x1 = box.x1 + C_PAD
    local xRight = box.x2 - C_PAD
    local y = box.y2 - C_PAD - C_TITLE + 1
    gl.Color(1, 1, 1, 0.9)
    gl.Text("RESOURCE FORECAST", (box.x1 + box.x2) * 0.5, y, C_TITLE, "oc")
    y = y - C_HEAD - 5
    y = CompactResource(metalIconPath, "Metal", res.metal, x1, xRight, y)
    y = CompactResource(energyIconPath, "Energy", res.energy, x1, xRight, y)
    local dividerY = y + 1
    gl.Color(1, 1, 1, 0.3)
    gl.Rect(x1, dividerY, xRight, dividerY + 1)
    local tcx = (x1 + xRight) * 0.5
    toggleRects.sections.x1 = tcx - 10
    toggleRects.sections.x2 = tcx + 10
    toggleRects.sections.y1 = dividerY - 7
    toggleRects.sections.y2 = dividerY + 9
    gl.Color(1, 1, 1, 0.85)
    gl.Text(sectionsCollapsed and "^" or "v", tcx, dividerY + 1, C_TEXT, "oc")
    y = dividerY - C_ROW - 1
    if sectionsCollapsed then
        local nB, nQ = 0, 0
        for i = 1, #buildingEntries do nB = nB + buildingEntries[i].count end
        for i = 1, #queuedEntries do nQ = nQ + queuedEntries[i].count end
        gl.Color(C_BUILDING[1], C_BUILDING[2], C_BUILDING[3], 1)
        gl.Text(string.format("Building: %d", nB), x1, y, C_TEXT + 1, "o")
        gl.Color(C_QUEUED[1], C_QUEUED[2], C_QUEUED[3], 1)
        gl.Text(string.format("Queued: %d", nQ), xRight, y, C_TEXT + 1, "ro")
        y = y - C_ROW
    else
        y = CompactSection("Building Now", C_BUILDING, C_BUILDING_ROW, buildingEntries,
            buildingMetalTotal, buildingEnergyTotal, "(nothing)", x1, xRight, y)
        y = y - 2
        y = CompactSection("Queued", C_QUEUED, C_QUEUED_ROW, queuedEntries,
            queuedMetalTotal, queuedEnergyTotal, "(nothing queued)", x1, xRight, y)
    end
    local impact = ComputeBuildImpact()
    if impact then
        gl.Color(1, 1, 1, 0.3)
        gl.Rect(x1, y + 4, xRight, y + 5)
        y = y - 9
        gl.Color(1, 1, 1, 1)
        gl.Text(FitText("If Built: " .. impact.label, C_TEXT + 1, xRight - x1), x1, y, C_TEXT + 1, "o")
        y = y - C_ROW
        local mStat = StatusText(impact.statusM, impact.secM)
        gl.Color(0.85, 0.85, 0.85, 1)
        gl.Text(string.format("Metal -%.1f/s", impact.mRate), x1 + 6, y, C_TEXT, "o")
        local srM, sgM, sbM = StatusColor(impact.statusM, impact.secM)
        gl.Color(srM, sgM, sbM, 1)
        gl.Text(mStat, xRight, y, C_TEXT, "ro")
        y = y - C_ROW
        local eStat = StatusText(impact.statusE, impact.secE)
        gl.Color(0.85, 0.85, 0.85, 1)
        gl.Text(string.format("Energy -%.1f/s", impact.eRate), x1 + 6, y, C_TEXT, "o")
        local srE, sgE, sbE = StatusColor(impact.statusE, impact.secE)
        gl.Color(srE, sgE, sbE, 1)
        gl.Text(eStat, xRight, y, C_TEXT, "ro")
        y = y - C_ROW
    end
    return y
end
function widget:DrawScreen()
    if WG.EcoPreview_UIVisible == false then
        return
    end
    ScanBuildPreview()
    box.x2 = box.x1 + (compactMode and COMPACT_W or windowW)
    gl.PushMatrix()
    gl.DepthTest(false)
    if WG.FlowUI and WG.FlowUI.Draw and WG.FlowUI.Draw.Element then
        gl.Color(1, 1, 1, 1)
        WG.FlowUI.Draw.Element(box.x1, box.y1, box.x2, box.y2, 0, 0, 1, 1, nil, nil, nil, nil, nil, nil, nil, nil)
    else
        gl.Color(0, 0, 0, 0.66)
        gl.Rect(box.x1, box.y1, box.x2, box.y2)
        gl.Color(1, 1, 1, 0.8)
        gl.LineWidth(1.5)
        gl.BeginEnd(GL.LINES, BorderVerts, box.x1, box.y1, box.x2, box.y2)
    end
    DrawSizeButton()
    if compactMode then
        local cy = DrawCompactPanel()
        box.y1 = cy + C_ROW - C_PAD
        box.x2 = box.x1 + COMPACT_W
        DrawSizeTooltip()
        gl.PopMatrix()
        return
    end
    local x1 = box.x1 + 14
    local xRight = box.x2 - 14
    local y = box.y2 - 18
    gl.Color(1, 1, 1, 1)
    gl.Text("RESOURCE FORECAST", (box.x1 + box.x2) * 0.5, y, fontSize + 2, "oc")
    y = y - 26
    y = DrawResourceBlock(metalIconPath, "Metal", res.metal, x1, xRight, y)
    y = y - 4
    y = DrawResourceBlock(energyIconPath, "Energy", res.energy, x1, xRight, y)
    y = y - 4
    local dividerY = y
    gl.Color(1, 1, 1, 0.35)
    gl.Rect(x1, dividerY, xRight, dividerY + 1)
    local toggleCenterX = (x1 + xRight) * 0.5
    toggleRects.sections.x1 = toggleCenterX - 10
    toggleRects.sections.x2 = toggleCenterX + 10
    toggleRects.sections.y1 = dividerY - 8
    toggleRects.sections.y2 = dividerY + 10
    gl.Color(1, 1, 1, 0.85)
    gl.Text(sectionsCollapsed and "^" or "v", toggleCenterX, dividerY + 2, fontSize - 1, "oc")
    y = y - 16
    local BUILDING_COLOR = { 1.0, 0.75, 0.3 }
    local QUEUED_COLOR = { 0.55, 0.78, 1.0 }
    local barX1 = box.x1 + 5
    local barX2 = box.x1 + 8
    local buildingTop = y
    gl.Color(BUILDING_COLOR[1], BUILDING_COLOR[2], BUILDING_COLOR[3], 1)
    gl.Text("Building Now:", x1, y, fontSize - 1, "lo")
    y = y - 16
    if sectionsCollapsed then
    elseif #buildingEntries == 0 then
        gl.Color(0.7, 0.7, 0.7, 1)
        gl.Text("(nothing)", x1, y, fontSize - 2, "lo")
        y = y - 15
    else
        local maxRows = 5
        for i = 1, math.min(#buildingEntries, maxRows) do
            local e = buildingEntries[i]
            gl.Color(0.95, 0.88, 0.75, 1)
            gl.Text(string.format("%dx %s", e.count, e.label), x1, y, fontSize - 2, "lo")
            gl.Text(string.format("%.1f m/s  %.1f e/s", e.mTotal, e.eTotal), xRight, y, fontSize - 2, "ro")
            y = y - 15
        end
        if #buildingEntries > maxRows then
            gl.Color(0.6, 0.6, 0.6, 1)
            gl.Text(string.format("... and %d more", #buildingEntries - maxRows), x1, y, fontSize - 3, "lo")
            y = y - 14
        end
        gl.Color(BUILDING_COLOR[1], BUILDING_COLOR[2], BUILDING_COLOR[3], 1)
        gl.Text(string.format("Total: %.1f m/s  %.1f e/s", buildingMetalTotal, buildingEnergyTotal), xRight, y, fontSize - 3, "ro")
        y = y - 14
    end
    if sectionsCollapsed then
        y = y - 4
    else
        gl.Color(BUILDING_COLOR[1], BUILDING_COLOR[2], BUILDING_COLOR[3], 0.9)
        gl.Rect(barX1, y + 3, barX2, buildingTop + 12)
        y = y - 2
        gl.Color(1, 1, 1, 0.2)
        gl.Rect(x1, y, xRight, y + 1)
        y = y - 10
    end
    local queuedTop = y
    gl.Color(QUEUED_COLOR[1], QUEUED_COLOR[2], QUEUED_COLOR[3], 1)
    gl.Text("Queued:", x1, y, fontSize - 1, "lo")
    y = y - 16
    if sectionsCollapsed then
    elseif #queuedEntries == 0 then
        gl.Color(0.7, 0.7, 0.7, 1)
        gl.Text("(nothing queued)", x1, y, fontSize - 2, "lo")
        y = y - 15
    else
        local maxRows = 5
        for i = 1, math.min(#queuedEntries, maxRows) do
            local e = queuedEntries[i]
            gl.Color(0.8, 0.87, 0.95, 1)
            gl.Text(string.format("%dx %s", e.count, e.label), x1, y, fontSize - 2, "lo")
            gl.Text(string.format("%.1f m/s  %.1f e/s", e.mTotal, e.eTotal), xRight, y, fontSize - 2, "ro")
            y = y - 15
        end
        if #queuedEntries > maxRows then
            gl.Color(0.6, 0.6, 0.6, 1)
            gl.Text(string.format("... and %d more", #queuedEntries - maxRows), x1, y, fontSize - 3, "lo")
            y = y - 14
        end
        gl.Color(QUEUED_COLOR[1], QUEUED_COLOR[2], QUEUED_COLOR[3], 1)
        gl.Text(string.format("Total if started: %.1f m/s  %.1f e/s", queuedMetalTotal, queuedEnergyTotal), xRight, y, fontSize - 3, "ro")
        y = y - 14
    end
    if not sectionsCollapsed then
        gl.Color(QUEUED_COLOR[1], QUEUED_COLOR[2], QUEUED_COLOR[3], 0.9)
        gl.Rect(barX1, y + 3, barX2, queuedTop + 12)
    end
    local impact = ComputeBuildImpact()
    if impact then
        gl.Color(1, 1, 1, 0.35)
        gl.Rect(x1, y, xRight, y + 1)
        y = y - 16
        gl.Color(1, 1, 1, 1)
        gl.Text("If Built: " .. impact.label, x1, y, fontSize - 1, "lo")
        y = y - 16
        gl.Color(0.85, 0.85, 0.85, 1)
        gl.Text(string.format("Metal -%.1f/s", impact.mRate), x1, y, fontSize - 2, "lo")
        local mcr, mcg, mcb = StatusColor(impact.statusM, impact.secM)
        gl.Color(mcr, mcg, mcb, 1)
        gl.Text(StatusText(impact.statusM, impact.secM), xRight, y, fontSize - 2, "ro")
        y = y - 15
        gl.Color(0.85, 0.85, 0.85, 1)
        gl.Text(string.format("Energy -%.1f/s", impact.eRate), x1, y, fontSize - 2, "lo")
        local ecr, ecg, ecb = StatusColor(impact.statusE, impact.secE)
        gl.Color(ecr, ecg, ecb, 1)
        gl.Text(StatusText(impact.statusE, impact.secE), xRight, y, fontSize - 2, "ro")
        y = y - 15
    end
    box.y1 = y - 10
    box.x2 = box.x1 + windowW
    DrawSizeTooltip()
    gl.PopMatrix()
end
