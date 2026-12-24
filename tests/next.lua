-- Проверка подсказок «что жать» без игры: lua tests/next.lua (из папки аддона).
-- Скрытое в бою отдаётся как «секрет»: сравнение или арифметика с ним в коде аддона упадёт.
-- Ворота считаются как в игре: "below" открыты при value < max, "atleast" при value >= max.
local SECRET = {}
local function secret(n) return setmetatable({ v = n }, SECRET) end
function issecretvalue(x) return getmetatable(x) == SECRET end
local function plain(x) if issecretvalue(x) then return x.v end return x end

local function newRegion()
  local mt = {}
  mt.__index = function(_, k) return mt[k] or function() end end
  function mt:SetShown(s) self.shown = s end
  function mt:Show() self.shown = true end
  function mt:Hide() self.shown = false end
  function mt:IsShown() return self.shown end
  function mt:SetMinMaxValues(a, b) self.min, self.max = a, b end
  function mt:SetValue(v) self.value = plain(v) end
  function mt:SetAlpha(a) self.alpha = a end
  function mt:SetAlphaFromBoolean(b, y, n) self.alpha = plain(b) and y or n end
  function mt:GetStatusBarTexture() local t = rawget(self, "tex") or newRegion(); rawset(self, "tex", t); return t end
  function mt:CreateTexture() return newRegion() end
  function mt:CreateFontString() return newRegion() end
  function mt:GetFrameLevel() return 1 end
  function mt:SetScale(v) self.scale = v end
  function mt:SetPoint(...) if select("#", ...) == 5 then self.pt = { ... } end end
  function mt:GetPoint() local p = self.pt; return p[1], p[2], p[3], p[4], p[5] end
  function mt:SetScript(k, f) rawset(self, k, f) end
  return setmetatable({ shown = true, alpha = 1 }, mt)
end
local frames
function CreateFrame(kind) local f = newRegion(); f.kind = kind; frames[#frames + 1] = f; return f end

local S -- состояние мира
local function hide(v) return S.combat and secret(v) or v end
UIParent = newRegion()
Enum = { PowerType = { Mana = 0 }, CooldownViewerCategory = { TrackedBuff = 2, TrackedBar = 3 } }
STANDARD_TEXT_FONT = "x"
local chat = {}
DEFAULT_CHAT_FRAME = { AddMessage = function(_, m) chat[#chat + 1] = m end }
SlashCmdList = {}
local sounds = 0
function PlaySound() sounds = sounds + 1 end
function GetTime() return S.now end
function IsInInstance() return S.pvp, S.pvp and "pvp" or "none" end
function InCombatLockdown() return S.combat end
function IsStealthed() return S.stealth end
function GetShapeshiftForm() return ({ none = 0, bear = 1, cat = 3 })[S.form] end
function GetShapeshiftFormInfo(i) return 1, true, true, ({ [1] = 9634, [3] = 768 })[i] end
function UnitClass(u) if u == "player" then return "Друид", "DRUID" end
  if S.classSecret then return secret("x"), secret(S.class) end return S.class, S.class end
function UnitIsPlayer() return S.isPlayer end
function UnitExists() return S.target ~= nil end
function UnitIsDeadOrGhost() return false end
function UnitCanAttack() if S.hostileSecret then return secret(S.hostile) end return S.hostile end
function UnitGUID() return S.guidSecret and secret(S.target) or S.target end
function UnitPower(_, t) return hide(t == 0 and S.mana or S.energy) end
function UnitHealth() return secret(S.hp) end
function UnitHealthMax() return 3000 end
function GetComboPoints() return hide(S.combo) end
local UNKNOWN = {}
local TOP = { [768]=1,[5487]=1,[9634]=1,[9752]=1,[1079]=1,[22827]=1,[9904]=1,[1822]=1,[5201]=1,[6787]=1,
  [9823]=1,[6798]=1,[1322605]=1,[1238069]=1,[1328616]=1,[3627]=1,[5189]=1 }
function IsPlayerSpell(id) return TOP[id] ~= nil and not UNKNOWN[id] end
local MANACOST = { [768] = 440, [9634] = 440, [1322605] = 440, [3627] = 200, [5189] = 350 }
local ENERGY = { [9752] = 30, [22827] = 35, [9904] = 40, [5201] = 45, [6787] = 60, [9823] = 50 }
local RAGE = { [1238069] = 20, [1328616] = 12 }
C_Spell = {
  GetSpellPowerCost = function(id) if S.combat then return secret(0) end
    return MANACOST[id] and { { type = 0, cost = MANACOST[id] } } or {} end,
  GetSpellInfo = function() end,
  GetSpellName = function(id) return "spell" .. id end,
  GetSpellTexture = function(id) return id end,
  GetSpellDescription = function(id)
    return id == 9823 and "Оглушает цель на 3 сек. и наносит 150 ед. урона за 18 сек."
      or id == 6798 and "Оглушает цель на 4 сек." or "" end,
  IsSpellUsable = function(id)
    local short = (ENERGY[id] and S.energy < ENERGY[id]) or (RAGE[id] and S.rage < RAGE[id]) or false
    return not short, short end,
}
C_CooldownViewer = {
  GetCooldownViewerCategorySet = function(cat) return cat == 2 and { 51, 52 } or {} end,
  GetCooldownViewerCooldownInfo = function(id) return { spellID = id == 51 and 1822 or 1079, linkedSpellIDs = {} } end,
}

local ns
local function boot()
  frames = {}
  ns = {}
  assert(loadfile("ShiftAlarm.lua"))("ShiftAlarm", ns)
  assert(loadfile("NextPress.lua"))("ShiftAlarm", ns)
  frames[1].OnEvent(frames[1], "PLAYER_LOGIN")
end
local function fire(e, ...) frames[1].OnEvent(frames[1], e, ...); ns.events.OnEvent(ns.events, e, ...) end
local function tick() ns.events.OnUpdate(ns.events, 1) end
local function cast(id) fire("UNIT_SPELLCAST_SUCCEEDED", "player", "guid", id) end

-- Верхний видимый слой, как его увидит игрок.
local ORDER = { "bear", "back", "window", "shiftFinisher", "finisher", "shift", "base" }
local function seen()
  if not ns.action.shown then return nil end
  for _, name in ipairs(ORDER) do
    local l = ns.layers[name]
    local open = l.top.shown and l.top.alpha == 1
    for _, g in ipairs(l.gates) do
      if g.kind == "below" then open = open and g.value < g.max else open = open and g.value >= g.max end
    end
    if open then return l.key, l.wait, l.label end
  end
end
local n = 0
local function expect(what, key, wait)
  tick()
  local k, w = seen()
  assert(k == key, what .. ": ждали " .. tostring(key) .. ", видно " .. tostring(k))
  if wait ~= nil then assert(w == wait, what .. ": wait " .. tostring(w)) end
  n = n + 1
  print("ok", what)
end
local function reset(t)
  S = { now = 1000, combat = false, stealth = false, form = "cat", class = "MAGE", isPlayer = true, hostile = true,
    target = "A", mana = 2100, energy = 100, rage = 0, combo = 0, hp = 3000 }
  ShiftAlarmDB, BuffIconCooldownViewer = nil, nil
  boot()
  for k, v in pairs(t or {}) do S[k] = v end
end
local function fight() S.combat = true; fire("PLAYER_REGEN_DISABLED") end

reset()
expect("вне боя без незаметности пусто", nil)
S.stealth = true; expect("незаметность, маг: Ravage", "ravage")
S.class = "PALADIN"; expect("незаметность, паладин: Pounce", "pounce")
S.isPlayer = false; expect("моб с классом паладина: Ravage", "ravage")
S.hostile = false; expect("свой: пусто", nil)
S.target = nil; expect("без цели пусто", nil)

reset(); fight()
expect("кошка: Rake", "rake", false)
cast(9904); expect("Rake висит: Claw", "claw", false)
S.now = 1009.5; expect("Rake кончился", "rake")
cast(9904); S.now = 1010; S.target = "B"; fire("PLAYER_TARGET_CHANGED"); expect("другая цель: Rake", "rake")
S.target = "A"; fire("PLAYER_TARGET_CHANGED"); expect("вернулся: Claw", "claw")
S.energy = 20; expect("нет энергии: Сила", "shifting")
S.mana = 879; expect("маны на Силу и облик не хватает: жди", "claw", true)
S.mana = 880; expect("ровно хватает: Сила", "shifting")
cast(1322605); expect("Сила на перезарядке: жди", "claw", true)
S.now = 1018.1; expect("Сила снова готова, Rake висит", "shifting")

reset({ combo = 5, energy = 60 }); fight()
expect("маг 5 комбо, энергия 60: сначала Сила", "shifting")
S.energy = 61; expect("энергия 61: Bite", "bite", false)
S.energy = 60; cast(1322605); expect("после Силы: Bite", "bite", false)
S.energy = 10; expect("нет энергии на Bite: жди", "bite", true)
S.combo = 4; S.energy = 100; expect("4 комбо: строим дальше", "rake")
SlashCmdList.SHIFTALARM("combo 4"); expect("порог 4", "bite")
reset({ combo = 5, class = "WARRIOR" }); fight()
expect("воин: Rip", "rip", false)
S.energy = 40; expect("воин, на Rip хватает: Силу не тратим", "rip", false)
S.energy = 10; expect("воин, на Rip не хватает: Сила", "shifting")
S.energy = 100; cast(9752); expect("Rip висит: Bite", "bite")
reset({ combo = 5, class = "WARRIOR", classSecret = true }); fight()
S.energy = 100; expect("класс скрыт: Bite, без ошибок", "bite")

reset({ form = "bear", rage = 30 }); fight()
expect("медведь: Primal Bite", "primal", false)
cast(1238069); expect("перезарядка: Lacerate", "lacerate", false)
S.rage = 5; expect("нет ярости: жди", "lacerate", true)
S.now = 1006; S.rage = 30; expect("Primal снова", "primal")

reset({ hp = 1349 }); fight()
expect("здоровье ниже 45%: медведь", "bear")
S.hp = 1350; expect("ровно 45%: бьём", "rake")
S.hp = 1000; S.mana = 439; expect("маны на медведя нет: бьём", "rake")
S.mana = 2100; S.form = "bear"; S.rage = 30; expect("уже медведь", "primal")

reset({ hp = 2000 }); fight()
cast(9823); assert(sounds == 1, "звук стана")
expect("стан и ранен: лечись", "rejuv")
S.hp = 2100; expect("70% и выше: бьём", "rake")
S.hp = 2000; S.mana = 639; expect("маны на лечение и облик нет: бьём", "rake")
S.mana = 2100; S.form = "none"; expect("вышел из облика: лечись", "rejuv")
cast(3627); expect("вылечился: назад в кошку", "cat")
S.now = 1003; expect("стан кончился", nil)
reset({ hp = 2000 }); fight(); cast(9823); S.now = 1001.6
expect("осталось меньше 1,5 с: бьём", "rake")
reset({ hp = 2000, form = "bear", rage = 30 }); fight(); cast(6798); S.now = 1002
expect("Bash 4 с, осталось 2: лечись", "rejuv")
S.target = "B"; fire("PLAYER_TARGET_CHANGED"); expect("сменил цель: окна нет", "primal")

-- Cooldown Manager: «нет» принимается только после первого «да».
reset(); 
local item = { isActive = false, GetCooldownID = function() return 51 end }
BuffIconCooldownViewer = { IsVisible = function() return true end, itemFramePool = { EnumerateActive = function()
  local done; return function() if not done then done = true; return item end end end } }
fight(); cast(9904); S.now = 1002
expect("панель ещё не доказала себя: свой таймер", "claw")
item.isActive = true; S.now = 1020; expect("панель: висит", "claw")
item.isActive = false; expect("панель: спал", "rake")
cast(9904); S.now = 1021; expect("увернулся: панель молчит, снова Rake", "rake")
item.isActive = secret(true); expect("панель скрыта: свой таймер", "claw")

reset({ hostileSecret = true, guidSecret = true }); fight()
expect("скрыта враждебность: враг", "rake")
cast(9904); expect("скрыт GUID: таймер работает", "claw")
fire("PLAYER_TARGET_CHANGED"); expect("скрыт GUID: смена цели сбрасывает", "rake")
S.hostile = false; expect("скрыта враждебность: свой", nil)

reset(); fight(); S.hp = 1000
SlashCmdList.SHIFTALARM("hint"); expect("hint выкл: тревога осталась", "bear")
S.hp = 3000; expect("hint выкл: подсказок нет", nil)
S.combat = false; fire("PLAYER_REGEN_ENABLED"); expect("после боя пусто", nil)
SlashCmdList.SHIFTALARM("unlock"); assert(seen() == "claw"); SlashCmdList.SHIFTALARM("lock"); expect("lock", nil)

-- Масштаб: блок меняет размер, но не место; перетаскивание в чужом масштабе место не искажает.
reset()
local root = frames[2]
SlashCmdList.SHIFTALARM("scale 150")
assert(root.scale == 1.5 and ns.action.scale == 1.5 and root.pt[5] == -100, "масштаб 150")
root.OnDragStop(root); assert(ShiftAlarmDB.y == -150, "место после перетаскивания")
SlashCmdList.SHIFTALARM("scale 300"); SlashCmdList.SHIFTALARM("scale"); assert(ShiftAlarmDB.scale == 1.5, "вне диапазона не принимается")
SlashCmdList.SHIFTALARM("reset"); assert(root.pt[5] == -100 and root.scale == 1.5, "reset возвращает место, не размер")
boot(); assert(frames[2].scale == 1.5 and ns.action.scale == 1.5, "масштаб пережил /reload")
reset(); fight()

-- /reload посреди боя: стоимость скрыта, берётся сохранённая.
S.combat = true; S.hp = 1000; boot(); expect("reload в бою", "bear")

reset({ pvp = true }); fight(); tick()
chat = {}; SlashCmdList.SHIFTALARM("test")
local text = table.concat(chat, "\n")
assert(text:find("на БГ:", 1, true) and text:find("комбо: видно 0, скрыто", 1, true), text)
assert(text:find("Pounce 3 с, Bash 4 с", 1, true), text)
SlashCmdList.SHIFTALARM("stun 2"); assert(ShiftAlarmDB.stun == 2)
SlashCmdList.SHIFTALARM("bear 500"); assert(ShiftAlarmDB.bearAt == 45, "вне диапазона не принимается")
chat = {}; SlashCmdList.SHIFTALARM(""); assert(#chat == 3, "справка")

-- Не выучены таланты и поздние умения.
UNKNOWN = { [1322605] = true, [9823] = true, [22827] = true, [1238069] = true }
reset({ stealth = true, class = "WARRIOR" }); expect("Pounce не выучен: Ravage", "ravage")
S.stealth = false; S.combo = 5; S.class = "MAGE"; S.energy = 20; fight(); expect("нет Силы и Bite: Rip, жди", "rip", true)
S.form = "bear"; S.rage = 30; expect("нет Primal: Lacerate", "lacerate")
print(n .. " проверок пройдено")
