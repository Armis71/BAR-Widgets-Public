local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "Repair Point",
		desc = "Press 0 (or the group you pick): badly damaged units leave their group, join that one and get selected, and every repair area is shown so you can send them there. ESC cancels. Settings > Plugins, or /luaui repairpoint 40",
		author = "kerwinr",
		date = "2026-12-30",
		license = "GNU GPL, v2 or later",
		layer = -5,
		enabled = true,
	}
end

--------------------------------------------------------------------------------
-- Repair Point (solid red cross)
--   * any construction turret the player gave an area-repair order, with its build range.
--     Turrets cannot use Repeat and drop that order once nothing needs repair, then go back
--     to healing whatever is in range, so the widget remembers them. Stop or Guard unmarks.
--     The "all con turrets" setting counts every turret instead.
--   * any mobile unit the player gave an area-repair order, with that area, until it gets
--     another order. Without Repeat the game drops the order as soon as nothing there needs
--     repair, so the widget remembers it. Such a unit then only heals what is close to it.
-- Available (see-through cross with a white outline)
--   * any other mobile unit that can repair, with its build range
--
-- Every unit the player made a Repair Point also carries a small red-cross badge, all the time.
--
-- Not a 'unit control' widget: it never gives orders. It only groups, selects and draws,
-- and only when the player presses the Repair Point key. Sending and regrouping units is up to the player.
--------------------------------------------------------------------------------

local KEY_ESC = 27
local KEY_0 = 48 -- number keys are only used when no "group select" keybind exists

local config = {
	group = 0, -- control group for the wounded, and the number key that starts it all
	damage = 40, -- percent of health lost before a unit counts as wounded
	opacity = 15, -- percent
	commanders = false, -- treat commanders as patients too
	badges = true, -- small red cross next to every unit the player made a Repair Point
	allTurrets = false, -- every construction turret is a Repair Point, not only the marked ones
}

local CONFIG_VERSION = 2 -- 2: commanders became off by default

local REFRESH_SECONDS = 0.25
local LINGER_SECONDS = 3 -- circles stay this long after the wounded got an order
local NO_WOUNDED_SECONDS = 6 -- circles stay this long when nothing was selected

local spGetMyTeamID = Spring.GetLocalTeamID
local spGetTeamUnits = Spring.GetTeamUnits
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitHealth = Spring.GetUnitHealth
local spGetUnitIsBeingBuilt = Spring.GetUnitIsBeingBuilt
local spGetUnitIsDead = Spring.GetUnitIsDead
local spGetUnitTransporter = Spring.GetUnitTransporter
local spGetUnitNoSelect = Spring.GetUnitNoSelect
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitViewPosition = Spring.GetUnitViewPosition
local spWorldToScreenCoords = Spring.WorldToScreenCoords
local spGetCameraPosition = Spring.GetCameraPosition
local spIsGUIHidden = Spring.IsGUIHidden
local spGetTimer = Spring.GetTimer
local spDiffTimers = Spring.DiffTimers
local spGetUnitCommandCount = Spring.GetUnitCommandCount
local spGetUnitCurrentCommand = Spring.GetUnitCurrentCommand
local spGetUnitStates = Spring.GetUnitStates
local spGetUnitGroup = Spring.GetUnitGroup
local spSetUnitGroup = Spring.SetUnitGroup
local spSelectUnitArray = Spring.SelectUnitArray
local spGetGroundHeight = Spring.GetGroundHeight
local spGetSpectatingState = Spring.GetSpectatingState
local spGetGameFrame = Spring.GetGameFrame

local mathMax, mathMin, mathSqrt, mathCeil = math.max, math.min, math.sqrt, math.ceil

local CMD_REPAIR = CMD.REPAIR
local CMD_INSERT = CMD.INSERT
local unmarksTurret = {
	[CMD.STOP] = true,
	[CMD.GUARD] = true,
}
local unmarksMobile = {
	[CMD.STOP] = true,
	[CMD.MOVE] = true,
	[CMD.GUARD] = true,
	[CMD.PATROL] = true,
	[CMD.FIGHT] = true,
	[CMD.ATTACK] = true,
	[CMD.REPAIR] = true, -- a single target; an area marks instead
	[CMD.RECLAIM] = true,
	[CMD.RESURRECT] = true,
	[CMD.CAPTURE] = true,
	[CMD.RESTORE] = true,
}
local sendingCommand = {
	[CMD.MOVE] = true,
	[CMD.GUARD] = true,
	[CMD.PATROL] = true,
	[CMD.FIGHT] = true,
}

--------------------------------------------------------------------------------
-- Unit types
--------------------------------------------------------------------------------
local turretRange = {} -- unitDefID -> build range
local mobileRepairRange = {} -- unitDefID -> build range
local canBePatient = {}
local isCommander = {}
local unitHeight = {}

for unitDefID, unitDef in pairs(UnitDefs) do
	unitHeight[unitDefID] = unitDef.height or 20
	local mobile = unitDef.canMove and (unitDef.speed or 0) > 0 and not unitDef.isFactory
	local commander = unitDef.customParams and unitDef.customParams.iscommander or false
	if unitDef.isBuilder and unitDef.canRepair and not unitDef.isFactory and (unitDef.buildDistance or 0) > 0 then
		if mobile then
			mobileRepairRange[unitDefID] = unitDef.buildDistance
		elseif not unitDef.canMove then
			turretRange[unitDefID] = unitDef.buildDistance
		end
	end
	-- Con units and mobile repair bots are never patients themselves: they're the healers, not
	-- the wounded. Commanders are the one exception (still gated below by the "include
	-- commanders" setting), so a commander that happens to be able to repair isn't treated as
	-- a con unit for this purpose.
	local isDrone = unitDef.customParams and unitDef.customParams.drone
	if mobile and not isDrone and (commander or not mobileRepairRange[unitDefID]) then
		canBePatient[unitDefID] = true
	end
	if commander then
		isCommander[unitDefID] = true
	end
end

--------------------------------------------------------------------------------
-- State
--------------------------------------------------------------------------------
local myTeam = spGetMyTeamID()
local selectedByUs = {} -- unitID -> true, what the last press of the Repair Point key selected
local markedTurrets = {} -- unitID -> true, turrets the player made a Repair Point
local markedAreas = {} -- unitID -> list of { x, z, radius }, mobile units the player made a Repair Point
local repeatHintGiven = false
local visible = false
local hideIn -- seconds until the circles hide, nil = until the selection changes
local sinceRefresh = 0
local sinceBuild = 0
local circles = {} -- key -> circle
local optionsAdded = false

--------------------------------------------------------------------------------
-- Wounded units
--------------------------------------------------------------------------------

local function addArea(areas, x, z, radius)
	for _, area in ipairs(areas) do
		if area[1] == x and area[2] == z and area[3] == radius then
			return
		end
	end
	areas[#areas + 1] = { x, z, radius }
end

-- All area repairs in a unit's queue, as a list of { x, z, radius }. Nil when it has none.
local function getRepairAreas(unitID)
	local areas
	for i = 1, spGetUnitCommandCount(unitID) or 0 do
		local cmdID, _, _, x, _, z, radius, extra = spGetUnitCurrentCommand(unitID, i)
		-- 4 parameters = area. The engine's own sub-order for the current target has 1 or 5.
		if cmdID == CMD_REPAIR and radius and not extra and radius > 0 then
			areas = areas or {}
			addArea(areas, x, z, radius)
		end
	end
	return areas
end

local function isRepeating(unitID)
	local states = spGetUnitStates(unitID)
	return states and states["repeat"]
end

-- The areas this mobile unit is a Repair Point for. With Repeat on its queue is the truth.
-- Otherwise the game drops each area once nothing there needs repair, so the remembered ones count.
local function getRepairPointAreas(unitID)
	local marked = markedAreas[unitID]
	if marked and not isRepeating(unitID) then
		return marked
	end
	return getRepairAreas(unitID) or marked
end

local function isWounded(unitID)
	local health, maxHealth = spGetUnitHealth(unitID)
	if not health or not maxHealth or maxHealth <= 0 then
		return false
	end
	return health <= maxHealth * (1 - config.damage / 100)
end

local function shouldBePatient(unitID, unitDefID)
	return canBePatient[unitDefID]
		and (config.commanders or not isCommander[unitDefID])
		and isWounded(unitID)
		and not spGetUnitIsDead(unitID)
		and not spGetUnitIsBeingBuilt(unitID)
		and not spGetUnitTransporter(unitID)
		and not spGetUnitNoSelect(unitID)
		and not (mobileRepairRange[unitDefID] and (markedAreas[unitID] or getRepairAreas(unitID))) -- don't pull a Repair Point off duty
end

local function collectWounded()
	local wounded = {}
	selectedByUs = {}
	for _, unitID in ipairs(spGetTeamUnits(myTeam) or {}) do
		if shouldBePatient(unitID, spGetUnitDefID(unitID)) then
			wounded[#wounded + 1] = unitID
			selectedByUs[unitID] = true
			if spGetUnitGroup(unitID) ~= config.group then
				spSetUnitGroup(unitID, config.group)
			end
		end
	end
	return wounded
end

--------------------------------------------------------------------------------
-- Geometry
-- All circles are merged into one shape before drawing: one surface, so white never
-- stacks on white, and one outline. The see-through crosses are holes in that surface.
-- Circles that touch form a group with its own lists, so a walking unit only makes the game
-- redraw its own group, not the whole base.
--------------------------------------------------------------------------------
local TWO_PI = 2 * math.pi
local ARC_STEP = TWO_PI / 64
local TERRAIN_STEP = 50 -- how closely the surface follows hills, in elmos

local lists = {} -- signature of a group -> { fill, outline, crosses, hollow }
local buildSeconds = 0 -- how long the last build took

local function byFirst(a, b)
	return a[1] < b[1]
end

local function groundVertex(x, z)
	gl.Vertex(x, mathMax(spGetGroundHeight(x, z), 0) + 3, z)
end

-- A strip between z1 and z2 whose left and right edges may slant.
local function drapeStrip(z1, z2, left1, right1, left2, right2)
	local columns = mathMax(1, mathCeil(mathMax(right1 - left1, right2 - left2) / TERRAIN_STEP))
	for c = 0, columns - 1 do
		local a, b = c / columns, (c + 1) / columns
		groundVertex(left1 + (right1 - left1) * a, z1)
		groundVertex(left1 + (right1 - left1) * b, z1)
		groundVertex(left2 + (right2 - left2) * b, z2)
		groundVertex(left2 + (right2 - left2) * a, z2)
	end
end

local function drapeBox(x1, x2, z1, z2)
	local rows = mathMax(1, mathCeil((z2 - z1) / TERRAIN_STEP))
	for r = 0, rows - 1 do
		drapeStrip(z1 + (z2 - z1) * r / rows, z1 + (z2 - z1) * (r + 1) / rows, x1, x2, x1, x2)
	end
end

local function crossSize(radius)
	return radius * 0.55, radius * 0.16 -- arm length, half the arm width
end

local function crossVertices(circle)
	local x, z = circle.x, circle.z
	local long, half = crossSize(circle.radius)
	drapeBox(x - long, x + long, z - half, z + half)
	drapeBox(x - half, x + half, z - long, z - half)
	drapeBox(x - half, x + half, z + half, z + long)
end

-- The parts of a circle's edge that lie outside all other circles, as { from, to } angles.
-- Returns nil when the whole circle lies inside another one.
local function exposedArcs(index, discs)
	local disc = discs[index]
	local covered = {}
	for otherIndex, other in ipairs(discs) do
		if otherIndex ~= index then
			local dx, dz = other.x - disc.x, other.z - disc.z
			local dist = mathSqrt(dx * dx + dz * dz)
			local same = dist < 0.01 and math.abs(other.radius - disc.radius) < 0.01
			if same then
				if otherIndex < index then
					return nil
				end
			elseif dist <= other.radius - disc.radius then
				return nil
			elseif dist < other.radius + disc.radius and dist > disc.radius - other.radius then
				local cosine = (dist * dist + disc.radius ^ 2 - other.radius ^ 2) / (2 * dist * disc.radius)
				local half = math.acos(mathMax(-1, mathMin(1, cosine)))
				local from = (math.atan2(dz, dx) - half) % TWO_PI
				local to = from + 2 * half
				if to > TWO_PI then
					covered[#covered + 1] = { from, TWO_PI }
					covered[#covered + 1] = { 0, to - TWO_PI }
				else
					covered[#covered + 1] = { from, to }
				end
			end
		end
	end
	table.sort(covered, byFirst)
	local arcs, reached = {}, 0
	for _, range in ipairs(covered) do
		if range[1] > reached + 0.0001 then
			arcs[#arcs + 1] = { reached, range[1] }
		end
		reached = mathMax(reached, range[2])
	end
	if reached < TWO_PI - 0.0001 then
		arcs[#arcs + 1] = { reached, TWO_PI }
	end
	return arcs
end

-- Turns circles into: outline (list of point lists), discs that matter, and the z values at
-- which the merged shape has a corner.
local function traceOutline(circleList)
	local outline, discs, corners = {}, {}, {}
	for index, circle in ipairs(circleList) do
		local arcs = exposedArcs(index, circleList)
		if arcs then
			discs[#discs + 1] = circle
			corners[#corners + 1] = circle.z - circle.radius
			corners[#corners + 1] = circle.z + circle.radius
			for _, arc in ipairs(arcs) do
				local steps = mathMax(1, mathCeil((arc[2] - arc[1]) / ARC_STEP))
				local points = {}
				for i = 0, steps do
					local angle = arc[1] + (arc[2] - arc[1]) * i / steps
					local z = circle.z + circle.radius * math.sin(angle)
					points[#points + 1] = { circle.x + circle.radius * math.cos(angle), z }
					corners[#corners + 1] = z
				end
				outline[#outline + 1] = points
			end
		end
	end
	return outline, discs, corners
end

-- Fills one row of the merged shape: joins overlapping circles, then leaves out the holes.
local function fillRow(z1, z2, discs, holes)
	local middle = (z1 + z2) / 2
	local spans = {}
	for _, disc in ipairs(discs) do
		local r2 = disc.radius ^ 2
		local m = r2 - (middle - disc.z) ^ 2
		if m > 0 then
			local w = mathSqrt(m)
			local w1 = mathSqrt(mathMax(0, r2 - (z1 - disc.z) ^ 2))
			local w2 = mathSqrt(mathMax(0, r2 - (z2 - disc.z) ^ 2))
			spans[#spans + 1] = { disc.x - w, disc.x + w, disc.x - w1, disc.x + w1, disc.x - w2, disc.x + w2 }
		end
	end
	if not spans[1] then
		return
	end
	table.sort(spans, byFirst)

	local rowHoles = {}
	for _, hole in ipairs(holes) do
		if hole[3] < middle and middle < hole[4] then
			rowHoles[#rowHoles + 1] = hole
		end
	end
	table.sort(rowHoles, byFirst)

	local function emit(span)
		local left1, left2, leftMiddle = span[3], span[5], span[1]
		for _, hole in ipairs(rowHoles) do
			if hole[2] > leftMiddle and hole[1] < span[2] then
				if hole[1] > leftMiddle then
					drapeStrip(z1, z2, left1, hole[1], left2, hole[1])
				end
				left1, left2, leftMiddle = hole[2], hole[2], hole[2]
			end
		end
		if leftMiddle < span[2] then
			drapeStrip(z1, z2, left1, span[4], left2, span[6])
		end
	end

	local current = spans[1]
	for i = 2, #spans do
		local span = spans[i]
		if span[1] <= current[2] then
			if span[2] > current[2] then
				current[2], current[4], current[6] = span[2], span[4], span[6]
			end
		else
			emit(current)
			current = span
		end
	end
	emit(current)
end

local function fillVertices(discs, holes, corners)
	for _, hole in ipairs(holes) do
		corners[#corners + 1] = hole[3]
		corners[#corners + 1] = hole[4]
	end
	table.sort(corners)
	local z1 = corners[1]
	for i = 2, #corners do
		local z2 = corners[i]
		if z2 - z1 > 0.25 then
			local rows = mathCeil((z2 - z1) / TERRAIN_STEP)
			for r = 0, rows - 1 do
				fillRow(z1 + (z2 - z1) * r / rows, z1 + (z2 - z1) * (r + 1) / rows, discs, holes)
			end
			z1 = z2
		end
	end
end

local function lineVertices(points)
	for _, point in ipairs(points) do
		groundVertex(point[1], point[2])
	end
end

-- Outline of the see-through crosses. Where crosses overlap, only the outer edge is drawn.
-- holes: two boxes { x1, x2, z1, z2 } per cross, the wide one first.
local function hollowEdges(holes)
	local edges = {}
	-- One straight edge at a fixed x or z, minus the parts inside another cross.
	local function add(own, alongX, fixed, from, to)
		local pieces = { { from, to } }
		for i, box in ipairs(holes) do
			if mathCeil(i / 2) ~= own then
				local low, high, start, stop = box[3], box[4], box[1], box[2]
				if not alongX then
					low, high, start, stop = box[1], box[2], box[3], box[4]
				end
				if low < fixed and fixed < high then
					local rest = {}
					for _, piece in ipairs(pieces) do
						if stop <= piece[1] or start >= piece[2] then
							rest[#rest + 1] = piece
						else
							if start > piece[1] then
								rest[#rest + 1] = { piece[1], start }
							end
							if stop < piece[2] then
								rest[#rest + 1] = { stop, piece[2] }
							end
						end
					end
					pieces = rest
				end
			end
		end
		for _, piece in ipairs(pieces) do
			local steps = mathMax(1, mathCeil((piece[2] - piece[1]) / TERRAIN_STEP))
			local points = {}
			for i = 0, steps do
				local at = piece[1] + (piece[2] - piece[1]) * i / steps
				points[#points + 1] = alongX and { at, fixed } or { fixed, at }
			end
			edges[#edges + 1] = points
		end
	end
	for own = 1, #holes / 2 do
		local wide, tall = holes[own * 2 - 1], holes[own * 2]
		for _, z in ipairs({ wide[3], wide[4] }) do
			add(own, true, z, wide[1], tall[1])
			add(own, true, z, tall[2], wide[2])
		end
		for _, x in ipairs({ tall[1], tall[2] }) do
			add(own, false, x, tall[3], wide[3])
			add(own, false, x, wide[4], tall[4])
		end
		add(own, false, wide[1], wide[3], wide[4])
		add(own, false, wide[2], wide[3], wide[4])
		add(own, true, tall[3], tall[1], tall[2])
		add(own, true, tall[4], tall[1], tall[2])
	end
	return edges
end

local function freeGroup(group)
	gl.DeleteList(group.fill)
	gl.DeleteList(group.outline)
	gl.DeleteList(group.crosses)
	gl.DeleteList(group.hollow)
end

local function freeLists()
	for _, group in pairs(lists) do
		freeGroup(group)
	end
	lists = {}
end

local function byLeftEdge(a, b)
	return a.x - a.radius < b.x - b.radius
end

-- Splits all circles into groups that touch each other.
local function groupCircles()
	local sorted, parent = {}, {}
	for _, circle in pairs(circles) do
		sorted[#sorted + 1] = circle
	end
	table.sort(sorted, byLeftEdge)
	local function root(i)
		while parent[i] ~= i do
			parent[i] = parent[parent[i]]
			i = parent[i]
		end
		return i
	end
	for i = 1, #sorted do
		parent[i] = i
	end
	for i, circle in ipairs(sorted) do
		local right = circle.x + circle.radius
		for j = i + 1, #sorted do
			local other = sorted[j]
			if other.x - other.radius > right then
				break
			end
			local dx, dz, reach = other.x - circle.x, other.z - circle.z, other.radius + circle.radius
			if dx * dx + dz * dz <= reach * reach then
				parent[root(j)] = root(i)
			end
		end
	end
	local groups = {}
	for i, circle in ipairs(sorted) do
		local id = root(i)
		groups[id] = groups[id] or {}
		table.insert(groups[id], circle)
	end
	return groups
end

local function signature(circleList)
	local parts = {}
	for i, circle in ipairs(circleList) do
		parts[i] = string.format("%.2f %.2f %.2f %s %s", circle.x, circle.z, circle.radius, tostring(circle.isRepairPoint), tostring(circle.showCross))
	end
	table.sort(parts)
	return table.concat(parts, "|")
end

local function buildGroup(circleList)
	local holes = {}
	for _, circle in ipairs(circleList) do
		if not circle.isRepairPoint then
			local x, z = circle.x, circle.z
			local long, half = crossSize(circle.radius)
			holes[#holes + 1] = { x - long, x + long, z - half, z + half }
			holes[#holes + 1] = { x - half, x + half, z - long, z + long }
		end
	end
	local outline, discs, corners = traceOutline(circleList)
	return {
		fill = gl.CreateList(gl.BeginEnd, GL.QUADS, fillVertices, discs, holes, corners),
		outline = gl.CreateList(function()
			for _, points in ipairs(outline) do
				gl.BeginEnd(GL.LINE_STRIP, lineVertices, points)
			end
		end),
		crosses = gl.CreateList(gl.BeginEnd, GL.QUADS, function()
			for _, circle in ipairs(circleList) do
				if circle.isRepairPoint and circle.showCross then
					crossVertices(circle)
				end
			end
		end),
		hollow = gl.CreateList(function()
			for _, points in ipairs(hollowEdges(holes)) do
				gl.BeginEnd(GL.LINE_STRIP, lineVertices, points)
			end
		end),
	}
end

local function buildLists()
	local started = spGetTimer()
	local old = lists
	lists = {}
	for _, circleList in pairs(groupCircles()) do
		local key = signature(circleList)
		lists[key] = old[key] or buildGroup(circleList)
		old[key] = nil
		for _, circle in ipairs(circleList) do
			circle.aloneKey = not circleList[2] and key or nil
		end
	end
	for _, group in pairs(old) do
		freeGroup(group)
	end
	buildSeconds = spDiffTimers(spGetTimer(), started)
end

local function touchesAnother(circle)
	for _, other in pairs(circles) do
		if other ~= circle then
			local dx, dz, reach = other.x - circle.x, other.z - circle.z, other.radius + circle.radius
			if dx * dx + dz * dz <= reach * reach then
				return true
			end
		end
	end
	return false
end

-- Shortcut for circles that touched nothing and still do not: only those are redrawn.
-- Returns false when the groups have to be worked out again.
local function rebuildAlone(movedCircles)
	local started = spGetTimer()
	for _, circle in ipairs(movedCircles) do
		if not circle.aloneKey or touchesAnother(circle) then
			return false
		end
	end
	for _, circle in ipairs(movedCircles) do
		freeGroup(lists[circle.aloneKey])
		lists[circle.aloneKey] = nil
	end
	for _, circle in ipairs(movedCircles) do
		local alone = { circle }
		circle.aloneKey = signature(alone)
		lists[circle.aloneKey] = buildGroup(alone)
	end
	buildSeconds = spDiffTimers(spGetTimer(), started)
	return true
end

--------------------------------------------------------------------------------
-- Which circles to show
--------------------------------------------------------------------------------
local function hideCircles()
	visible = false
	hideIn = nil
	circles = {}
	freeLists()
end

-- Packed turrets would stack their crosses into a red blob: one cross per cluster is enough.
local function thinOutTurretCrosses()
	local kept = {}
	for _, unitID in ipairs(spGetTeamUnits(myTeam) or {}) do
		local circle = circles["turret" .. unitID]
		if circle then
			circle.showCross = true
			for _, other in ipairs(kept) do
				local dx, dz = circle.x - other.x, circle.z - other.z
				local spacing = other.radius * 0.6
				if dx * dx + dz * dz < spacing * spacing then
					circle.showCross = false
					break
				end
			end
			if circle.showCross then
				kept[#kept + 1] = circle
			end
		end
	end
end

local function refreshCircles()
	local found = {}
	local changed = false

	local function show(key, x, z, radius, isRepairPoint, unitID)
		if found[key] then
			return -- several units sharing one area order
		end
		found[key] = true
		local circle = circles[key]
		if circle and circle.radius == radius and circle.isRepairPoint == isRepairPoint then
			local dx, dz = x - circle.x, z - circle.z
			if circle.unitID or dx * dx + dz * dz < 0.25 then
				return -- followUnits() moves circles that belong to a unit
			end
		end
		circles[key] = { x = x, z = z, radius = radius, isRepairPoint = isRepairPoint, showCross = true, unitID = unitID }
		changed = true
	end

	for _, unitID in ipairs(spGetTeamUnits(myTeam) or {}) do
		local unitDefID = spGetUnitDefID(unitID)
		local turret, mobile = turretRange[unitDefID], mobileRepairRange[unitDefID]
		if (turret or mobile) and not spGetUnitIsBeingBuilt(unitID) and not spGetUnitIsDead(unitID) then
			local x, _, z = spGetUnitPosition(unitID)
			if not x then
				-- gone this very frame
			elseif turret then
				-- Other turrets stay hidden: a big base would be covered in circles.
				if config.allTurrets or markedTurrets[unitID] then
					show("turret" .. unitID, x, z, turret, true)
				end
			else
				local areas = getRepairPointAreas(unitID)
				if areas then
					for _, area in ipairs(areas) do
						show("area" .. table.concat(area, ":"), area[1], area[2], area[3], true)
					end
				elseif not selectedByUs[unitID] and not spGetUnitTransporter(unitID) then
					local viewX, _, viewZ = spGetUnitViewPosition(unitID)
					show("unit" .. unitID, viewX or x, viewZ or z, mobile, false, unitID)
				end
			end
		end
	end

	for key in pairs(circles) do
		if not found[key] then
			circles[key] = nil
			changed = true
		end
	end
	if changed then
		thinOutTurretCrosses()
		buildLists()
	end
end

-- Between refreshes: keeps circles on walking units. Runs every frame while a build is quick,
-- and less often when it is not, so it never takes more than about a tenth of the time.
local function followUnits()
	if sinceBuild < buildSeconds * 10 then
		return
	end
	local moved = {}
	for _, circle in pairs(circles) do
		if circle.unitID then
			local x, _, z = spGetUnitViewPosition(circle.unitID)
			if x and (x - circle.x) ^ 2 + (z - circle.z) ^ 2 > 0.04 then
				circle.x, circle.z = x, z
				moved[#moved + 1] = circle
			end
		end
	end
	if moved[1] then
		if not rebuildAlone(moved) then
			buildLists()
		end
		sinceBuild = 0
	end
end

--------------------------------------------------------------------------------
-- The Repair Point key
--------------------------------------------------------------------------------
local function activate()
	local wounded = collectWounded()
	if wounded[1] then
		spSelectUnitArray(wounded)
		hideIn = nil
	else
		-- Nobody to select: leave the selection alone, still show where repairs happen.
		hideIn = NO_WOUNDED_SECONDS
	end
	circles = {}
	freeLists()
	visible = true
	sinceRefresh = 0
	refreshCircles()
end

local function isRepairPointKey(key, mods, actions)
	local hasGroupBind = false
	for _, action in ipairs(actions or {}) do
		if action.command == "group" then
			local verb, group = string.match(action.extra or "", "^(%a+)%s+(%d+)")
			hasGroupBind = true
			-- "focus" is the double tap. It would jump the camera away mid-fight.
			if (verb == "select" or verb == "focus") and tonumber(group) == config.group then
				return true
			end
		end
	end
	if hasGroupBind then
		return false
	end
	return key == KEY_0 + config.group and not (mods.ctrl or mods.alt or mods.shift or mods.meta)
end

function widget:KeyPress(key, mods, isRepeat, _, _, _, actions)
	if key == KEY_ESC and visible then
		hideCircles()
		return false -- let ESC do its normal job too, which clears the selection
	end
	if spGetSpectatingState() or not isRepairPointKey(key, mods, actions) then
		return false
	end
	if not isRepeat then
		activate()
	end
	return true
end

--------------------------------------------------------------------------------
-- Hiding the circles
--------------------------------------------------------------------------------
function widget:SelectionChanged(selection)
	if not visible or not next(selectedByUs) then
		return
	end
	-- Picking part of the wounded keeps the circles, so they can be split over several Repair Points.
	if not selection[1] then
		hideCircles()
		return
	end
	for i = 1, #selection do
		if not selectedByUs[selection[i]] then
			hideCircles()
			return
		end
	end
end

function widget:CommandNotify(cmdID, _, options)
	if visible and sendingCommand[cmdID] and not options.shift then
		hideIn = LINGER_SECONDS
	end
	return false
end

local function forgetUnit(unitID)
	markedTurrets[unitID] = nil
	markedAreas[unitID] = nil
	if selectedByUs[unitID] then
		selectedByUs[unitID] = nil
		if visible and not next(selectedByUs) then
			hideIn = hideIn or LINGER_SECONDS -- nobody left to send
		end
	end
end

function widget:UnitDestroyed(unitID)
	forgetUnit(unitID)
end

function widget:UnitTaken(unitID)
	forgetUnit(unitID)
end

--------------------------------------------------------------------------------
-- Marking Repair Points. This only watches orders, it never gives any.
--------------------------------------------------------------------------------
local function hintAboutRepeat(unitID)
	if not repeatHintGiven and not isRepeating(unitID) then
		repeatHintGiven = true
		Spring.Echo("Repair Point: Repeat is off, so this unit only heals what is close to it. To cover the whole circle, turn Repeat on first, then drag the circle.")
	end
end

function widget:UnitCommand(unitID, unitDefID, unitTeam, cmdID, params, options)
	local isTurret, isMobile = turretRange[unitDefID], mobileRepairRange[unitDefID]
	if unitTeam ~= myTeam or not (isTurret or isMobile) or options.internal then
		return -- internal: the game's own helpers, such as idle builders repairing nearby units
	end
	local first = 0
	local queued = options.shift
	if cmdID == CMD_INSERT then -- position, command, options, then the command's own parameters
		if math.bit_and(params[3] or 0, CMD.OPT_INTERNAL) ~= 0 then
			return
		end
		cmdID, first, queued = params[2], 3, true
	end

	if cmdID == CMD_REPAIR and #params - first == 4 and params[first + 4] > 0 then -- 4 parameters = area
		if isTurret then
			markedTurrets[unitID] = true
		else
			-- Shift adds a circle, without it the new circle replaces the others.
			local areas = queued and markedAreas[unitID] or {}
			addArea(areas, params[first + 1], params[first + 3], params[first + 4])
			markedAreas[unitID] = areas
			hintAboutRepeat(unitID)
		end
	elseif isTurret then
		if unmarksTurret[cmdID] and not queued then
			markedTurrets[unitID] = nil
		end
	elseif markedAreas[unitID] and (unmarksMobile[cmdID] or cmdID < 0) then
		-- Queued behind an area repair that is still running: it stays a Repair Point.
		if not (queued and getRepairAreas(unitID)) then
			markedAreas[unitID] = nil
		end
	end
end

--------------------------------------------------------------------------------
-- Drawing
--------------------------------------------------------------------------------
function widget:DrawWorldPreUnit()
	if not visible or not next(lists) then
		return
	end
	local opacity = config.opacity / 100

	-- Set everything this relies on: other widgets may have left it changed.
	gl.DepthTest(false)
	gl.Culling(false)
	gl.Texture(false)
	gl.Blending(true)
	gl.Blending(GL.SRC_ALPHA, GL.ONE_MINUS_SRC_ALPHA)

	gl.Color(1, 1, 1, opacity)
	for _, group in pairs(lists) do
		gl.CallList(group.fill)
	end

	gl.Color(0.9, 0.05, 0.05, mathMin(1, opacity + 0.35))
	for _, group in pairs(lists) do
		gl.CallList(group.crosses)
	end

	gl.LineWidth(2.5)
	gl.Color(1, 1, 1, 0.9)
	for _, group in pairs(lists) do
		gl.CallList(group.outline)
	end

	-- Last, so it stays visible on top of a red cross.
	gl.LineWidth(1.75)
	for _, group in pairs(lists) do
		gl.CallList(group.hollow)
	end

	gl.LineWidth(1)
	gl.Color(1, 1, 1, 1)
	gl.DepthTest(true)
end

-- Badge: white disc with a dark rim and a red cross, one unit in radius.
local badgeList

local function discVertices(radius)
	gl.Vertex(0, 0)
	for i = 0, 24 do
		local angle = TWO_PI * i / 24
		gl.Vertex(radius * math.cos(angle), radius * math.sin(angle))
	end
end

local function flatCrossVertices()
	local long, half = 0.62, 0.2
	for _, box in ipairs({ { -long, -half, long, half }, { -half, half, half, long }, { -half, -long, half, -half } }) do
		gl.Vertex(box[1], box[2])
		gl.Vertex(box[3], box[2])
		gl.Vertex(box[3], box[4])
		gl.Vertex(box[1], box[4])
	end
end

local function drawBadge()
	gl.Color(0, 0, 0, 0.8)
	gl.BeginEnd(GL.TRIANGLE_FAN, discVertices, 1.15)
	gl.Color(1, 1, 1, 1)
	gl.BeginEnd(GL.TRIANGLE_FAN, discVertices, 1)
	gl.Color(0.9, 0.05, 0.05, 1)
	gl.BeginEnd(GL.QUADS, flatCrossVertices)
end

function widget:DrawScreenEffects(vsx, vsy)
	if not config.badges or not (next(markedAreas) or next(markedTurrets)) or spIsGUIHidden() then
		return
	end
	badgeList = badgeList or gl.CreateList(drawBadge)
	local camX, camY, camZ = spGetCameraPosition()

	gl.Texture(false)
	gl.Blending(GL.SRC_ALPHA, GL.ONE_MINUS_SRC_ALPHA)
	local function badge(unitID)
		local x, y, z = spGetUnitViewPosition(unitID)
		if not x then
			return
		end
		local height = unitHeight[spGetUnitDefID(unitID)] or 20
		local sx, sy, depth = spWorldToScreenCoords(x, y + height + 8, z)
		if depth > 1 or sx < -50 or sy < -50 or sx > vsx + 50 or sy > vsy + 50 then
			return
		end
		-- Grows a little when zoomed in and never gets too small to read when zoomed out.
		local distance = mathMax(150, mathSqrt((x - camX) ^ 2 + (y - camY) ^ 2 + (z - camZ) ^ 2))
		local pixelsPerElmo = vsy * 1.2 / distance
		local size = mathMax(vsy * 0.008, mathMin(vsy * 0.018, pixelsPerElmo * 9))
		gl.PushMatrix()
		-- To the left: the game's own Repeat icon is right above the unit.
		gl.Translate(sx - pixelsPerElmo * 16 - size, sy, 0)
		gl.Scale(size, size, 1)
		gl.CallList(badgeList)
		gl.PopMatrix()
	end
	for unitID in pairs(markedAreas) do
		badge(unitID)
	end
	for unitID in pairs(markedTurrets) do
		badge(unitID)
	end
	gl.Color(1, 1, 1, 1)
end

--------------------------------------------------------------------------------
-- Settings
--------------------------------------------------------------------------------
local function clampDamage(value)
	return mathMax(5, mathMin(95, value))
end

local function addOptions()
	if optionsAdded or not (WG.options and WG.options.addOptions) then
		return
	end
	optionsAdded = true
	WG.options.addOptions({
		{
			id = "repairpoint_group",
			name = "Repair Point: control group",
			type = "select",
			options = { "1", "2", "3", "4", "5", "6", "7", "8", "9", "0" },
			value = config.group == 0 and 10 or config.group,
			description = "The number key that selects your damaged units and shows the circles. They join this group, so don't use it for anything else.",
			onchange = function(_, value)
				config.group = value % 10
				hideCircles() -- the new key starts fresh
			end,
		},
		{
			id = "repairpoint_damage",
			name = "Repair Point: damage level (%)",
			type = "slider",
			min = 5,
			max = 95,
			step = 5,
			value = config.damage,
			description = "Units that lost at least this much of their health are selected when you press the Repair Point group key",
			onchange = function(_, value)
				config.damage = clampDamage(value)
			end,
		},
		{
			id = "repairpoint_opacity",
			name = "Repair Point: circle opacity (%)",
			type = "slider",
			min = 10,
			max = 100,
			step = 5,
			value = config.opacity,
			description = "How solid the white repair circles are",
			onchange = function(_, value)
				config.opacity = value
			end,
		},
		{
			id = "repairpoint_badges",
			name = "Repair Point: badge on units",
			type = "bool",
			value = config.badges,
			description = "ON: units you made a Repair Point always show a small red cross.\nOFF: you only see them when you press the Repair Point key.",
			onchange = function(_, value)
				config.badges = value
			end,
		},
		{
			id = "repairpoint_commanders",
			name = "Repair Point: include commanders",
			type = "bool",
			value = config.commanders,
			description = "ON: the Repair Point key also selects your damaged commander.\nOFF: it never selects your commander.",
			onchange = function(_, value)
				config.commanders = value
			end,
		},
		{
			id = "repairpoint_all_turrets",
			name = "Repair Point: all con turrets",
			type = "bool",
			value = config.allTurrets,
			description = "ON: every con turret is a Repair Point.\nOFF: only turrets you give an area repair order. Stop or Guard removes it.",
			onchange = function(_, value)
				config.allTurrets = value
			end,
		},
	})
end

local function repairPointCommand(_, _, words)
	local value = tonumber(words and words[1])
	if value then
		config.damage = clampDamage(value)
	end
	Spring.Echo("Repair Point: " .. config.group .. " selects units with " .. config.damage .. "% damage or worse")
	return true
end

function widget:Update(dt)
	addOptions()
	if not visible then
		return
	end
	if hideIn then
		hideIn = hideIn - dt
		if hideIn <= 0 then
			hideCircles()
			return
		end
	end
	sinceRefresh = sinceRefresh + dt
	if sinceRefresh >= REFRESH_SECONDS then
		sinceRefresh = 0
		refreshCircles()
	end
	sinceBuild = sinceBuild + dt
	followUnits()
end

local function getGameID()
	return Game.gameID or Spring.GetGameRulesParam("GameID")
end

function widget:GetConfigData()
	local turrets = {}
	for unitID in pairs(markedTurrets) do
		turrets[#turrets + 1] = unitID
	end
	local areas = {}
	for unitID, marked in pairs(markedAreas) do
		for _, area in ipairs(marked) do
			areas[#areas + 1] = { unitID, area[1], area[2], area[3] }
		end
	end
	return {
		version = CONFIG_VERSION,
		group = config.group,
		damage = config.damage,
		opacity = config.opacity,
		commanders = config.commanders,
		allTurrets = config.allTurrets,
		badges = config.badges,
		gameID = getGameID(),
		turrets = turrets,
		areas = areas,
	}
end

function widget:SetConfigData(data)
	if type(data) ~= "table" then
		return
	end
	config.damage = clampDamage(tonumber(data.damage) or config.damage)
	local group = tonumber(data.group)
	if group and group >= 0 and group <= 9 and group % 1 == 0 then
		config.group = group
	end
	config.opacity = tonumber(data.opacity) or config.opacity
	if data.badges ~= nil then
		config.badges = data.badges == true
	end
	if data.version == CONFIG_VERSION then
		config.commanders = data.commanders == true
		config.allTurrets = data.allTurrets == true
		-- Same match, widget reloaded: keep the marked units.
		if data.gameID and data.gameID == getGameID() then
			for _, unitID in ipairs(data.turrets or {}) do
				markedTurrets[unitID] = true
			end
			for _, area in ipairs(data.areas or {}) do
				markedAreas[area[1]] = markedAreas[area[1]] or {}
				addArea(markedAreas[area[1]], area[2], area[3], area[4])
			end
		end
	end
end

--------------------------------------------------------------------------------
-- Setup
--------------------------------------------------------------------------------
function widget:PlayerChanged()
	if spGetSpectatingState() and spGetGameFrame() > 0 then
		widgetHandler:RemoveWidget()
		return
	end
	local team = spGetMyTeamID()
	if team ~= myTeam then
		myTeam = team
		selectedByUs = {}
		markedTurrets = {}
		markedAreas = {}
		hideCircles()
	end
end

function widget:Initialize()
	if Spring.IsReplay() or (spGetSpectatingState() and spGetGameFrame() > 0) then
		widgetHandler:RemoveWidget()
		return
	end
	myTeam = spGetMyTeamID()
	-- Turned on mid-match: pick up area repairs that are already running.
	for _, unitID in ipairs(spGetTeamUnits(myTeam) or {}) do
		if mobileRepairRange[spGetUnitDefID(unitID)] and not markedAreas[unitID] then
			markedAreas[unitID] = getRepairAreas(unitID)
		end
	end
	widgetHandler:AddAction("repairpoint", repairPointCommand, nil, "t")
	addOptions()
end

function widget:Shutdown()
	freeLists()
	if badgeList then
		gl.DeleteList(badgeList)
	end
	if optionsAdded and WG.options and WG.options.removeOptions then
		WG.options.removeOptions({ "repairpoint_group", "repairpoint_damage", "repairpoint_opacity", "repairpoint_badges", "repairpoint_commanders", "repairpoint_all_turrets" })
	end
end
