local API_URL = "https://rochess-gateway-seven.vercel.app/api/analyze"
local STRENGTH = "high"
local PLAY_AS = "White" -- "White" o "Black"
local SCAN_DELAY = 0.15

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")

local localPlayer = Players.LocalPlayer
local whiteToMove = true
local lastSentFen = nil
local lastSignature = nil
local arrowFrom, arrowTo = nil, nil
local arrowLine, arrowHead

local PIECE_TYPES = {
    Pawn = "p",
    Knight = "n",
    Bishop = "b",
    Rook = "r",
    Queen = "q",
    King = "k",
}

local function clearArrow()
    if arrowLine then pcall(function() arrowLine:Remove() end); arrowLine = nil end
    if arrowHead then pcall(function() arrowHead:Remove() end); arrowHead = nil end
end

local function setArrow(fromSq, toSq)
    arrowFrom, arrowTo = fromSq, toSq
    if not fromSq or not toSq then clearArrow() end
end

local function getPlayerPos()
    local char = localPlayer and localPlayer.Character
    local hrp = char and char:FindFirstChild("HumanoidRootPart")
    if hrp then return hrp.Position end
    local cam = workspace.CurrentCamera
    return cam and cam.CFrame.Position or Vector3.new(0, 0, 0)
end

local function getPieceInfo(model)
    if not model or not model:IsA("Model") then return nil end
    local code = PIECE_TYPES[model.Name]
    if not code then return nil end

    local body = model:FindFirstChild("Body")
    if not body or not body:IsA("BasePart") then
        body = model:FindFirstChildWhichIsA("BasePart", true)
    end
    if not body then return nil end

    local col = body.Color
    local sum = col.R + col.G + col.B
    -- En ChessBox VR: blancas ~ (238,232,218) -> sum ~ 688; negras ~ (40,34,32) -> sum ~ 106
    local isWhite = sum > 350
    return {
        model = model,
        pos = body.Position,
        code = isWhite and string.upper(code) or code,
        isWhite = isWhite,
    }
end

local function getActiveTableFolder()
    local chessLocal = workspace:FindFirstChild("ChessLocal")
    if not chessLocal then return nil end

    local pPos = getPlayerPos()
    local bestFolder, bestScore = nil, math.huge

    for _, folder in ipairs(chessLocal:GetChildren()) do
        if folder:IsA("Folder") or folder:IsA("Model") then
            local clock = folder:FindFirstChild("ChessClock")
            local clockPart = clock and (clock:FindFirstChild("Body") or clock:FindFirstChildWhichIsA("BasePart", true))
            if clockPart then
                local dist = (clockPart.Position - pPos).Magnitude
                local overlays = folder:FindFirstChild("Overlays")
                local hasOverlays = overlays and (#overlays:GetChildren() > 0)
                -- Prioriza mesas activas con overlays y cercanas al jugador
                local score = dist - (hasOverlays and 15 or 0)
                if score < bestScore then
                    bestScore = score
                    bestFolder = folder
                end
            end
        end
    end

    return bestFolder
end

local function collectTablePieces(folder)
    local list = {}
    if not folder then return list end
    for _, child in ipairs(folder:GetChildren()) do
        local info = getPieceInfo(child)
        if info then
            table.insert(list, info)
        end
    end
    return list
end

-- Calcula el bounding box 8x8 del tablero a partir de las piezas/reloj y asigna a1..h8
local function mapBoardGrid(folder, pieces)
    if #pieces == 0 then return nil end

    local minX, maxX = math.huge, -math.huge
    local minZ, maxZ = math.huge, -math.huge
    local boardY = pieces[1].pos.Y - 0.15

    for _, p in ipairs(pieces) do
        if p.pos.X < minX then minX = p.pos.X end
        if p.pos.X > maxX then maxX = p.pos.X end
        if p.pos.Z < minZ then minZ = p.pos.Z end
        if p.pos.Z > maxZ then maxZ = p.pos.Z end
    end

    -- Si todas las piezas están muy juntas al inicio, expandimos un margen mínimo
    local spanX = math.max(maxX - minX, 2.2)
    local spanZ = math.max(maxZ - minZ, 2.2)
    local centerX = (minX + maxX) * 0.5
    local centerZ = (minZ + maxZ) * 0.5

    local halfX = spanX * 0.57
    local halfZ = spanZ * 0.57
    local x0, x1 = centerX - halfX, centerX + halfX
    local z0, z1 = centerZ - halfZ, centerZ + halfZ

    local stepX = (x1 - x0) / 8
    local stepZ = (z1 - z0) / 8

    -- Determina si fila 1 (blancas) está en Z mayor o menor respecto a la cámara
    local cam = workspace.CurrentCamera
    local camZ = cam and cam.CFrame.Position.Z or (centerZ + 5)
    local rank1AtHighZ = (camZ - z0) > (z1 - camZ)

    local function posToSquare(pos)
        local fx = math.clamp(math.floor((pos.X - x0) / stepX), 0, 7)
        local fz = math.clamp(math.floor((pos.Z - z0) / stepZ), 0, 7)
        local fileIdx = fx + 1 -- 1..8 (a..h)
        local rankIdx = rank1AtHighZ and (8 - fz) or (fz + 1) -- 1..8
        return string.char(96 + fileIdx) .. tostring(rankIdx)
    end

    local function squareToWorld(sq)
        local fileChar = sq:sub(1, 1)
        local rankNum = tonumber(sq:sub(2, 2))
        if not fileChar or not rankNum then return nil end
        local fileIdx = string.byte(fileChar) - 96
        local fz = rank1AtHighZ and (8 - rankNum) or (rankNum - 1)
        local wx = x0 + (fileIdx - 0.5) * stepX
        local wz = z0 + (fz + 0.5) * stepZ
        return Vector3.new(wx, boardY, wz)
    end

    return {
        posToSquare = posToSquare,
        squareToWorld = squareToWorld,
    }
end

local function buildFen(pieces, grid)
    local boardMap = {}
    local sigParts = {}

    for _, p in ipairs(pieces) do
        local sq = grid.posToSquare(p.pos)
        if sq then
            boardMap[sq] = p.code
            table.insert(sigParts, sq .. ":" .. p.code .. string.format("(%.2f,%.2f)", p.pos.X, p.pos.Z))
        end
    end

    table.sort(sigParts)
    local signature = table.concat(sigParts, "|")

    local rows = {}
    for rank = 8, 1, -1 do
        local row, empty = "", 0
        for file = 1, 8 do
            local sq = string.char(96 + file) .. tostring(rank)
            local code = boardMap[sq]
            if code then
                if empty > 0 then row = row .. tostring(empty); empty = 0 end
                row = row .. code
            else
                empty = empty + 1
            end
        end
        if empty > 0 then row = row .. tostring(empty) end
        table.insert(rows, row)
    end

    local fen = table.concat(rows, "/") .. " " .. (whiteToMove and "w" or "b") .. " - - 0 1"
    return fen, signature
end

local function requestMove(fen)
    local payload = HttpService:JSONEncode({ fen = fen, strength = STRENGTH })
    local ok, raw = pcall(function()
        return httppost(API_URL, payload, "application/json", { ["Content-Type"] = "application/json" })
    end)
    if not ok or not raw then return end
    local dec, data = pcall(function() return HttpService:JSONDecode(raw) end)
    if not dec or type(data) ~= "table" or not data.bestmove then return end
    local uci = tostring(data.bestmove):match("([a-h][1-8][a-h][1-8][qrbn]?)")
    if uci then
        setArrow(uci:sub(1, 2), uci:sub(3, 4))
        print("[ChessBox VR] Best move: " .. uci)
    end
end

if UI and UI.AddTab then
    UI.AddTab("ChessBox VR", function(tab)
        local sec = tab:Section("Controls", "Left")
        sec:Combo("cb_side", "Play as", {"White", "Black"}, PLAY_AS == "White" and 0 or 1, function(_, v)
            if v then PLAY_AS = v end
        end)
        sec:Combo("cb_str", "Strength", {"Low", "Medium", "High"}, 2, function(_, v)
            if v then STRENGTH = string.lower(v) end
        end)
        sec:Button("Flip Turn (w/b)", function()
            whiteToMove = not whiteToMove
            lastSentFen = nil
            print("[ChessBox VR] Turn set to: " .. (whiteToMove and "White" or "Black"))
        end)
        sec:Button("Reset Game", function()
            whiteToMove = true
            lastSentFen = nil
            lastSignature = nil
            setArrow(nil, nil)
        end)
    end)
end

RunService.RenderStepped:Connect(function()
    if not arrowFrom or not arrowTo then
        clearArrow()
        return
    end

    local folder = getActiveTableFolder()
    local pieces = collectTablePieces(folder)
    local grid = mapBoardGrid(folder, pieces)
    if not grid then
        clearArrow()
        return
    end

    local p1 = grid.squareToWorld(arrowFrom)
    local p2 = grid.squareToWorld(arrowTo)
    if not p1 or not p2 then
        clearArrow()
        return
    end

    local s1, vis1 = WorldToScreen(p1 + Vector3.new(0, 0.2, 0))
    local s2, vis2 = WorldToScreen(p2 + Vector3.new(0, 0.2, 0))
    if not vis1 or not vis2 then
        clearArrow()
        return
    end

    local dx, dy = s2.X - s1.X, s2.Y - s1.Y
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 1 then clearArrow(); return end
    local ux, uy = dx / len, dy / len
    local px, py = -uy, ux

    if not arrowLine then arrowLine = Drawing.new("Line") end
    arrowLine.From = s1
    arrowLine.To = Vector2.new(s2.X - ux * 8, s2.Y - uy * 8)
    arrowLine.Color = Color3.fromRGB(40, 220, 80)
    arrowLine.Thickness = 4
    arrowLine.Visible = true

    if not arrowHead then arrowHead = Drawing.new("Triangle") end
    arrowHead.PointA = s2
    arrowHead.PointB = Vector2.new(s2.X - ux * 18 + px * 9, s2.Y - uy * 18 + py * 9)
    arrowHead.PointC = Vector2.new(s2.X - ux * 18 - px * 9, s2.Y - uy * 18 - py * 9)
    arrowHead.Color = Color3.fromRGB(40, 220, 80)
    arrowHead.Filled = true
    arrowHead.Visible = true
end)

task.spawn(function()
    while true do
        task.wait(SCAN_DELAY)
        local folder = getActiveTableFolder()
        local pieces = collectTablePieces(folder)
        if #pieces >= 4 then
            local grid = mapBoardGrid(folder, pieces)
            local fen, sig = buildFen(pieces, grid)
            if sig ~= lastSignature then
                if lastSignature ~= nil then
                    whiteToMove = not whiteToMove
                end
                lastSignature = sig
                clearArrow()

                local fenWithTurn = fen:sub(1, -10) .. (whiteToMove and " w " or " b ") .. "- - 0 1"
                if fenWithTurn ~= lastSentFen then
                    lastSentFen = fenWithTurn
                    local myTurn = (PLAY_AS == "White" and whiteToMove) or (PLAY_AS == "Black" and not whiteToMove)
                    if myTurn then
                        requestMove(fenWithTurn)
                    end
                end
            end
        end
    end
end)