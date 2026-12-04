local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "Line of Fire Preview",
		desc = "When placing a turret, or with a single unit selected, shades its range: green where it can hit a target standing there, red where terrain blocks the shot, orange where wrecks, trees or your own units would catch it. The Range button in the unit's order menu turns it on or off per unit type (turrets start on, other units off). F9 toggles a view of all your team's turrets. Uses the engine's own checks: a straight line for direct-fire weapons, the actual arc for cannons. Options in Settings > Plugin.",
		author = "Omar",
		date = "2026-12-02",
		license = "GNU GPL, v2 or later",
		layer = 0,
		enabled = true,
	}
end

--------------------------------------------------------------------------------
-- How it works
--
-- For every point of a grid over the weapon's range, a vertex shader decides
-- whether the weapon could fire at a unit standing there (aim point
-- "target height" above the ground), following the engine (RecoilEngine
-- rts/Sim/Weapons/Weapon.cpp and Cannon.cpp):
--
--   Range (CWeapon::TestRange, attack-ground form):
--     direct fire: horizontal range = sqrt(range^2 - (heightDiff * heightMod)^2)
--     cannons:     CCannon::GetStaticRange2D, so range grows downhill and
--                  shrinks uphill (heightBoostFactor, rangeBoostFactor)
--   Line of fire:
--     direct fire (CWeapon::HaveFreeLineOfFire): a straight line from the
--       muzzle; blocked if it hits the ground, unless that spot is within the
--       blast radius of the target
--     cannons (CCannon::HaveFreeLineOfFire): the launch angle from
--       CalcWantedDir (low arc, or high for high-trajectory weapons and units
--       set to high trajectory), then the parabola is checked against the
--       ground over the first 15/16 of the distance
--   Rocket units (MissileLauncher, StarburstLauncher, e.g. Juno) are not shown.
--
-- Two passes mark the stencil buffer (bit 2: in range, bit 1: can hit; only the
-- second traces lines of fire), then the ground around the sources is colored
-- through it (not the whole map: redrawing all terrain each frame is costly), so
-- several turrets combine: green where any of them can hit, red where a spot
-- is in range but none can. The coloring is drawn with the same coarse mesh
-- (gl.DrawGroundQuad draws every 8-elmo square in immediate mode, far too slow
-- for long ranges). Drawing follows "Sensor Ranges Radar Preview
-- (All radars)" by uBdead and Beherith.
--
-- Coverage view (F9, unbound in all of BAR's default key layouts, or always on):
-- every finished turret of your allyteam on screen, nearest to the camera first.
--
-- Units and features in the way (placed turret, or a single selected unit):
-- the shot's path (straight, or the cannon's parabola) is traced on the CPU
-- against the collision volumes of features (wrecks, trees, rocks) and of
-- allied and neutral units (not aircraft in the air), skipping what the weapon passes through
-- (noFeatureCollide, noFriendlyCollide, noNeutralCollide). The engine's own
-- check (HaveFreeLineOfFire) is not used: BAR turrets set avoidFeature = false,
-- so they fire anyway and the shot hits the wreck. A hit within the blast
-- radius of the target still counts. Volumes are treated as upright cylinders
-- (radius from the larger horizontal scale). Enemy units are not counted.
-- Spots blocked only this way get stencil bit 4 in place of bit 1 and are
-- drawn orange.
--
-- Not modelled: turret arc limits (maxAngleDif), and objects in the way for
-- turrets in the coverage view.
--------------------------------------------------------------------------------

local CELL_SIZE = 20 -- elmos between grid points
local MIN_GRID, MAX_GRID = 16, 160
local STEP_SIZE = 12 -- elmos between line-of-fire samples
local MIN_STEPS, MAX_STEPS = 16, 128
local MAX_VIEW_SOURCES = 48 -- turrets drawn at once in the coverage view
local TOGGLE_KEY_NAME = "f9"
local VIEW_ACTION = "lineoffire_view"
local VIEW_TOGGLE, VIEW_ALWAYS = 1, 2
local MUZZLE_HEIGHT_FRACTION = 0.75 -- muzzle height for a turret being placed, as a share of its model height
local DIRECT_MESH_SCALE = 1.03 -- grid extent as a share of range (cannons reach further downhill)
local BALLISTIC_MESH_SCALE = 1.6

local OBJ_MAX_CELLS = 48 -- grid points across a range, for units and features in the way
local OBJ_MIN_CELL = 12 -- elmos
local OBJ_REFRESH_FRAMES = 20 -- draw frames between rechecks while the source stays put
local OBJ_BUDGET_MS = 1.0 -- per draw frame for testing objects; a recheck is spread over frames
local OBJ_ANGLE_BINS = 512
local FEATURE_CACHE_FRAMES = 1800 -- draw frames between full refreshes of cached feature shapes
local ORANGE_ALPHA_SCALE = 1.6 -- orange is drawn stronger so it stands apart from red
local CONFIG_VERSION = 3 -- 3: per unit type Range button; turrets on, other units off by default
local RANGE_CUTOFF_MAX = 10000 -- "Longest range shown" at this value means no cutoff

-- Order menu button (a state command like Fire at will), in the LuaUI command ID range
local CMD_LINE_OF_FIRE = 19341
local CMD_LINE_OF_FIRE_ACTION = "lineoffire_select"
local COMMAND_STRINGS = {
	lineoffire_off = "Range: off",
	lineoffire_on = "Range: on",
	lineoffire_select_tooltip = "Line of Fire Preview: shade where units of this type can hit when one is the only unit selected. Remembered per unit type; turrets start on, other units off.",
}
local AIRBORNE_HEIGHT = 20 -- elmos above ground (or water) at which an aircraft is left out

local KIND_DIRECT, KIND_BALLISTIC, KIND_CLEAR = 0, 1, 2
local DIRECT_TYPES = {
	BeamLaser = true,
	LaserCannon = true,
	LightningCannon = true,
	Flame = true,
	EmgCannon = true,
	Rifle = true,
	DGun = true,
}

--------------------------------------------------------------------------------
-- Options
--------------------------------------------------------------------------------

local WIDGET_NAME = "Line of Fire Preview"
local OPTION_PREFIX = "line_of_fire_preview__"

local config = {
	viewMode = VIEW_TOGGLE,
	showPlacing = true,
	showSelected = true,
	unitTypes = {}, -- unit def name -> true/false, set with the Range button (only where it differs from the default)
	showObjects = true,
	targetHeight = 10,
	opacity = 0.18,
	maxRange = RANGE_CUTOFF_MAX,
}

local OPTIONS = {
	{
		key = "viewMode",
		type = "select",
		options = { "Toggle with F9", "Always on" },
		name = "Coverage view of all turrets",
		description = "Shade the line of fire of every finished turret of your team and allies on screen. F9 toggles it (or bind /lineoffire_view), or keep it always on.",
	},
	{
		key = "showPlacing",
		type = "bool",
		name = "When placing turrets",
		description = "Shade the range of a turret you are about to build, at the cursor.",
	},
	{
		key = "showSelected",
		type = "bool",
		name = "Selected units",
		description = "Shade the range of the selected unit when it is the only one selected. Turrets show by default; other units (tanks, bots, ships) once you turn on the Range button in their order menu, remembered per unit type.",
	},
	{
		key = "showObjects",
		type = "bool",
		name = "Wrecks and units in the way",
		description = "Shade orange where wrecks, trees, rocks or your own units would catch the shot. For the turret being placed or a single selected unit; enemy units aren't counted.",
	},
	{
		key = "targetHeight",
		type = "slider",
		min = 0,
		max = 60,
		step = 2,
		name = "Target height",
		description = "Height above the ground of the target's aim point. About 10 for small units, 30+ for large ones.",
	},
	{
		key = "maxRange",
		type = "slider",
		min = 500,
		max = RANGE_CUTOFF_MAX,
		step = 250,
		name = "Longest range shown",
		description = "Weapons with a longer range than this aren't shaded (Big Bertha 4650, Ragnarok 5750). At the maximum, every range is shown.",
	},
	{
		key = "opacity",
		type = "slider",
		min = 0.05,
		max = 0.5,
		step = 0.01,
		name = "Opacity",
		description = "How strongly the green, orange and red are drawn.",
	},
}

local registeredOptionIDs = nil
local updateCommandButton -- defined with the order menu button

--------------------------------------------------------------------------------
-- Locals
--------------------------------------------------------------------------------

local spGetActiveCommand = Spring.GetActiveCommand
local spGetGameFrame = Spring.GetGameFrame
local spGetMouseState = Spring.GetMouseState
local spTraceScreenRay = Spring.TraceScreenRay
local spPos2BuildPos = Spring.Pos2BuildPos
local spGetBuildFacing = Spring.GetBuildFacing
local spGetGroundHeight = Spring.GetGroundHeight
local spGetSelectedUnits = Spring.GetSelectedUnits
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitWeaponVectors = Spring.GetUnitWeaponVectors
local spGetUnitStates = Spring.GetUnitStates
local spIsGUIHidden = Spring.IsGUIHidden
local spGetUnitAllyTeam = Spring.GetUnitAllyTeam
local spGetUnitHealth = Spring.GetUnitHealth
local spGetMyAllyTeamID = Spring.GetMyAllyTeamID
local spGetTeamList = Spring.GetTeamList
local spGetTeamUnits = Spring.GetTeamUnits
local spGetCameraPosition = Spring.GetCameraPosition
local spIsSphereInView = Spring.IsSphereInView
local toggleKey = Spring.GetKeyCode and Spring.GetKeyCode(TOGGLE_KEY_NAME)

local mathFloor, mathMax, mathMin, mathSqrt = math.floor, math.max, math.min, math.sqrt

-- units and features in the way
local sp = {
	GetFeaturesInRectangle = Spring.GetFeaturesInRectangle,
	GetFeatureBlocking = Spring.GetFeatureBlocking,
	GetFeatureDefID = Spring.GetFeatureDefID,
	GetFeaturePosition = Spring.GetFeaturePosition,
	GetFeatureCollisionVolumeData = Spring.GetFeatureCollisionVolumeData,
	GetUnitsInRectangle = Spring.GetUnitsInRectangle,
	GetUnitBlocking = Spring.GetUnitBlocking,
	GetUnitNeutral = Spring.GetUnitNeutral,
	GetUnitCollisionVolumeData = Spring.GetUnitCollisionVolumeData,
}
local GL_INVERT = GL.INVERT or 0x150A

local LuaShader = gl.LuaShader
local InstanceVBOTable = gl.InstanceVBOTable

local unitInfoCache = {} -- unitDefID -> info or false
local gridVAOs = {} -- grid size -> VAO
local sources = {} -- what to draw this frame
local shader
local turrets = {} -- unitID -> true: finished turrets of your allyteam, for the coverage view
local objSource = nil -- the source checked for units and features in the way, this frame
local blocked = { list = nil, frame = -math.huge } -- display list of orange cells, and what it was made for
local viewOn = false

--------------------------------------------------------------------------------
-- Shaders
--------------------------------------------------------------------------------

local vsSrc = [[
#version 420
#line 10000

//__DEFINES__

layout(location = 0) in vec2 xyworld_xyfract;

uniform vec4 src_range;    // muzzle x, y, z; weapon range
uniform vec4 weaponParams; // kind (0 direct, 1 cannon, 2 never blocked), high trajectory, heightMod, blast radius
uniform vec4 ballistic;    // projectile speed, gravity (negative, per frame^2), range boost factor, height boost factor
uniform vec2 gridParams;   // grid extent as a share of range, line-of-fire samples
uniform float targetHeight;
uniform float mode;        // 0: range pass (no line-of-fire tracing), 1: line-of-fire pass, 2: color pass
uniform sampler2D heightmapTex;

out float v_inrange; // > 0 inside range
out float v_clear;   // 1 if the weapon can hit here

//__ENGINEUNIFORMBUFFERDEFS__

#line 11000

float groundAt(vec2 w) {
	vec2 uv = clamp(w, vec2(8.0), mapSize.xy - 8.0) / mapSize.xy;
	return textureLod(heightmapTex, uv, 0.0).x;
}

// CCannon::GetStaticRange2D
float cannonRange2D(float h) {
	float v = ballistic.x;
	float g = ballistic.y;
	float s2 = v * 0.7071067;
	float s2sq = s2 * s2;
	if (h < -100.0) {
		h *= ballistic.w;
	} else if (h < 0.0) {
		h *= (1.0 + (ballistic.w - 1.0) * (-h) / 100.0);
	}
	float root = s2sq + 2.0 * g * h;
	if (root < 0.0) return 0.0;
	return ballistic.z * (s2sq + s2 * sqrt(root)) / (-g);
}

// CWeapon::HaveFreeLineOfFire, ground part
float directClear(vec3 src, vec3 tgt) {
	vec3 d = tgt - src;
	if (dot(d, d) < 1.0) return 1.0;
	float steps = gridParams.y;
	for (float i = 1.0; i <= steps; i += 1.0) {
		vec3 p = src + d * (i / steps);
		if (groundAt(p.xz) > p.y) {
			// still fires if the ground hit is within the blast radius of the target
			return (distance(p, tgt) <= weaponParams.w) ? 1.0 : 0.0;
		}
	}
	return 1.0;
}

// CCannon::CalcWantedDir + CCannon::HaveFreeLineOfFire, ground part
float ballisticClear(vec3 src, vec3 tgt) {
	float v = ballistic.x;
	float g = ballistic.y;
	vec2 flatDiff = tgt.xz - src.xz;
	float dxz = length(flatDiff);
	if (dxz < 1.0) return 1.0;
	float dy = tgt.y - src.y;
	float DFsq = dxz * dxz;
	float Dsq = DFsq + dy * dy;
	float vsq = v * v;
	float root1 = vsq * vsq + 2.0 * vsq * g * dy - g * g * DFsq;
	if (root1 < 0.0) return 0.0; // too far for this projectile speed
	float root2 = 2.0 * DFsq * Dsq * (vsq + g * dy + ((weaponParams.y > 0.5) ? -1.0 : 1.0) * sqrt(root1));
	if (root2 <= 0.0) return 0.0;
	float Vxz = sqrt(root2) / (2.0 * Dsq);
	float Vy = Vxz * dy / dxz - dxz * g / (2.0 * Vxz);
	float len = length(vec2(Vxz, Vy));
	float vH = max(0.001, v * Vxz / len);
	float vV = v * Vy / len;
	float lin = (vV + g * 0.5) / vH; // (g * 0.5): discrete acceleration steps, as in the engine
	float qdr = (g * 0.5) / (vH * vH);
	vec2 dir = flatDiff / dxz;
	float checkDist = max(10.0, 0.9375 * dxz); // the engine skips the last 1/16
	float steps = gridParams.y;
	for (float i = 1.0; i <= steps; i += 1.0) {
		float x = checkDist * i / steps;
		if (groundAt(src.xz + dir * x) > src.y + lin * x + qdr * x * x) return 0.0;
	}
	return 1.0;
}

void main() {
	vec3 src = src_range.xyz;
	float range = src_range.w;

	vec3 ground;
	ground.xz = src.xz + xyworld_xyfract.xy * range * gridParams.x;
	ground.y = groundAt(ground.xz);

	vec3 tgt = vec3(ground.x, max(ground.y, 0.0) + targetHeight, ground.z);
	float dxz = length(tgt.xz - src.xz);
	float hd = (tgt.y - src.y) * weaponParams.z;

	float range2D;
	if (weaponParams.x > 0.5 && weaponParams.x < 1.5) {
		range2D = cannonRange2D(hd);
	} else {
		range2D = sqrt(max(range * range - hd * hd, 0.0));
	}
	v_inrange = range2D - dxz;

	v_clear = 0.0;
	if (mode > 0.5 && mode < 1.5 && v_inrange > -2.0 * range / 100.0 - 40.0) { // also just outside, so the edge interpolates cleanly
		if (weaponParams.x < 0.5) {
			v_clear = directClear(src, tgt);
		} else if (weaponParams.x < 1.5) {
			v_clear = ballisticClear(src, tgt);
		} else {
			v_clear = 1.0;
		}
	}

	gl_Position = cameraViewProj * vec4(ground.x, ground.y + 1.0, ground.z, 1.0);
}
]]

local fsSrc = [[
#version 420
#line 20000

//__ENGINEUNIFORMBUFFERDEFS__

uniform float mode; // 0: mark where in range, 1: mark where the weapon can hit, 2: color (stencil decides where)
uniform vec4 fillColor;

in float v_inrange;
in float v_clear;
out vec4 fragColor;

void main() {
	if (mode > 1.5) {
		fragColor = fillColor;
		return;
	}
	if (v_inrange < 0.0) discard;
	if (mode > 0.5 && v_clear < 0.5) discard;
	fragColor = vec4(1.0);
}
]]

local shaderSourceCache = {
	vsSrc = vsSrc,
	fsSrc = fsSrc,
	shaderName = "Line of Fire Preview GL4",
	uniformInt = { heightmapTex = 0 },
	uniformFloat = {
		src_range = { 0, 0, 0, 0 },
		weaponParams = { 0, 0, 0, 0 },
		ballistic = { 1, -0.1, 1, 1 },
		gridParams = { 1, 16 },
		targetHeight = 10,
		mode = 0,
		fillColor = { 0, 0, 0, 0 },
	},
	shaderConfig = {},
	forceupdate = true,
}

--------------------------------------------------------------------------------
-- Unit and weapon definitions
--------------------------------------------------------------------------------

local function weaponDamage(wd)
	local damages = wd.damages
	return (damages and damages[0]) or 0
end

-- Nukes (interceptable) and anti-nukes (interceptors) are never shown.
local function isNuclear(wd)
	return (wd.interceptor or 0) ~= 0 or (wd.targetable or 0) ~= 0
end

-- The weapon whose range is shown: the longest-ranged one that can attack ground.
-- Units whose longest-ranged weapon is a rocket (missiles, starburst, Juno) get none.
local ROCKET_TYPES = { MissileLauncher = true, StarburstLauncher = true }
local function pickWeapon(ud)
	local best
	for weaponNum, weapon in ipairs(ud.weapons or {}) do
		local wd = WeaponDefs[weapon.weaponDef]
		if wd and wd.canAttackGround ~= false and (wd.range or 0) > 0 and not wd.waterWeapon and not isNuclear(wd) then
			local kind
			if wd.type == "Cannon" then
				kind = KIND_BALLISTIC
			elseif ROCKET_TYPES[wd.type] then
				kind = "rocket"
			elseif DIRECT_TYPES[wd.type] then
				kind = KIND_DIRECT
			end
			if kind and weaponDamage(wd) > 0 and (not best or wd.range > best.range) then
				best = {
					weaponNum = weaponNum,
					kind = kind,
					range = wd.range,
					heightMod = wd.heightMod or 0.2,
					blastRadius = wd.damageAreaOfEffect or 0,
					highTrajectory = wd.highTrajectory or 0,
					noFeatureCollide = wd.noFeatureCollide and true or false,
					noFriendlyCollide = wd.noFriendlyCollide and true or false,
					noNeutralCollide = wd.noNeutralCollide and true or false,
				}
				if kind == KIND_BALLISTIC then
					-- engine: gravity = myGravity override or map gravity, in elmos per frame^2 (negative)
					local gravity = ((wd.myGravity or 0) ~= 0) and -wd.myGravity or -((Game.gravity or 120) / 900)
					local speed = mathMax(0.01, wd.projectilespeed or 0)
					-- CCannon::UpdateRange
					local flatMax = speed * speed / -gravity
					local rangeBoost = mathMin(1, mathMax(0, wd.range / flatMax))
					local heightBoost = wd.heightBoostFactor or -1
					if heightBoost < 0 and rangeBoost > 0 then
						heightBoost = (2 - rangeBoost) / mathSqrt(rangeBoost)
					end
					best.speed, best.gravity = speed, gravity
					best.rangeBoost, best.heightBoost = rangeBoost, heightBoost
				end
			end
		end
	end
	if best and best.kind == "rocket" then
		return nil
	end
	return best
end

local function getUnitInfo(unitDefID)
	local info = unitInfoCache[unitDefID]
	if info == nil then
		info = false
		local ud = UnitDefs[unitDefID]
		local weapon = ud and pickWeapon(ud)
		if weapon then
			local static = (ud.isImmobile or ud.isBuilding) and true or false
			if static or not ud.canFly then
				info = {
					weapon = weapon,
					isTurret = static,
					isMobile = not static,
					muzzleHeight = mathMax(10, (ud.height or 20) * MUZZLE_HEIGHT_FRACTION),
					floats = ud.floatOnWater and true or false,
				}
			end
		end
		unitInfoCache[unitDefID] = info
	end
	return info
end

--------------------------------------------------------------------------------
-- What to draw
--------------------------------------------------------------------------------

local function addSource(x, y, z, weapon, high)
	sources[#sources + 1] = { x = x, y = y, z = z, weapon = weapon, high = high }
end

-- Muzzle position and arc of an existing unit's previewed weapon.
local function unitSource(unitID, info)
	local weapon = info.weapon
	local x, y, z = nil, nil, nil
	if spGetUnitWeaponVectors then
		x, y, z = spGetUnitWeaponVectors(unitID, weapon.weaponNum)
	end
	if not x then
		local ux, uy, uz = spGetUnitPosition(unitID)
		if not ux then
			return nil
		end
		x, y, z = ux, uy + info.muzzleHeight, uz
	end
	local high = weapon.highTrajectory == 1
	if weapon.highTrajectory == 2 and spGetUnitStates then
		local states = spGetUnitStates(unitID)
		high = (states and states.trajectory) and true or false
	end
	return x, y, z, high
end

--------------------------------------------------------------------------------
-- Units and features in the way (CPU)
--------------------------------------------------------------------------------

local obj = { x = {}, y = {}, z = {}, r = {}, h = {}, n = 0 }
local cell = { ang = {}, dist = {}, lin = {}, qdr = {}, col = {}, row = {}, hit = {}, nextInBin = {}, n = 0 }
local binHead = {} -- angle bin -> first cell in it (cells chained through cell.nextInBin)

local function addObject(mx, my, mz, sx, sy, sz, ox, oy, oz, ignoreHits)
	if not (mx and sx) or ignoreHits or (sx <= 0 and sz <= 0) then
		return
	end
	local n = obj.n + 1
	obj.n = n
	obj.x[n], obj.y[n], obj.z[n] = mx + (ox or 0), my + (oy or 0), mz + (oz or 0)
	obj.r[n] = mathMax(sx, sz) * 0.5
	obj.h[n] = sy * 0.5
end

-- featureID -> { x, y, z, r, h } or false (passes through); features don't move, so this is kept
-- until the feature is destroyed
local featureCache = {}

local function featureVolume(featureID)
	local cached = featureCache[featureID]
	if cached == nil then
		cached = false
		local _, _, projectiles = sp.GetFeatureBlocking(featureID)
		local def = FeatureDefs[sp.GetFeatureDefID(featureID) or -1]
		if projectiles ~= false and not (def and def.geoThermal) then
			local _, _, _, mx, my, mz = sp.GetFeaturePosition(featureID, true)
			local sx, sy, sz, ox, oy, oz, _, _, _, ignoreHits = sp.GetFeatureCollisionVolumeData(featureID)
			if mx and sx and not ignoreHits and (sx > 0 or sz > 0) then
				cached = { mx + (ox or 0), my + (oy or 0), mz + (oz or 0), mathMax(sx, sz) * 0.5, sy * 0.5 }
			end
		end
		featureCache[featureID] = cached
	end
	return cached
end

-- Features and allied/neutral units near the source that the weapon's projectile would hit.
local function gatherObjects(source, reach)
	obj.n = 0
	local weapon = source.weapon
	local x0, z0 = source.x - reach, source.z - reach
	local x1, z1 = source.x + reach, source.z + reach
	if not weapon.noFeatureCollide and sp.GetFeaturesInRectangle then
		local features = sp.GetFeaturesInRectangle(x0, z0, x1, z1) or {}
		local ox, oy, oz, orad, ohalf = obj.x, obj.y, obj.z, obj.r, obj.h
		local n = obj.n
		for i = 1, #features do
			local v = featureVolume(features[i])
			if v then
				n = n + 1
				ox[n], oy[n], oz[n], orad[n], ohalf[n] = v[1], v[2], v[3], v[4], v[5]
			end
		end
		obj.n = n
	end
	if not (weapon.noFriendlyCollide and weapon.noNeutralCollide) and sp.GetUnitsInRectangle then
		local units = sp.GetUnitsInRectangle(x0, z0, x1, z1) or {}
		for i = 1, #units do
			local unitID = units[i]
			if unitID ~= source.unitID then
				local counts
				if sp.GetUnitNeutral and sp.GetUnitNeutral(unitID) then
					counts = not weapon.noNeutralCollide
				else
					counts = spGetUnitAllyTeam(unitID) == source.allyTeam and not weapon.noFriendlyCollide
				end
				if counts then
					local _, _, projectiles = sp.GetUnitBlocking(unitID)
					local bx, by, bz, mx, my, mz = spGetUnitPosition(unitID, true)
					-- aircraft in the air only cross the path for a moment; landed ones count
					local def = UnitDefs[spGetUnitDefID(unitID) or -1]
					local airborne = def and def.canFly and by and by - mathMax(spGetGroundHeight(bx, bz), 0) > AIRBORNE_HEIGHT
					if projectiles ~= false and not airborne then
						local sx, sy, sz, ox, oy, oz, _, _, _, ignoreHits = sp.GetUnitCollisionVolumeData(unitID)
						addObject(mx, my, mz, sx, sy, sz, ox, oy, oz, ignoreHits)
					end
				end
			end
		end
	end
end

-- Path height y(x) = src.y + lin*x + qdr*x^2 at horizontal distance x toward a target d away
-- and dy above the muzzle (same as the shader). nil if a cannon can't reach it.
local function pathCoeffs(weapon, high, d, dy)
	if weapon.kind ~= KIND_BALLISTIC then
		return dy / d, 0
	end
	local v, g = weapon.speed, weapon.gravity
	local DFsq = d * d
	local Dsq = DFsq + dy * dy
	local vsq = v * v
	local root1 = vsq * vsq + 2 * vsq * g * dy - g * g * DFsq
	if root1 < 0 then
		return nil
	end
	local root2 = 2 * DFsq * Dsq * (vsq + g * dy + (high and -1 or 1) * mathSqrt(root1))
	if root2 <= 0 then
		return nil
	end
	local Vxz = mathSqrt(root2) / (2 * Dsq)
	local Vy = Vxz * dy / d - d * g / (2 * Vxz)
	local len = mathSqrt(Vxz * Vxz + Vy * Vy)
	local vH = mathMax(0.001, v * Vxz / len)
	local vV = v * Vy / len
	return (vV + g * 0.5) / vH, (g * 0.5) / (vH * vH)
end

local function angleBin(a)
	local b = mathFloor((a + math.pi) / (2 * math.pi) * OBJ_ANGLE_BINS)
	if b < 0 then
		b = b + OBJ_ANGLE_BINS
	elseif b >= OBJ_ANGLE_BINS then
		b = b - OBJ_ANGLE_BINS
	end
	return b
end

-- Mark the cells whose path passes through object j.
local function testObject(j, sx, sy, sz, blast)
	local ox, oz, r = obj.x[j], obj.z[j], obj.r[j]
	local dx, dz = ox - sx, oz - sz
	local d = mathSqrt(dx * dx + dz * dz)
	if d <= r then
		return -- the muzzle is inside it (the source itself, its base)
	end
	local theta = math.atan2(dz, dx)
	local delta = math.asin(mathMin(1, r / d))
	local cosT, sinT = dx / d, dz / d
	local bottom, top = obj.y[j] - obj.h[j], obj.y[j] + obj.h[j]
	local cellAng, cellDist, cellHit, nextInBin = cell.ang, cell.dist, cell.hit, cell.nextInBin
	local first = angleBin(theta - delta)
	local bins = (angleBin(theta + delta) - first) % OBJ_ANGLE_BINS
	for i = 0, bins do
		local k = binHead[(first + i) % OBJ_ANGLE_BINS]
		while k do
			local dist = cellDist[k]
			if not cellHit[k] and dist > d - r then
				-- distance along the cell's path to the object's center, and off it
				local ca = cellAng[k]
				local ux, uz = math.cos(ca), math.sin(ca)
				local along = dx * ux + dz * uz
				local perp = math.abs(dx * uz - dz * ux)
				if perp < r then
					local half = mathSqrt(r * r - perp * perp)
					local a, b = mathMax(0, along - half), mathMin(dist, along + half)
					-- a hit within the blast radius of the target still counts
					if a < b and dist - a > blast then
						local lin, qdr = cell.lin[k], cell.qdr[k]
						local ya, yb = sy + lin * a + qdr * a * a, sy + lin * b + qdr * b * b
						local ymin, ymax = mathMin(ya, yb), mathMax(ya, yb)
						if qdr ~= 0 then
							local xv = -lin / (2 * qdr) -- apex of the parabola
							if xv > a and xv < b then
								local yv = sy + lin * xv + qdr * xv * xv
								ymin, ymax = mathMin(ymin, yv), mathMax(ymax, yv)
							end
						end
						if ymin <= top and ymax >= bottom then
							cellHit[k] = true
						end
					end
				end
			end
			k = nextInBin[k]
		end
	end
end

local function buildBlockedList(source, reach, size, count)
	local corners = {}
	local function corner(col, row)
		local key = row * (count + 1) + col
		local y = corners[key]
		if not y then
			y = spGetGroundHeight(source.x - reach + col * size, source.z - reach + row * size) + 1
			corners[key] = y
		end
		return y
	end
	local any = false
	for k = 1, cell.n do
		if cell.hit[k] then
			any = true
			break
		end
	end
	if not any then
		return nil
	end
	return gl.CreateList(function()
		gl.BeginEnd(GL.TRIANGLES, function()
			for k = 1, cell.n do
				if cell.hit[k] then
					local col, row = cell.col[k], cell.row[k]
					local xa, za = source.x - reach + col * size, source.z - reach + row * size
					local xb, zb = xa + size, za + size
					local y00, y10 = corner(col, row), corner(col + 1, row)
					local y01, y11 = corner(col, row + 1), corner(col + 1, row + 1)
					gl.Vertex(xa, y00, za)
					gl.Vertex(xb, y10, za)
					gl.Vertex(xb, y11, zb)
					gl.Vertex(xa, y00, za)
					gl.Vertex(xb, y11, zb)
					gl.Vertex(xa, y01, zb)
				end
			end
		end)
	end)
end

-- Grid points around the source, with the path to a target at each (kept until the source moves).
local function buildCells(source)
	local weapon = source.weapon
	local meshScale = (weapon.kind == KIND_BALLISTIC) and BALLISTIC_MESH_SCALE or DIRECT_MESH_SCALE
	local reach = weapon.range * meshScale
	local count = mathMin(OBJ_MAX_CELLS, mathMax(8, math.ceil(2 * reach / OBJ_MIN_CELL)))
	local size = 2 * reach / count
	local sx, sy, sz = source.x, source.y, source.z
	local targetHeight = config.targetHeight
	local mapX, mapZ = Game.mapSizeX, Game.mapSizeZ
	for b = 0, OBJ_ANGLE_BINS - 1 do
		binHead[b] = nil
	end
	local n = 0
	for row = 0, count - 1 do
		local z = sz - reach + (row + 0.5) * size
		if z >= 0 and z <= mapZ then
			for col = 0, count - 1 do
				local x = sx - reach + (col + 0.5) * size
				if x >= 0 and x <= mapX then
					local dx, dz = x - sx, z - sz
					local d = mathSqrt(dx * dx + dz * dz)
					if d >= 1 and d <= reach then
						local ty = mathMax(spGetGroundHeight(x, z), 0) + targetHeight
						local lin, qdr = pathCoeffs(weapon, source.high, d, ty - sy)
						if lin then
							n = n + 1
							local a = math.atan2(dz, dx)
							cell.ang[n], cell.dist[n] = a, d
							cell.lin[n], cell.qdr[n] = lin, qdr
							cell.col[n], cell.row[n] = col, row
							local b = angleBin(a)
							cell.nextInBin[n] = binHead[b]
							binHead[b] = n
						end
					end
				end
			end
		end
	end
	cell.n = n
	return reach, size, count
end

-- Mark the cells whose path from the source is caught by a unit or feature.
local function markObjects(source, reach)
	for k = 1, cell.n do
		cell.hit[k] = false
	end
	gatherObjects(source, reach)
	local blast = source.weapon.blastRadius
	for j = 1, obj.n do
		testObject(j, source.x, source.y, source.z, blast)
	end
end

local function computeBlocked(source)
	local reach, size, count = buildCells(source)
	markObjects(source, reach)
	return buildBlockedList(source, reach, size, count)
end

local getTimer = Spring.GetTimerMicros or Spring.GetTimer
local timerMicros = Spring.GetTimerMicros ~= nil

local function clearBlocked()
	if blocked.list then
		gl.DeleteList(blocked.list)
	end
	blocked.list = nil
	blocked.source = nil
	blocked.nextObject = nil
end

local function sameSource(a, b)
	if not (a and b and a.weapon == b.weapon and a.high == b.high and a.unitID == b.unitID) then
		return false
	end
	if a.unitID and a.baseX and b.baseX then
		-- a unit's muzzle swings as it aims: go by where the unit stands
		return math.abs(a.baseX - b.baseX) < 1 and math.abs(a.baseZ - b.baseZ) < 1
	end
	return math.abs(a.x - b.x) < 1 and math.abs(a.y - b.y) < 1 and math.abs(a.z - b.z) < 1
end

local function startPass(source)
	for k = 1, cell.n do
		cell.hit[k] = false
	end
	gatherObjects(source, blocked.reach)
	blocked.nextObject = 1
end

-- Test objects until the frame's time budget runs out. True when all are done.
local function continuePass(source)
	local t0 = getTimer and getTimer()
	local blast = source.weapon.blastRadius
	local sx, sy, sz = source.x, source.y, source.z
	local j = blocked.nextObject
	local n = obj.n
	while j <= n do
		testObject(j, sx, sy, sz, blast)
		j = j + 1
		if j % 64 == 0 and t0 and Spring.DiffTimers(getTimer(), t0, true, timerMicros) > OBJ_BUDGET_MS then
			blocked.nextObject = j
			return false
		end
	end
	blocked.nextObject = nil
	return true
end

-- While the source moves (cursor, mobile artillery) nothing is checked or shown; once it stays put
-- for a frame the grid is rebuilt and objects are tested over the next frames, then every
-- OBJ_REFRESH_FRAMES.
local function updateBlocked()
	local source = objSource
	if not (config.showObjects and source and gl.StencilOp and gl.CreateList) then
		clearBlocked()
		blocked.prev = nil
		return
	end
	blocked.tick = (blocked.tick or 0) + 1
	if blocked.tick % FEATURE_CACHE_FRAMES == 0 then
		featureCache = {}
	end
	local frame = blocked.tick
	local still = sameSource(blocked.prev, source)
	blocked.prev = source

	if not (sameSource(blocked.source, source) and blocked.targetHeight == config.targetHeight) then
		clearBlocked() -- the old orange is in the wrong place
		if not still then
			return
		end
		blocked.reach, blocked.size, blocked.count = buildCells(source)
		blocked.source, blocked.targetHeight = source, config.targetHeight
		startPass(source)
		blocked.frame = frame
	elseif not blocked.nextObject and frame - blocked.frame >= OBJ_REFRESH_FRAMES then
		startPass(source) -- only units and features may have changed
		blocked.frame = frame
	end

	if blocked.nextObject and continuePass(source) then
		local list = buildBlockedList(source, blocked.reach, blocked.size, blocked.count)
		if blocked.list then
			gl.DeleteList(blocked.list)
		end
		blocked.list = list
	end
end

-- Whether the selected-unit preview is on for this unit type: the Range button's choice, or by
-- default on for turrets and off for everything else.
local function typeEnabled(unitDefID, info)
	local ud = UnitDefs[unitDefID]
	local choice = ud and config.unitTypes[ud.name]
	if choice == nil then
		return info.isTurret
	end
	return choice
end

local function setTypeEnabled(unitDefID, info, on)
	local ud = UnitDefs[unitDefID]
	if ud then
		if on == info.isTurret then
			config.unitTypes[ud.name] = nil -- back to the default
		else
			config.unitTypes[ud.name] = on
		end
	end
end

-- /lineoffire_debug: what the wreck and unit check sees right now
local function debugReport()
	local source = objSource
	if not source then
		Spring.Echo("Line of Fire Preview debug: nothing checked for wrecks/units (place a turret or select one unit with the Range button on)")
		return
	end
	local hits = 0
	for k = 1, cell.n do
		if cell.hit[k] then
			hits = hits + 1
		end
	end
	Spring.Echo(string.format(
		"Line of Fire Preview debug: range %d, grid points %d, wrecks/units found %d, points caught %d, orange drawn %s, check %s, option %s",
		source.weapon.range, cell.n, obj.n, hits, blocked.list and "yes" or "no",
		blocked.nextObject and "in progress" or (blocked.source and "done" or "waiting for the unit to stay put"),
		config.showObjects and "on" or "off"))
end

local function rangeShown(weapon)
	return config.maxRange >= RANGE_CUTOFF_MAX or weapon.range <= config.maxRange
end

local function viewActive()
	return config.viewMode == VIEW_ALWAYS or viewOn
end

local function collectSources()
	for i = #sources, 1, -1 do
		sources[i] = nil
	end
	objSource = nil

	if config.showPlacing then
		local _, cmdID = spGetActiveCommand()
		if (cmdID == nil or cmdID >= 0) and spGetGameFrame() <= 0 then
			-- before the game starts, builds are placed through BAR's pregame build widget, not an
			-- active command (only then: it keeps its picked unit after the game starts)
			local pregameBuild = WG["pregame-build"]
			local pregameDefID = pregameBuild and pregameBuild.getPreGameDefID and pregameBuild.getPreGameDefID()
			if pregameDefID then
				cmdID = -pregameDefID
			end
		end
		if cmdID and cmdID < 0 then
			local unitDefID = -cmdID
			local info = getUnitInfo(unitDefID)
			if info and info.isTurret and rangeShown(info.weapon) then
				local mx, my = spGetMouseState()
				local _, pos = spTraceScreenRay(mx, my, true)
				if pos then
					local bx, by, bz = spPos2BuildPos(unitDefID, pos[1], pos[2], pos[3], spGetBuildFacing())
					if bx then
						local gy = spGetGroundHeight(bx, bz)
						if info.floats then
							gy = mathMax(gy, 0)
						end
						addSource(bx, gy + info.muzzleHeight, bz, info.weapon, info.weapon.highTrajectory == 1)
						if info.weapon.kind ~= KIND_CLEAR then
							objSource = sources[#sources]
							objSource.allyTeam = spGetMyAllyTeamID()
						end
					end
				end
			end
		end
	end

	local added = {}
	if config.showSelected then
		-- only with exactly one unit selected; nothing for a multi-unit selection
		local selected = spGetSelectedUnits()
		if #selected == 1 then
			local unitID = selected[1]
			local unitDefID = spGetUnitDefID(unitID)
			local info = getUnitInfo(unitDefID)
			if info and typeEnabled(unitDefID, info) and rangeShown(info.weapon) then
				local x, y, z, high = unitSource(unitID, info)
				if x then
					addSource(x, y, z, info.weapon, high)
					added[unitID] = true
					if not objSource and info.weapon.kind ~= KIND_CLEAR then
						objSource = sources[#sources]
						objSource.unitID = unitID
						-- the muzzle moves as the turret aims; the base tells whether the unit moved
						local baseX, _, baseZ = spGetUnitPosition(unitID)
						objSource.baseX, objSource.baseZ = baseX, baseZ
						objSource.allyTeam = spGetUnitAllyTeam(unitID)
					end
				end
			end
		end
	end

	if viewActive() then
		-- every turret on screen, nearest to the camera first
		local camX, camY, camZ = spGetCameraPosition()
		local candidates = {}
		for unitID in pairs(turrets) do
			if not added[unitID] then
				local info = getUnitInfo(spGetUnitDefID(unitID))
				if info and rangeShown(info.weapon) then
					local x, y, z, high = unitSource(unitID, info)
					if x and spIsSphereInView(x, y, z, info.weapon.range) then
						local dx, dy, dz = x - camX, y - camY, z - camZ
						candidates[#candidates + 1] = {
							dist = dx * dx + dy * dy + dz * dz,
							x = x,
							y = y,
							z = z,
							weapon = info.weapon,
							high = high,
						}
					end
				end
			end
		end
		table.sort(candidates, function(a, b)
			return a.dist < b.dist
		end)
		for i = 1, mathMin(#candidates, MAX_VIEW_SOURCES) do
			local c = candidates[i]
			addSource(c.x, c.y, c.z, c.weapon, c.high)
		end
	end
end

--------------------------------------------------------------------------------
-- Coverage view: turrets of your allyteam
--------------------------------------------------------------------------------

local function considerTurret(unitID, unitDefID, finished)
	turrets[unitID] = nil
	local info = unitDefID and getUnitInfo(unitDefID)
	if not (info and info.isTurret) then
		return
	end
	if spGetUnitAllyTeam(unitID) ~= spGetMyAllyTeamID() then
		return
	end
	if not finished then
		local _, _, _, _, buildProgress = spGetUnitHealth(unitID)
		if buildProgress and buildProgress < 1 then
			return -- added by UnitFinished
		end
	end
	turrets[unitID] = true
end

local function rescanTurrets()
	turrets = {}
	for _, teamID in ipairs(spGetTeamList(spGetMyAllyTeamID()) or {}) do
		for _, unitID in ipairs(spGetTeamUnits(teamID) or {}) do
			considerTurret(unitID, spGetUnitDefID(unitID))
		end
	end
end

local function toggleView()
	if config.viewMode == VIEW_ALWAYS then
		Spring.Echo("Line of Fire Preview: the coverage view is set to always on (Settings > Plugin)")
		return
	end
	viewOn = not viewOn
	Spring.Echo("Line of Fire Preview: coverage view " .. (viewOn and "on" or "off"))
end

local function getGridVAO(gridSize)
	local vao = gridVAOs[gridSize]
	if not vao then
		local vbo = InstanceVBOTable.makePlaneVBO(1, 1, gridSize)
		local ibo = InstanceVBOTable.makePlaneIndexVBO(gridSize, gridSize, true)
		vao = gl.GetVAO()
		vao:AttachVertexBuffer(vbo)
		vao:AttachIndexBuffer(ibo)
		gridVAOs[gridSize] = vao
	end
	return vao
end

local function drawSource(source)
	do
		local weapon = source.weapon
		local meshScale = (weapon.kind == KIND_BALLISTIC) and BALLISTIC_MESH_SCALE or DIRECT_MESH_SCALE
		local gridSize = mathMin(MAX_GRID, mathMax(MIN_GRID, mathFloor(2 * weapon.range * meshScale / CELL_SIZE)))
		local steps = mathMin(MAX_STEPS, mathMax(MIN_STEPS, mathFloor(weapon.range / STEP_SIZE)))
		shader:SetUniform("src_range", source.x, source.y, source.z, weapon.range)
		shader:SetUniform("weaponParams", weapon.kind, source.high and 1 or 0, weapon.heightMod, weapon.blastRadius)
		if weapon.kind == KIND_BALLISTIC then
			shader:SetUniform("ballistic", weapon.speed, weapon.gravity, weapon.rangeBoost, weapon.heightBoost)
		end
		shader:SetUniform("gridParams", meshScale, steps)
		getGridVAO(gridSize):DrawElements(GL.TRIANGLES)
	end
end

local function drawSources(mode, except)
	shader:SetUniform("mode", mode)
	for i = 1, #sources do
		if sources[i] ~= except then
			drawSource(sources[i])
		end
	end
end

-- Color where the stencil equals ref (under mask), drawing each source's mesh; the stencil is
-- cleared where colored, so spots where meshes overlap are colored once.
local function colorGround(ref, mask, r, g, b, alphaScale)
	gl.StencilFunc(GL.EQUAL, ref, mask)
	shader:SetUniform("fillColor", r, g, b, mathMin(1, config.opacity * (alphaScale or 1)))
	if gl.StencilOp then
		gl.StencilMask(7)
		gl.StencilOp(GL.KEEP, GL.KEEP, GL.ZERO)
	else
		gl.StencilMask(0)
	end
	drawSources(2)
end

--------------------------------------------------------------------------------
-- Options registration
--------------------------------------------------------------------------------

local function registerOptions()
	if registeredOptionIDs then
		return
	end
	if not (WG["options"] and WG["options"].addOptions) then
		return
	end
	local options, ids = {}, {}
	for _, spec in ipairs(OPTIONS) do
		local key = spec.key
		local option = {
			id = OPTION_PREFIX .. key,
			widgetname = WIDGET_NAME,
			name = spec.name,
			description = spec.description,
			type = spec.type,
			value = config[key],
			onchange = function(_, value)
				config[key] = value
				if key == "showSelected" then
					updateCommandButton()
				end
			end,
		}
		if spec.type == "slider" then
			option.min, option.max, option.step = spec.min, spec.max, spec.step
		elseif spec.type == "select" then
			option.options = spec.options
		end
		options[#options + 1] = option
		ids[#ids + 1] = option.id
	end
	WG["options"].addOptions(options)
	registeredOptionIDs = ids
end

local function unregisterOptions()
	if registeredOptionIDs and WG["options"] and WG["options"].removeOptions then
		WG["options"].removeOptions(registeredOptionIDs)
	end
	registeredOptionIDs = nil
end

-- a setting changed elsewhere (the order menu button): re-list the options so they match
local function refreshOptions()
	if registeredOptionIDs then
		unregisterOptions()
		registerOptions()
	end
end

--------------------------------------------------------------------------------
-- Order menu button
--------------------------------------------------------------------------------

-- Labels for the order menu, which looks them up as commands.<label>
local function loadCommandStrings()
	local ok, i18n = pcall(function()
		return (BAR and BAR.I18N) or Spring.I18N
	end)
	if ok and type(i18n) == "table" and i18n.load then
		pcall(i18n.load, { en = { commands = COMMAND_STRINGS } })
	end
end

-- Redraw the order menu so the button shows the current state.
updateCommandButton = function()
	if Spring.ForceLayoutUpdate then
		Spring.ForceLayoutUpdate()
	end
end

local buttonTypes = {} -- unit def IDs in the selection the button applies to, first one decides its state

function widget:CommandsChanged()
	for i = #buttonTypes, 1, -1 do
		buttonTypes[i] = nil
	end
	if not config.showSelected then
		return
	end
	local selected = spGetSelectedUnits()
	local seen = {}
	for i = 1, mathMin(#selected, 400) do
		local unitDefID = spGetUnitDefID(selected[i])
		if unitDefID and not seen[unitDefID] then
			seen[unitDefID] = true
			if getUnitInfo(unitDefID) then
				buttonTypes[#buttonTypes + 1] = unitDefID
			end
		end
	end
	local first = buttonTypes[1]
	if first then
		local on = typeEnabled(first, getUnitInfo(first))
		local customCommands = widgetHandler.customCommands
		customCommands[#customCommands + 1] = {
			id = CMD_LINE_OF_FIRE,
			type = CMDTYPE.ICON_MODE,
			name = "Range",
			action = CMD_LINE_OF_FIRE_ACTION,
			tooltip = COMMAND_STRINGS.lineoffire_select_tooltip,
			params = { on and "1" or "0", "lineoffire_off", "lineoffire_on" },
		}
	end
end

-- The button never reaches the units: it only switches the preview.
function widget:CommandNotify(cmdID, cmdParams)
	if cmdID ~= CMD_LINE_OF_FIRE then
		return false
	end
	-- each click flips the state kept here (the state number the engine passes is not relied on)
	local first = buttonTypes[1]
	if not first then
		return true
	end
	local on = not typeEnabled(first, getUnitInfo(first))
	local names = {}
	for i = 1, #buttonTypes do
		local unitDefID = buttonTypes[i]
		setTypeEnabled(unitDefID, getUnitInfo(unitDefID), on)
		local ud = UnitDefs[unitDefID]
		if #names < 4 and ud then
			names[#names + 1] = ud.translatedHumanName or ud.humanName or ud.name
		end
	end
	if #buttonTypes > #names then
		names[#names + 1] = "..."
	end
	Spring.Echo("Line of Fire Preview: range " .. (on and "on" or "off") .. " for " .. table.concat(names, ", "))
	updateCommandButton()
	return true
end

--------------------------------------------------------------------------------
-- Call-ins
--------------------------------------------------------------------------------

function widget:Initialize()
	if not (gl.CreateShader and LuaShader and InstanceVBOTable) then
		Spring.Echo("[Line of Fire Preview] GL4 shaders not available, removing widget.")
		widgetHandler:RemoveWidget()
		return
	end
	shader = LuaShader.CheckShaderUpdates(shaderSourceCache)
	if not shader then
		Spring.Echo("[Line of Fire Preview] Shader compilation failed, removing widget.")
		widgetHandler:RemoveWidget()
		return
	end
	registerOptions()
	loadCommandStrings()
	widgetHandler.actionHandler:AddAction(self, VIEW_ACTION, toggleView, nil, "t")
	widgetHandler.actionHandler:AddAction(self, "lineoffire_debug", debugReport, nil, "t")
	rescanTurrets()
	updateCommandButton()
end

function widget:Shutdown()
	clearBlocked()
	unregisterOptions()
	updateCommandButton() -- the button goes with the widget
	widgetHandler.actionHandler:RemoveAction(self, VIEW_ACTION)
	widgetHandler.actionHandler:RemoveAction(self, "lineoffire_debug")
	for size, vao in pairs(gridVAOs) do
		if vao.Delete then
			vao:Delete()
		end
		gridVAOs[size] = nil
	end
end

function widget:KeyPress(key, mods, isRepeat)
	if toggleKey and key == toggleKey and not isRepeat and not (mods.ctrl or mods.alt or mods.meta or mods.shift) then
		toggleView()
		return true
	end
	return false
end

function widget:UnitFinished(unitID, unitDefID)
	considerTurret(unitID, unitDefID, true)
end

function widget:UnitGiven(unitID, unitDefID)
	considerTurret(unitID, unitDefID)
end

function widget:UnitTaken(unitID, unitDefID)
	considerTurret(unitID, unitDefID)
end

function widget:FeatureCreated(featureID)
	featureCache[featureID] = nil
end

function widget:FeatureDestroyed(featureID)
	featureCache[featureID] = nil
end

function widget:UnitDestroyed(unitID)
	turrets[unitID] = nil
end

function widget:PlayerChanged()
	rescanTurrets()
end

function widget:Update()
	-- Settings may load after this widget; keep trying until the options are listed
	if not registeredOptionIDs then
		registerOptions()
	end
end

function widget:DrawWorld()
	if spIsGUIHidden() or (WG["topbar"] and WG["topbar"].showingQuit and WG["topbar"].showingQuit()) then
		return
	end
	collectSources()
	updateBlocked()
	if #sources == 0 then
		return
	end

	-- Mark the stencil buffer: bit 2 where in range, bit 1 where a weapon can hit
	gl.DepthTest(false)
	gl.Culling(false)
	gl.Texture(0, "$heightmap")
	shader:Activate()
	shader:SetUniform("targetHeight", config.targetHeight)

	gl.Clear(GL.STENCIL_BUFFER_BIT)
	gl.StencilTest(true)
	if gl.StencilOp then
		gl.StencilOp(GL.KEEP, GL.KEEP, GL.REPLACE)
	end
	gl.ColorMask(false, false, false, false)
	gl.Blending(false)

	gl.StencilMask(2)
	gl.StencilFunc(GL.ALWAYS, 2, 2)
	drawSources(0)

	gl.StencilMask(1)
	gl.StencilFunc(GL.ALWAYS, 1, 1)
	if blocked.list and objSource then
		-- this source first; where units or features catch its shot, swap bit 1 for bit 4
		-- (only where bit 1 is set, so terrain-blocked spots stay red); then the others,
		-- which can set bit 1 again where they can hit
		shader:SetUniform("mode", 1)
		drawSource(objSource)
		shader:Deactivate()
		gl.Texture(0, false)
		gl.StencilMask(5)
		gl.StencilFunc(GL.EQUAL, 1, 5)
		gl.StencilOp(GL.KEEP, GL.KEEP, GL_INVERT)
		gl.CallList(blocked.list)
		gl.StencilOp(GL.KEEP, GL.KEEP, GL.REPLACE)
		gl.Texture(0, "$heightmap")
		shader:Activate()
		gl.StencilMask(1)
		gl.StencilFunc(GL.ALWAYS, 1, 1)
		drawSources(1, objSource)
	else
		drawSources(1)
	end

	-- Color the ground: green where some weapon can hit, orange where units or features
	-- catch the shot, red where in range but terrain blocks it
	gl.ColorMask(true, true, true, true)
	gl.Blending(GL.SRC_ALPHA, GL.ONE_MINUS_SRC_ALPHA)

	colorGround(3, 3, 0, 1, 0)
	colorGround(6, 7, 1, 0.65, 0, ORANGE_ALPHA_SCALE)
	colorGround(2, 7, 1, 0, 0)

	shader:Deactivate()
	gl.Texture(0, false)

	if gl.StencilOp then
		gl.StencilOp(GL.KEEP, GL.KEEP, GL.REPLACE)
	end
	gl.StencilTest(false)
	gl.StencilMask(255)
	gl.Color(1, 1, 1, 1)
	gl.DepthTest(true)
end

--------------------------------------------------------------------------------
-- Saved settings
--------------------------------------------------------------------------------

function widget:GetConfigData()
	local data = {}
	for k, v in pairs(config) do
		data[k] = v
	end
	data.configVersion = CONFIG_VERSION
	return data
end

function widget:SetConfigData(data)
	if type(data) ~= "table" then
		return
	end
	local current = data.configVersion == CONFIG_VERSION
	for k, default in pairs(config) do
		-- version 2 saved the selected-unit preview as off by default: start over from on
		if type(data[k]) == type(default) and (current or k ~= "showSelected") then
			config[k] = data[k]
		end
	end
	local types = {}
	for name, on in pairs(type(config.unitTypes) == "table" and config.unitTypes or {}) do
		if type(name) == "string" and type(on) == "boolean" then
			types[name] = on
		end
	end
	config.unitTypes = types
end
