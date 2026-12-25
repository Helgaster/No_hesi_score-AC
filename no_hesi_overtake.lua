-- NDC Score — скрипт для обгона и резкого старта в стиле No-Hesi (многопользовательская игра / AssettoServer)
-- Очки и комбо за близкие обгоны: скорость выше 80 км/ч и включённые фары.

-- Конфигурация события:
local requiredSpeed = 80        -- Минимальная скорость в км/ч для начисления очков
local requireHeadlights = true  -- Очки начисляются только с включёнными фарами

-- Положение панели: сторона экрана и отступы (можно менять)
local uiSide = "left"   -- "left" или "right"
local uiOffsetX = 20
local uiOffsetY = 100

-- Название плагина (отображается на панели постоянно)
local pluginName = "NDC Score"

-- Состояние события:
local timePassed = 0
local totalScore = 0
local comboMeter = 1
local highestCombo = 1
local comboProgress = 1
local comboColor = 0
local highestScore = 0
local lastScore = 0
local dangerouslySlowTimer = 0
local wheelsWarningTimeout = 0
local crashCooldown = 0
local lightsWarningTimeout = 0

-- Для панели: строка диагностики по полям света
local lightsDiag = ""

-- Таблица отслеживания обгона для автомобилей
local trafficStates = {}

-- Определяем индекс игрока: если в CSP есть поле playerIndex — используем его, иначе 0
local function getPlayerIndex(sim)
local ok, result = pcall(function() return sim.playerIndex end)
if ok and result ~= nil then return result end
return 0
end

-- Чтение числового или булевого поля состояния машины, nil — если поля нет
local function readField(car, field)
local ok, v = pcall(function() return car[field] end)
if ok then
  if type(v) == "number" then return math.floor(v) end
  if type(v) == "boolean" then return v and 1 or 0 end
end
return nil
end

-- Состояние фар: 1 = вкл, 0 = выкл, nil = определить не удалось.
-- ГЛАВНОЕ ПОЛЕ В ЭТОЙ СБОРКЕ CSP: headlightsActive (0 = выкл, 1 = вкл) —
-- проверено по диагностике на скриншотах игрока.
-- Запасные варианты: lightsOn (битовая маска, фары — биты 1 и 2), lightsActive, headlightsOn.
local function detectHeadlights(car)
local act = readField(car, "headlightsActive")
if act ~= nil then return act end

local mask = readField(car, "lightsOn")
if mask ~= nil then
  if mask % 4 >= 1 then return 1 end
  return 0
end

local act2 = readField(car, "lightsActive")
if act2 ~= nil then return act2 end

local on = readField(car, "headlightsOn")
if on ~= nil then return on end

return nil
end

-- Диагностика: собирает строку со значениями всех полей света, которые удалось прочитать
local function buildLightsDiag(car)
local names = {
  "headlightsActive", "lightsOn", "lightsActive", "headlightsOn",
  "headlightsState", "lightsState", "lights", "headlights",
  "extLightsOn", "lightLevel"
}
local parts = {}
for i = 1, #names do
  local v = readField(car, names[i])
  if v ~= nil then
    parts[#parts + 1] = names[i] .. "=" .. tostring(v)
  end
end
if #parts == 0 then return "полей света не найдено" end
return table.concat(parts, "; ")
end

function script.update(dt)
if timePassed == 0 then
  addMessage("Поехали!", 0)
end

local sim = ac.getSimState()
if not sim then return end

local playerIndex = getPlayerIndex(sim)
local player = ac.getCar(playerIndex)
if not player then return end
timePassed = timePassed + dt

-- Затухание комбо, если обгонов не происходит
if comboProgress > 1 then
  comboProgress = math.max(1, comboProgress - dt * 0.4)
  comboMeter = math.floor(comboProgress)
end

while sim.carsCount > #trafficStates do
  trafficStates[#trafficStates + 1] = { counted = false }
end

if crashCooldown > 0 then
  crashCooldown = crashCooldown - dt
end
if lightsWarningTimeout > 0 then
  lightsWarningTimeout = lightsWarningTimeout - dt
end

-- Столкновение: в CSP collidedWith равен -1, когда столкновения НЕТ.
-- Проверяем только настоящие столкновения, с защитой от повторов в течение 3 секунд.
if crashCooldown <= 0 and player.collidedWith ~= -1 and player.speedKmh > 5 then
  crashCooldown = 3
  if totalScore > 0 then
    lastScore = math.floor(totalScore)
    if lastScore > highestScore then
      highestScore = lastScore
      ac.sendChatMessage("Авария! Потерян личный рекорд в " .. highestScore .. " очков.")
    end
  end
  addMessage("Сбой!", -1)
  totalScore = 0
  comboMeter = 1
  comboProgress = 1
  return
end

-- Предупреждение о выезде колес за пределы трассы
if wheelsWarningTimeout > 0 then
  wheelsWarningTimeout = wheelsWarningTimeout - dt
elseif player.wheelsOutside > 0 then
  addMessage("Машина за пределами трассы", -1)
  wheelsWarningTimeout = 60
end

local speedKmh = player.speedKmh

-- Состояние фар игрока: 1 = вкл, 0 = выкл, nil = нет данных
local lightsState = detectHeadlights(player)
lightsDiag = buildLightsDiag(player)

-- Логика обгона и опасного сближения: скорость выше порога И включённые фары
if speedKmh >= requiredSpeed then
  dangerouslySlowTimer = 0

  if requireHeadlights and lightsState == 0 then
    -- Фары точно выключены: очки не начисляем, подсказываем раз в 5 секунд
    if lightsWarningTimeout <= 0 then
      addMessage("Включите фары!", -1)
      lightsWarningTimeout = 5
    end
  else
    -- Фары включены (или состояние определить не удалось — не блокируем)
    for i = 1, sim.carsCount - 1 do
      if i ~= playerIndex then
        local trafficCar = ac.getCar(i)
        if trafficCar and trafficCar.isConnected then
          local distance = player.position:distance(trafficCar.position)
          local tState = trafficStates[i]

          if not tState then
            trafficStates[i] = { counted = false }
            tState = trafficStates[i]
          end

          -- Сближение ближе 4,5 м засчитывается один раз, перезарядка на расстоянии 6 м
          if distance < 4.5 and not tState.counted then
            local pointsEarned = math.floor(speedKmh * 0.15 * comboMeter)
            totalScore = totalScore + pointsEarned

            comboProgress = comboProgress + 1
            comboMeter = math.floor(comboProgress)
            if comboMeter > highestCombo then
              highestCombo = comboMeter
            end

            addMessage("Обгон!", 1)
            tState.counted = true
          elseif distance >= 6.0 then
            tState.counted = false
          end
        end
      end
    end
  end
else
  if dangerouslySlowTimer > 2.5 then
    if totalScore > highestScore then
      highestScore = math.floor(totalScore)
      ac.sendChatMessage("Заезд сохранён: " .. math.floor(totalScore) .. " очков.")
    end
    if totalScore > 0 then
      lastScore = math.floor(totalScore)
    end

    totalScore = 0
    comboMeter = 1
    comboProgress = 1
  else
    if dangerouslySlowTimer == 0 then
      addMessage("Прибавь скорость!", -1)
    end
  end
  dangerouslySlowTimer = dangerouslySlowTimer + dt
end
end

-- UI и система обмена сообщениями
local messages = {}
local glitter = {}
local glitterCount = 0

function addMessage(text, mood)
for i = math.min(#messages + 1, 4), 2, -1 do
  messages[i] = messages[i - 1]
  messages[i].targetPos = i
end
messages[1] = {text = text, age = 0, targetPos = 1, currentPos = 1, mood = mood}
if mood == 1 then
  for i = 1, 40 do
    local dir = vec2(math.random() - 0.5, math.random() - 0.5)
    glitterCount = glitterCount + 1
    glitter[glitterCount] = {
      color = rgbm.new(hsv(math.random() * 360, 1, 1):rgb(), 1),
      pos = vec2(80, 140) + dir * vec2(40, 20),
      velocity = dir:normalize():scale(0.2 + math.random()),
      life = 0.5 + 0.5 * math.random()
    }
  end
end
end

local function updateMessages(dt)
comboColor = comboColor + dt * 10 * comboMeter
if comboColor > 360 then comboColor = comboColor - 360 end
for i = 1, #messages do
  local m = messages[i]
  m.age = m.age + dt
  m.currentPos = math.applyLag(m.currentPos, m.targetPos, 0.8, dt)
end
for i = glitterCount, 1, -1 do
  local g = glitter[i]
  g.pos = g.pos + g.velocity
  g.velocity.y = g.velocity.y + 0.02
  g.life = g.life - dt
  g.color.mult = math.saturate(g.life * 4)
  if g.life < 0 then
    if i < glitterCount then glitter[i] = glitter[glitterCount] end
    glitterCount = glitterCount - 1
  end
end
end

local speedWarning = 0

function script.drawUI()
local uiState = ac.getUiState()
updateMessages(uiState.dt)

local sim = ac.getSimState()
local playerIndex = getPlayerIndex(sim)
local pCar = ac.getCar(playerIndex)
local speedVal = 0
local lightsState = nil
if pCar then
  speedVal = pCar.speedKmh
  lightsState = detectHeadlights(pCar)
  lightsDiag = buildLightsDiag(pCar)
end

local speedRelative = math.saturate(math.floor(speedVal) / requiredSpeed)
-- Предупреждение плавно появляется ниже порога и исчезает, когда скорость достигнута
speedWarning = math.applyLag(speedWarning, speedRelative < 1 and 1 or 0, 0.5, uiState.dt)

local colorDark = rgbm(0.4, 0.4, 0.4, 1)
local colorGrey = rgbm(0.7, 0.7, 0.7, 1)
local colorBlue = rgbm(0.3, 0.55, 1, 1)
local colorOrange = rgbm(1, 0.5, 0.1, 1)
local colorGreen = rgbm(0.2, 0.9, 0.3, 1)
local colorRed = rgbm(1, 0.3, 0.3, 1)
-- Зелёная шкала на нужной скорости, красная ниже порога
local colorAccent = rgbm.new(hsv(120 * speedRelative, 1, 1):rgb(), 1)
local colorCombo = rgbm.new(hsv(comboColor, math.saturate(comboMeter / 10), 1):rgb(), math.saturate(comboMeter / 4))

-- Текст индикатора фар: 1 = вкл (зелёный), 0 = выкл (красный), nil = нет данных (оранжевый)
local lightsText = "Фары: нет данных"
local lightsColor = colorOrange
if lightsState == 1 then
  lightsText = "Фары: вкл"
  lightsColor = colorGreen
elseif lightsState == 0 then
  lightsText = "Фары: выкл"
  lightsColor = colorRed
end

local function speedMeter(ref)
  ui.drawRectFilled(ref + vec2(0, -4), ref + vec2(180, 5), colorDark, 1)
  ui.drawLine(ref + vec2(0, -4), ref + vec2(0, 4), colorGrey, 1)
  ui.drawLine(ref + vec2(requiredSpeed, -4), ref + vec2(requiredSpeed, 4), colorGrey, 1)

  local speed = math.min(speedVal, 180)
  if speed > 1 then
    ui.drawLine(ref + vec2(0, 0), ref + vec2(speed, 0), colorAccent, 4)
  end
end

-- Панель прижимается к выбранной стороне экрана независимо от разрешения
local panelWidth = 260
local panelHeight = 340
local origin
if uiSide == "left" then
  origin = vec2(uiOffsetX, uiOffsetY)
else
  origin = vec2(ui.windowWidth() - panelWidth - uiOffsetX, uiOffsetY)
end

ui.beginTransparentWindow("trafficScore", origin, vec2(panelWidth, panelHeight))
ui.beginOutline()

-- Название плагина — всегда наверху, синим цветом
ui.pushFont(ui.Font.Title)
ui.textColored(pluginName, colorBlue)
ui.popFont()

ui.pushFont(ui.Font.Title)
ui.offsetCursorY(10)
ui.text(math.floor(totalScore) .. " очков")
ui.sameLine(0, 20)
ui.textColored(math.floor(comboMeter) .. "x", colorCombo)

ui.pushFont(ui.Font.Main)
ui.text("Рекорд: " .. highestScore .. " очков")
ui.text("Последний заезд: " .. lastScore .. " очков")
ui.popFont()
ui.endOutline(rgbm(0, 0, 0, 0.3))

ui.pushFont(ui.Font.Main)
local startPos = ui.getCursor()
for i = 1, #messages do
  local m = messages[i]
  local f = math.saturate(4 - m.currentPos) * math.saturate(8 - m.age)
  ui.setCursor(startPos + vec2(10 + math.saturate(1 - m.age * 10) ^ 2 * 50, (m.currentPos - 1) * 15))
  ui.text(
    m.text,
    m.mood == 1 and rgbm(0, 1, 0, f) or m.mood == -1 and rgbm(1, 0, 0, f) or rgbm(1, 1, 1, f)
  )
end
for i = 1, glitterCount do
  local g = glitter[i]
  if g ~= nil then
    ui.drawLine(g.pos, g.pos + g.velocity * 4, g.color, 2)
  end
end
ui.popFont()

-- Блок фар и плашка скорости: сразу под сообщениями, в нижней части панели без пустого промежутка
ui.pushFont(ui.Font.Main)
ui.setCursor(vec2(10, panelHeight - 140))
ui.textColored(lightsText, lightsColor)
ui.setCursor(vec2(10, panelHeight - 120))
ui.textColored("Диагностика: " .. lightsDiag, colorOrange)
ui.setCursor(vec2(10, panelHeight - 90))
ui.pushStyleVar(ui.StyleVar.Alpha, speedWarning)
ui.textColored("Поддерживайте скорость выше " .. requiredSpeed .. " км/ч:", colorAccent)
speedMeter(ui.getCursor() + vec2(-5, 4))
ui.popStyleVar()
ui.popFont()

ui.endTransparentWindow()
end
