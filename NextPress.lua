-- Блок «что делать сейчас» под предупреждением о мане: иконка способности и подпись.
--
-- Точные мана, энергия, здоровье и (возможно) комбо в бою секретны. Поэтому:
--   * что клиент говорит прямо (облик, хватает ли ресурса на кнопку, свои нажатия) решает код;
--   * что скрыто, решает движок: слой лежит в «воротах», то есть в окне у края полосы-порога.
--     Ворота вложены друг в друга, и слой виден, только когда открыты все.
-- Слои непрозрачные и лежат стопкой: верхний закрывает нижние, поэтому видна одна подсказка.

local _, ns = ...
ns = ns or {}

local WHITE = "Interface\\Buttons\\WHITE8X8"
local MANA, ENERGY, COMBO = 0, 3, 4
local WIDTH, ICON, LABEL = 150, 70, 24 -- ширина подписи, сторона иконки с рамкой, высота подписи
local HEIGHT = ICON + 2 + LABEL
local TICK = 0.1
local GCD = 1.5          -- смена облика и мгновенное лечение
local SHIFTING_GAIN = 40 -- энергия за Shifting Power

-- Ранги по возрастанию. На Forever выученные ранги не заменяют друг друга.
local RANKS = {
    cat = { 768 },
    bear = { 5487, 9634 },
    rip = { 1079, 9492, 9493, 9752, 9894, 9896 },
    bite = { 1328618, 22568, 22827, 22828, 22829, 31018 },
    rake = { 1822, 1823, 1824, 9904 },
    claw = { 1082, 3029, 5201, 9849, 9850 },
    ravage = { 6785, 6787, 9866, 9867 },
    pounce = { 9005, 9823, 9827 },
    bash = { 5211, 6798, 8983 },
    shifting = { 1322605 },
    primal = { 407995, 1238069, 1238070 },
    lacerate = { 1328617, 1328616, 414644, 1235826, 1235827 },
    rejuv = { 774, 1058, 1430, 2090, 2091, 3627, 8910, 9839, 9840, 9841, 25299 },
}
local BLEED = { rake = 9, rip = 12 }          -- сколько висит
local COOLDOWN = { shifting = 8, primal = 6 } -- перезарядка
local PLATE = { WARRIOR = true, PALADIN = true }
local DEFAULTS = { hint = true, sound = true, combo = 5, bearAt = 45, healAt = 70 }

local db
local action, layers
local keyOf = {}       -- id любого ранга -> ключ из RANKS
local spell = {}       -- ключ -> старший изученный ранг или nil
local cost = {}        -- ключ -> мана
local stun = {}        -- pounce/bash -> секунды
local castAt = {}      -- ключ -> время последнего нажатия (для перезарядки)
local bleeds = {}      -- цель -> { rake = время, rip = время }
local trackedIDs = {}  -- rake/rip -> набор cooldownID из Cooldown Manager
local viewerProved = {}
local window           -- { ends = время, healed = успел нажать вне облика } после Pounce/Bash
local inCombat, unlocked = false, false

for key, ids in pairs(RANKS) do
    for _, id in ipairs(ids) do keyOf[id] = key end
end

local function isSecret(v)
    return issecretvalue ~= nil and issecretvalue(v)
end

-- Проверка для /sal test ---------------------------------------------------------------------

-- Что клиент отдал в бою: отдельно на БГ и вне их. state: "ok", "secret", "none".
local function note(signal, state)
    if not inCombat then return end
    local _, where = IsInInstance()
    where = where == "pvp" and "pvp" or "world"
    local place = db.seen[where]
    if not place then place = {}; db.seen[where] = place end
    local s = place[signal]
    if not s then s = {}; place[signal] = s end
    s[state] = (s[state] or 0) + 1
end

-- Вызов API: открытое значение или nil; секрет и ошибка в код не попадают.
local function read(signal, fn, ...)
    if not fn then note(signal, "none"); return nil end
    local ok, a, b = pcall(fn, ...)
    if not ok or a == nil then note(signal, "none"); return nil end
    if isSecret(a) or isSecret(b) then note(signal, "secret"); return nil end
    note(signal, "ok")
    return a, b
end

-- Заклинания ---------------------------------------------------------------------------------

local function descriptionSeconds(id)
    if not (C_Spell and C_Spell.GetSpellDescription) then return nil end
    local ok, text = pcall(C_Spell.GetSpellDescription, id)
    if not ok or isSecret(text) or type(text) ~= "string" then return nil end
    local n = text:match("(%d+[.,]?%d*)%s*сек") or text:match("(%d+[.,]?%d*)%s*sec")
    n = n and tonumber((n:gsub(",", ".")))
    return n and n >= 1 and n <= 6 and n or nil
end

local function spellName(key)
    local ok, name = pcall(C_Spell.GetSpellName, spell[key])
    return ok and not isSecret(name) and name or key
end

local function spellIcon(key)
    local ok, icon = pcall(C_Spell.GetSpellTexture, spell[key] or RANKS[key][1])
    return ok and not isSecret(icon) and icon or nil
end

-- Какие кровотечения игрок отслеживает во встроенном Cooldown Manager.
local function resolveTracked()
    trackedIDs = { rake = {}, rip = {} }
    local api, cats = C_CooldownViewer, Enum and Enum.CooldownViewerCategory
    if not (api and api.GetCooldownViewerCategorySet and api.GetCooldownViewerCooldownInfo and cats) then
        return
    end
    for _, cat in ipairs({ cats.TrackedBuff or false, cats.TrackedBar or false }) do
        local ok, ids = pcall(api.GetCooldownViewerCategorySet, cat, true)
        if cat and ok and type(ids) == "table" then
            for _, id in ipairs(ids) do
                local ok2, info = pcall(api.GetCooldownViewerCooldownInfo, id)
                if ok2 and type(info) == "table" then
                    local candidates = { info.spellID or 0, info.overrideSpellID or 0 }
                    for _, linked in ipairs(info.linkedSpellIDs or {}) do
                        candidates[#candidates + 1] = linked
                    end
                    for _, sid in ipairs(candidates) do
                        local set = not isSecret(sid) and trackedIDs[keyOf[sid]]
                        if set then set[id] = true end
                    end
                end
            end
        end
    end
end

-- Только вне боя: ранги, стоимости, длина стана. В бою остаётся запомненное.
function ns.refresh()
    if not db or inCombat then return end
    for key, ids in pairs(RANKS) do
        spell[key] = nil
        for i = #ids, 1, -1 do
            if ns.known(ids[i]) then spell[key] = ids[i]; break end
        end
    end
    -- После /reload в бою клиент стоимость не скажет: держим последнюю известную.
    for _, key in ipairs({ "cat", "bear", "shifting", "rejuv" }) do
        local c = ns.manaCost(spell[key])
        if c then db.costs[key] = c end
        cost[key] = db.costs[key]
    end
    cost.cat = cost.cat or db.catCost
    cost.bear = cost.bear or cost.cat -- облики стоят одинаково
    for _, key in ipairs({ "pounce", "bash" }) do
        stun[key] = db.stun or (spell[key] and descriptionSeconds(spell[key])) or 2
    end
    resolveTracked()
end

-- Состояние ----------------------------------------------------------------------------------

local function currentForm()
    local index = read("облик", GetShapeshiftForm)
    if not index then return nil end
    if index == 0 then return "none" end
    local ok, _, _, _, id = pcall(GetShapeshiftFormInfo, index)
    local key = ok and not isSecret(id) and keyOf[id or 0]
    if key == "cat" or key == "bear" then return key end
    return "other"
end

-- Хватает ли ресурса. Неизвестность считаем за «да»: лучше показать кнопку, чем вечное «жди».
local function affordable(key)
    local usable, short = read("хватает ли ресурса", C_Spell.IsSpellUsable, spell[key])
    if usable == nil then return true end
    return not short
end

local function ready(key)
    local at = castAt[key]
    if not at or GetTime() - at >= COOLDOWN[key] then return true end
    return false
end

local function targetKey()
    return read("цель", UnitGUID, "target") or "?"
end

-- Висит ли кровотечение по мнению Cooldown Manager: true, false или nil (не знаем).
local function viewerSays(key)
    local ids = trackedIDs[key]
    if not ids or not next(ids) then return nil end
    local answer
    for _, name in ipairs({ "BuffIconCooldownViewer", "BuffBarCooldownViewer" }) do
        local viewer = _G[name]
        local visible = viewer and viewer:IsVisible()
        if viewer and not isSecret(visible) and visible and viewer.itemFramePool then
            for item in viewer.itemFramePool:EnumerateActive() do
                local id = item:GetCooldownID()
                if id and not isSecret(id) and ids[id] then
                    local active = item.isActive
                    if isSecret(active) then
                        note("кровотечения", "secret")
                    elseif active then
                        viewerProved[name] = true
                        note("кровотечения", "ok")
                        return true
                    elseif viewerProved[name] then
                        -- «Нет» принимаем только от панели, которая уже хоть раз сказала «да».
                        answer = false
                    end
                end
            end
        end
    end
    return answer
end

local function bleeding(key)
    local at = bleeds[targetKey()]
    at = at and at[key]
    local age = at and GetTime() - at
    if age and age < 0.6 then return true end -- аура ещё в пути
    local ok, seen = pcall(viewerSays, key)
    if ok and seen ~= nil then return seen end
    return age ~= nil and age < BLEED[key]
end

local function targetIsPlate()
    if not read("цель-игрок", UnitIsPlayer, "target") then return false end
    local _, class = read("класс цели", UnitClass, "target")
    return PLATE[class or ""] == true
end

-- Слои ---------------------------------------------------------------------------------------

-- Ворота: "below" открыты, пока значение ниже порога; "atleast" — когда порог достигнут.
local function newGate(parent, kind)
    local bar = CreateFrame("StatusBar", nil, parent)
    bar:SetAllPoints(action)
    bar:SetStatusBarTexture(WHITE)
    local fill = bar:GetStatusBarTexture()
    fill:SetAlpha(0)
    local win = CreateFrame("Frame", nil, bar)
    win:SetClipsChildren(true)
    if kind == "below" then
        win:SetPoint("TOPLEFT", fill, "TOPRIGHT")
        win:SetPoint("BOTTOMRIGHT", bar, "BOTTOMRIGHT")
    else
        win:SetPoint("TOPLEFT", bar, "TOPLEFT")
        win:SetPoint("BOTTOMRIGHT", fill, "BOTTOMRIGHT")
    end
    bar.kind, bar.window = kind, win
    return bar
end

local function newLayer(level, r, g, b, kinds)
    local top = CreateFrame("Frame", nil, action)
    top:SetAllPoints()
    top:SetFrameLevel(action:GetFrameLevel() + level * 10)
    local layer = { top = top, gates = {}, color = { r, g, b } }
    local parent = top
    for i, kind in ipairs(kinds) do
        layer.gates[i] = newGate(parent, kind)
        parent = layer.gates[i].window
    end
    local box = CreateFrame("Frame", nil, parent)
    box:SetAllPoints(action)
    local slot = CreateFrame("Frame", nil, box)
    slot:SetSize(ICON, ICON)
    slot:SetPoint("TOP")
    layer.slotEdge = ns.newPlate(slot, r, g, b)
    layer.icon = slot:CreateTexture(nil, "ARTWORK")
    layer.icon:SetPoint("TOPLEFT", 3, -3)
    layer.icon:SetPoint("BOTTOMRIGHT", -3, 3)
    layer.timer = slot:CreateFontString(nil, "OVERLAY")
    layer.timer:SetFont(STANDARD_TEXT_FONT, 26, "OUTLINE")
    layer.timer:SetPoint("CENTER")
    local caption = CreateFrame("Frame", nil, box)
    caption:SetSize(WIDTH, LABEL)
    caption:SetPoint("BOTTOM")
    layer.captionEdge = ns.newPlate(caption, r, g, b)
    layer.text = caption:CreateFontString(nil, "OVERLAY")
    layer.text:SetFont(STANDARD_TEXT_FONT, 14, "OUTLINE")
    layer.text:SetPoint("LEFT", 4, 0)
    layer.text:SetPoint("RIGHT", -4, 0)
    layer.text:SetWordWrap(false)
    top:Hide()
    return layer
end

local function setGate(gate, threshold, value)
    gate:SetMinMaxValues(threshold - 1, threshold)
    gate:SetValue(value)
end

-- wait: ресурса не хватает, всё серое. left: секунды поверх иконки.
local function show(layer, key, label, wait, left)
    layer.key, layer.label, layer.wait = key, label, wait or false
    layer.icon:SetTexture(spellIcon(key))
    layer.icon:SetDesaturated(layer.wait)
    layer.text:SetText(label)
    layer.timer:SetText(left and string.format("%.1f", left) or "")
    local c = wait and { 0.6, 0.6, 0.6 } or layer.color
    local r, g, b = c[1], c[2], c[3]
    layer.slotEdge:SetColorTexture(r, g, b, 1)
    layer.captionEdge:SetColorTexture(r, g, b, 1)
    layer.text:SetTextColor(r, g, b)
    layer.top:Show()
end

local function hideAll()
    for _, layer in pairs(layers) do layer.top:Hide() end
end

-- Здоровье: значение и порог в одних единицах. nil, если клиент не даёт ни того, ни другого.
local function setHealthGate(gate, percent)
    local max = read("запас здоровья", UnitHealthMax, "player")
    if max and max > 0 then
        setGate(gate, max * percent / 100, UnitHealth("player"))
        return true
    end
    if UnitHealthPercent and CurveConstants and CurveConstants.ScaleTo100 then
        setGate(gate, percent, UnitHealthPercent("player", true, CurveConstants.ScaleTo100))
        return true
    end
    return false
end

-- Решения ------------------------------------------------------------------------------------

local function comboPoints()
    if GetComboPoints then return GetComboPoints("player", "target") end
    return UnitPower("player", COMBO)
end

-- Shifting Power: сама готова, а мана должна остаться ещё на один облик.
local function shiftingReserve()
    if not (spell.shifting and cost.cat and ready("shifting")) then return nil end
    return (cost.shifting or cost.cat) + cost.cat
end

local function hintStealth()
    local key = targetIsPlate() and "pounce" or "ravage"
    if not spell[key] then key = key == "pounce" and "ravage" or "pounce" end
    if spell[key] then show(layers.base, key, spellName(key), not affordable(key)) end
end

local function hintCat(mana)
    local reserve = shiftingReserve()
    local builder = spell.rake and not bleeding("rake") and "rake" or spell.claw and "claw"
        or spell.rake and "rake"
    if builder then
        local short = not affordable(builder)
        show(layers.base, builder, short and "ЖДИ" or spellName(builder), short)
        if short and reserve then
            setGate(layers.shift.gates[1], reserve, mana)
            show(layers.shift, "shifting", spellName("shifting"))
        end
    end

    local rip = spell.rip and targetIsPlate() and not bleeding("rip")
    local finisher = (rip or not spell.bite) and "rip" or "bite"
    if not spell[finisher] then return end
    local combo = comboPoints()
    note("комбо", isSecret(combo) and "secret" or "ok")
    local label = finisher == "rip" and "РВИ" or "КУСАЙ"
    local short = not affordable(finisher)
    setGate(layers.finisher.gates[1], db.combo, combo)
    show(layers.finisher, finisher, short and "ЖДИ: " .. label or label, short)
    -- Лишняя энергия усиливает только Bite; для Rip Сила нужна, лишь когда энергии нет.
    if reserve and (finisher == "bite" or short) then
        local g = layers.shiftFinisher.gates
        setGate(g[1], db.combo, combo)
        setGate(g[2], reserve, mana)
        setGate(g[3], 100 - SHIFTING_GAIN + 1, UnitPower("player", ENERGY))
        show(layers.shiftFinisher, "shifting", "потом " .. label)
    end
end

local function hintBear()
    local key = spell.primal and ready("primal") and "primal" or spell.lacerate and "lacerate"
        or spell.primal and "primal"
    if not key then return end
    local short = not affordable(key)
    show(layers.base, key, short and "ЖДИ ЯРОСТЬ" or spellName(key), short)
end

local function hintWindow(form, mana)
    local left = window and window.ends - GetTime() or 0
    if left <= 0 then window = nil; return end
    if form == "none" and (window.healed or left < GCD) then
        -- Лечение нажато или уже не влезает: назад, пока противник стоит.
        if cost.cat then
            setGate(layers.back.gates[1], cost.cat, mana)
            show(layers.back, "cat", "НАЗАД В КОШКУ", false, left)
        end
    elseif left >= GCD and spell.rejuv and cost.cat and cost.rejuv
        and setHealthGate(layers.window.gates[1], db.healAt) then
        setGate(layers.window.gates[2], cost.cat + cost.rejuv, mana)
        show(layers.window, "rejuv", "ЛЕЧИСЬ", false, left)
    end
end

local function hintEscape(form, mana)
    if form == "bear" or not (spell.bear and cost.bear) then return end
    if setHealthGate(layers.bear.gates[1], db.bearAt) then
        setGate(layers.bear.gates[2], cost.bear, mana)
        show(layers.bear, "bear", "В МЕДВЕДЯ")
    end
end

-- Можно ли бить цель. Секретный ответ отдаём движку: он сам спрячет блок на своих.
local function targetAlpha()
    if read("есть цель", UnitExists, "target") == false then return false end
    if read("цель мертва", UnitIsDeadOrGhost, "target") then return false end
    local ok, hostile = pcall(UnitCanAttack, "player", "target")
    if not ok then return false end
    note("враг ли цель", isSecret(hostile) and "secret" or "ok")
    if isSecret(hostile) then
        for _, name in ipairs({ "base", "shift", "finisher", "shiftFinisher" }) do
            layers[name].top:SetAlphaFromBoolean(hostile, 1, 0)
        end
        return true
    end
    for _, name in ipairs({ "base", "shift", "finisher", "shiftFinisher" }) do
        layers[name].top:SetAlpha(1)
    end
    return hostile
end

local function update()
    if not action or unlocked then return end
    hideAll()
    local stealthed = read("незаметность", IsStealthed)
    if not inCombat and not stealthed then
        action:Hide()
        return
    end
    action:Show()
    local form = currentForm()
    local mana = UnitPower("player", MANA)
    if db.hint and targetAlpha() then
        if stealthed then hintStealth()
        elseif form == "cat" then hintCat(mana)
        elseif form == "bear" then hintBear() end
    end
    if inCombat then
        hintWindow(form, mana)
        hintEscape(form, mana)
    end
end

-- События ------------------------------------------------------------------------------------

local function onCast(id)
    if isSecret(id) then note("свои нажатия", "secret"); return end
    note("свои нажатия", "ok")
    if window and currentForm() == "none" then window.healed = true end
    local key = keyOf[id]
    if not key then return end
    local now = GetTime()
    if COOLDOWN[key] then castAt[key] = now end
    if BLEED[key] then
        local target = targetKey()
        bleeds[target] = bleeds[target] or {}
        bleeds[target][key] = now
    end
    if stun[key] then
        window = { ends = now + stun[key] }
        if db.sound then PlaySound(8959, "Master") end -- RAID_WARNING
    end
end

local function onEvent(_, event, _, _, spellID)
    if event == "UNIT_SPELLCAST_SUCCEEDED" then
        onCast(spellID)
    elseif event == "PLAYER_REGEN_DISABLED" then
        inCombat = true
    elseif event == "PLAYER_REGEN_ENABLED" then
        inCombat, window, bleeds = false, nil, {}
        ns.refresh()
    elseif event == "PLAYER_TARGET_CHANGED" then
        window = nil     -- стан остался на прежней цели
        bleeds["?"] = nil -- GUID скрыт: чьё кровотечение, уже не узнать
    end
    update()
end

function ns.login(savedDB, root)
    db = savedDB
    for k, v in pairs(DEFAULTS) do
        if db[k] == nil then db[k] = v end
    end
    db.costs, db.seen = db.costs or {}, db.seen or {}
    inCombat = false
    ns.refresh()
    inCombat = InCombatLockdown() == true

    action = CreateFrame("Frame", "ShiftAlarmAction", UIParent)
    action:SetSize(WIDTH, HEIGHT)
    action:SetScale(db.scale)
    action:SetPoint("TOP", root, "BOTTOM", 0, -4)
    action:SetFrameStrata("HIGH")
    layers = {
        base = newLayer(1, 0.9, 0.75, 0.45, {}),
        shift = newLayer(2, 0.4, 0.8, 1, { "atleast" }),
        finisher = newLayer(3, 1, 0.5, 0.1, { "atleast" }),
        shiftFinisher = newLayer(4, 0.4, 0.8, 1, { "atleast", "atleast", "below" }),
        window = newLayer(5, 0.3, 1, 0.3, { "below", "atleast" }),
        back = newLayer(6, 0.3, 1, 0.3, { "atleast" }),
        bear = newLayer(7, 1, 0.15, 0.15, { "below", "atleast" }),
    }
    ns.layers, ns.action = layers, action

    local f = CreateFrame("Frame")
    f:SetScript("OnEvent", onEvent)
    for _, e in ipairs({ "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "PLAYER_TARGET_CHANGED",
        "UPDATE_SHAPESHIFT_FORM", "UPDATE_STEALTH" }) do
        pcall(f.RegisterEvent, f, e) -- неизвестное клиенту событие бросает ошибку
    end
    f:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
    f:RegisterUnitEvent("UNIT_HEALTH", "player")
    local since = 0
    f:SetScript("OnUpdate", function(_, elapsed)
        since = since + elapsed
        if since < TICK then return end
        since = 0
        update()
    end)
    ns.events = f
    update()
end

-- Команды ------------------------------------------------------------------------------------

function ns.setUnlocked(on)
    unlocked = on
    if not on then update(); return end
    hideAll()
    action:Show()
    layers.base.top:SetAlpha(1)
    show(layers.base, "claw", "ЧТО ЖАТЬ")
end

local function setNumber(field, arg, low, high)
    local n = tonumber(arg)
    if not n or n < low or n > high then
        ns.print(string.format("нужно число от %d до %d", low, high))
        return
    end
    db[field] = n
    ns.print(field .. " = " .. n)
end

local function report()
    if not next(db.seen) then
        ns.print("данных ещё нет: подерись и набери /sal test снова")
        return
    end
    for _, where in ipairs({ "pvp", "world" }) do
        local place = db.seen[where]
        if place then
            ns.print(where == "pvp" and "на БГ:" or "вне БГ:")
            local names = {}
            for name in pairs(place) do names[#names + 1] = name end
            table.sort(names)
            for _, name in ipairs(names) do
                local s = place[name]
                ns.print(string.format("  %s: видно %d, скрыто %d, нет ответа %d",
                    name, s.ok or 0, s.secret or 0, s.none or 0))
            end
        end
    end
    ns.print(string.format("  стан: Pounce %s с, Bash %s с", tostring(stun.pounce), tostring(stun.bash)))
end

function ns.slash(cmd, arg)
    if cmd == "hint" or cmd == "sound" then
        db[cmd] = not db[cmd]
        ns.print((cmd == "hint" and "что жать: " or "звук: ") .. (db[cmd] and "вкл" or "выкл"))
    elseif cmd == "bear" then setNumber("bearAt", arg, 1, 99)
    elseif cmd == "window" then setNumber("healAt", arg, 1, 99)
    elseif cmd == "combo" then setNumber("combo", arg, 1, 5)
    elseif cmd == "stun" then
        if arg == "" then db.stun = nil; ns.print("стан: из описания заклинания")
        else setNumber("stun", arg, 1, 6) end
        ns.refresh()
    elseif cmd == "test" then
        if arg == "reset" then db.seen = {}; ns.print("проверка очищена") else report() end
    else
        return false
    end
    update()
    return true
end
