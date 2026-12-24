-- ============================================================
--  EVENT TESTER v0.7 (Step 1) | FlyWithLua NG for X-Plane 11
--  Aircraft: Zibo 737-800 mod (falls back to standard datarefs)
--  Event 1: Engine failure on takeoff (V1 cut)
--  Event 2: Captain ASI 10 kts high (ramp 5 s, hold) - needs the Zibo xlua add-on
--           zibo_addon/B738.a_0_event_tester (installed in the aircraft's xlua scripts)
--  Event 3: Zibo built-in Rapid depressurization (EFB Air System Failures)
--  Event 4: Manual cabin altitude ramp to FO altitude over 3 s, then hold
--  v0.2: instant fuel cut + flight-model IAS (fixes late failure feel)
--  v0.3: display FMC V1 / VR / V2 for Justin to verify against CDU
--  v0.4: Captain airspeed disagreement event (altitude trigger)
--  v0.4.1: ASI override uses immediate set() + after-physics write (Zibo was overwriting)
--  v0.4.2: write Captain ASI via XPLM in draw callback (beats Zibo overwrite)
--  v0.4.3: ASI truth = FO gauge (not flight-model IAS; override can corrupt FM IAS)
--  v0.4.4: PFD digit readback in debug
--  v0.4.5: write Capt ASI from native AfterFlightModel loop so Zibo PFD digits follow it
--  v0.5.0: Captain ASI event now uses X-Plane pitot 1 blockage. zibomod.xpl owns
--          override_ias and rewrites the indicated airspeeds every frame, so direct
--          writes never reached the PFD. We no longer touch override_ias.
--  v0.6.0: back to Justin's spec (+10 kts over 5 s, hold). FlyWithLua ramps
--          eventtester/capt_asi_offset; the xlua add-on applies Capt = FO + offset
--          inside Zibo's frame, before the PFD is built. Pitot blockage removed.
--  v0.7.0: Rapid depressurization. Event A sets Zibo failure array index 0 to 1
--          (DEPRESS, not RAND). Event B ramps the overhead cabin-altitude needle
--          to the FO PFD altitude over 3 s and holds it, rewriting at draw time.
--  v0.8.0: Go-around, windshear ahead (approach). While descending, fires between
--          Alt MSL < 10,000 ft (earliest) and radio altitude 500 ft (latest), then
--          plays Scripts/event_inducer_audio/Go around, windshear ahead.wav.
--  v0.9.0: TCAS RA Climb (approach). Same trigger as the windshear event, plays
--          Scripts/event_inducer_audio/Traffic, Climb.wav. Audio only: the Zibo ND
--          draws TCAS symbols from X-Plane TCAS targets, not from a settable dataref.
--  v0.10.0: V1 cut, engine 1 (Zibo). On the takeoff roll (gear down, on ground,
--          N1 >= 75% on both engines) sets laminar/B738/failure/engine[2] = 4
--          (L Engine Flameout AT V1); zibomod fires it at the FMC V1.
--  v0.11.0: Two windows. Single-Event Generator arms the one event in the
--          dropdown (typed trigger range, Update saves it, no probability).
--          Scenario Generator checks event groups from the master list, rolls
--          one event from the chosen group, and can arm one secondary (A or B).
--  v0.12.0: FMC V-speed verify panel removed (datarefs confirmed). Engine 2
--          flameout, both-engine flameout, engine 1 fire on the reject takeoff,
--          and a first try at the DOORS light and takeoff-config warning.
--          Unreliable Airspeed is on hold.
--  v0.12.1: Takeoff config warning raises the speedbrake lever out of DOWN;
--          Zibo warns itself.
--  v0.12.2: Engine 2 flameout in the four other groups, and both engines
--          in the climb, wired again on the same Zibo failure array.
--  v0.12.3: The old engine 1 fire is "Engine Fire, Delayed Failure" (Zibo's
--          fire stops the engine about 20 s later). New fire-only event
--          restarts the fire every 12 s so X-Plane never burns the engine
--          out, and puts any engine 1 failure that follows back to 0.
--  v0.12.4: "Engine 1 Fire; no Failure" holds the fire warning on without
--          starting X-Plane's fire, so the engine keeps full power.
--  v0.12.5: Event titles and list order match the Master Event List.
--          No new events and no behavior change.
--  v0.12.6: Scenario Generator group labels are gold and event labels are purple,
--          matching the Master Event List.
--  v0.12.7: The armed event stays hidden until Show Activated Event is clicked.
--          The scenario summary lists the selected groups, events, and chances.
--  v0.12.11: "Engine 1 Fire; no Failure" shows Zibo X-Plane's fire failure
--          only at the moment zibomod.xpl reads it, right after each X-Plane
--          engine step, and clears it before the next one. Zibo lights the
--          warning itself and the engine is not damaged. This needs a callback
--          that runs before zibomod.xpl's, made through LuaJIT's FFI.
-- ============================================================

-- ---- Settings ----
local CFG = {
    SHOW_DEBUG_DEFAULT  = true,  -- hide during real flights to keep the surprise
    VERIFY_DELAY_SEC    = 0.5,  -- wait before checking the start lever really moved
    INSTANT_ENG_FAIL    = true,  -- also set X-Plane eng fail for immediate thrust loss
    ASI_FAULT_OFFSET    = 10,  -- knots above FO / correct IAS
    ASI_FAULT_RAMP_SEC  = 5,  -- seconds to reach full offset
    CABIN_RAMP_SEC      = 3,  -- seconds to bring cabin alt up to FO altitude
    DOOR_AJAR_RATIO     = 0.05,  -- fwd cargo door open ratio held for the DOORS event
    DESCENT_MIN_FPM     = 100,  -- sink rate needed to count as "descending"
    CLIMB_MIN_FPM       = 100,  -- climb rate needed to count as "climbing"
    CLIMB_SPLIT_FT      = 1000,  -- descent from peak that ends the departure climb
    V2_RADIO_MAX_FT     = 1500,  -- V2-group failures only while still this low
    AUDIO_FOLDER        = "event_inducer_audio",  -- inside the FlyWithLua Scripts folder
}

math.randomseed(os.time())
math.random(); math.random()

-- ============================================================
--  Safe dataref / command resolver
-- ============================================================
local sources = {}  -- { {label=..., name=...}, ... } shown in the GUI and Log.txt

local function log(msg) logMsg("EventInducer: " .. msg) end

local function dataref_exists(name)
    if XPLMFindDataRef == nil then return true end
    return XPLMFindDataRef(name) ~= nil
end

local function command_exists(name)
    if XPLMFindCommand == nil then return false end
    return XPLMFindCommand(name) ~= nil
end

-- Binds the first existing candidate to a global variable (readonly).
-- Returns the resolved dataref name, or nil.
local function bind_first(global_name, label, candidates)
    for _, name in ipairs(candidates) do
        if dataref_exists(name) and pcall(dataref, global_name, name, "readonly") then
            sources[#sources + 1] = { label = label, name = name }
            log(label .. " -> " .. name)
            return name
        end
    end
    sources[#sources + 1] = { label = label, name = "NOT FOUND" }
    log(label .. " -> NOT FOUND")
    return nil
end

local function find_first_dataref(label, candidates)
    for _, name in ipairs(candidates) do
        if dataref_exists(name) then
            sources[#sources + 1] = { label = label, name = name }
            log(label .. " -> " .. name)
            return name
        end
    end
    sources[#sources + 1] = { label = label, name = "NOT FOUND" }
    log(label .. " -> NOT FOUND")
    return nil
end

local function find_command(label, name)
    local ok = command_exists(name)
    sources[#sources + 1] = { label = label, name = ok and name or "NOT FOUND" }
    log(label .. " -> " .. (ok and name or "NOT FOUND"))
    return ok and name or nil
end

-- Writable bind (for Captain ASI override).
local function bind_writable(global_name, label, candidates)
    for _, name in ipairs(candidates) do
        if dataref_exists(name) and pcall(dataref, global_name, name, "writable") then
            sources[#sources + 1] = { label = label, name = name }
            log(label .. " -> " .. name .. " (writable)")
            return name
        end
    end
    sources[#sources + 1] = { label = label, name = "NOT FOUND" }
    log(label .. " -> NOT FOUND")
    return nil
end

-- One element of a float/int array. Index is 0-based, matching X-Plane.
local function bind_writable_index(global_name, label, name, index)
    if dataref_exists(name) and pcall(dataref, global_name, name, "writable", index) then
        local shown = string.format("%s[%d]", name, index)
        sources[#sources + 1] = { label = label, name = shown }
        log(label .. " -> " .. shown .. " (writable)")
        return name
    end
    sources[#sources + 1] = { label = label, name = "NOT FOUND" }
    log(label .. " -> NOT FOUND")
    return nil
end

local function bind_readonly_index(global_name, label, name, index)
    if dataref_exists(name) and pcall(dataref, global_name, name, "readonly", index) then
        local shown = string.format("%s[%d]", name, index)
        sources[#sources + 1] = { label = label, name = shown }
        log(label .. " -> " .. shown)
        return name
    end
    sources[#sources + 1] = { label = label, name = "NOT FOUND" }
    log(label .. " -> NOT FOUND")
    return nil
end

local REF_GEAR = bind_first("EI_GEAR", "Gear handle", {
    "laminar/B738/controls/gear_handle_down",      -- Zibo, float: 0 up, 0.5 off, 1 down
    "sim/cockpit2/controls/gear_handle_down",      -- standard, int: 1 down
})

-- Flap lever for the approach gate (position 1 or greater).
local REF_FLAP = bind_first("EI_FLAP", "Flap lever", {
    "laminar/B738/flt_ctrls/flap_lever",           -- Zibo detent: 0 up, 1 = flaps 1
    "sim/cockpit2/controls/flap_ratio",            -- 0..1
    "sim/flightmodel2/controls/flap_handle_deploy_ratio",
})
local FLAP_IS_DETENT = (REF_FLAP == "laminar/B738/flt_ctrls/flap_lever")

-- Prefer flight-model IAS (faster during accel) over the lagged cockpit gauge.
local REF_IAS = bind_first("EI_IAS", "Indicated airspeed", {
    "sim/flightmodel/position/indicated_airspeed",
    "sim/cockpit2/gauges/indicators/airspeed_kts_pilot",
})

local REF_GS = bind_first("EI_GS", "Groundspeed", {
    "sim/flightmodel/position/groundspeed",        -- metres/sec
})

-- Altitude MSL (feet) for the Captain ASI event trigger.
local REF_ALT_MSL = bind_first("EI_ALT_MSL", "Altitude MSL", {
    "sim/flightmodel/position/elevation",          -- metres MSL (convert below)
    "sim/cockpit2/gauges/indicators/altitude_ft_pilot",
})
local ALT_MSL_IS_METERS = (REF_ALT_MSL == "sim/flightmodel/position/elevation")

-- Radio altitude (feet AGL) and vertical speed for the windshear go-around event.
local REF_RADIO_ALT = bind_first("EI_RADIO_ALT", "Radio altitude", {
    "sim/cockpit2/gauges/indicators/radio_altimeter_height_ft_pilot",
    "sim/flightmodel/position/y_agl",              -- metres AGL (convert below)
})
local RADIO_ALT_IS_METERS = (REF_RADIO_ALT == "sim/flightmodel/position/y_agl")

local REF_VS = bind_first("EI_VS", "Vertical speed", {
    "sim/flightmodel/position/vh_ind_fpm",
    "sim/cockpit2/gauges/indicators/vvi_fpm_pilot",
})

-- FO PFD altitude tape. Used by both depressurization events.
local REF_FO_ALT = bind_first("EI_FO_ALT", "FO altitude", {
    "sim/cockpit2/gauges/indicators/altitude_ft_copilot",
})

-- Overhead cabin-altitude needle (738_cockpit_ovhd1.obj).
local REF_CABIN_ALT = bind_writable("EI_CABIN_ALT", "Cabin altitude", {
    "sim/cockpit2/pressurization/indicators/cabin_altitude_ft",
})

-- EFB Air System Failures -> Pressurization system -> Rapid depressurization.
-- Index 0, value 1 = DEPRESS. Value 2 is RAND (Zibo picks the moment); do not use it.
local REF_RAPID_DEP = bind_writable_index("EI_RAPID_DEP", "Zibo rapid depress",
    "laminar/B738/failure/pressurisation", 0)

-- EFB Engines failures. Same array, one index per failure. Value 4 = AT V1
-- (zibomod fires it from laminar/B738/FMS/v1), 1 = YES (failed), 0 = NO.
--   0 L Engine fire, 2 L Engine Flameout, 3 R Engine Flameout.
local REF_ZIBO_ENG1_FAIL = bind_writable_index("EI_ZIBO_ENG1_FAIL", "Zibo L eng flameout",
    "laminar/B738/failure/engine", 2)

-- Lua allows 200 locals in the main chunk; newer refs live in this table.
local ZREF = {}
ZREF.eng1_fire = bind_writable_index("EI_ZIBO_ENG1_FIRE", "Zibo L eng fire",
    "laminar/B738/failure/engine", 0)
ZREF.eng2_fail = bind_writable_index("EI_ZIBO_ENG2_FAIL", "Zibo R eng flameout",
    "laminar/B738/failure/engine", 3)

-- 1 = on ground, 0 = in air (Zibo); X-Plane fallback uses the same meaning.
local REF_ON_GROUND = bind_first("EI_ON_GROUND", "Air/ground sensor", {
    "laminar/B738/air_ground_sensor",
    "sim/flightmodel/failures/onground_any",
})

local REF_N1_1 = bind_first("EI_N1_1", "Eng 1 N1", {
    "laminar/B738/engine/indicators/N1_percent_1",
})
local REF_N1_2 = bind_first("EI_N1_2", "Eng 2 N1", {
    "laminar/B738/engine/indicators/N1_percent_2",
})
local REF_ENG1_RUNNING = bind_readonly_index("EI_ENG1_RUNNING", "Eng 1 running",
    "sim/flightmodel/engine/ENGN_running", 0)
ZREF.eng2_running = bind_readonly_index("EI_ENG2_RUNNING", "Eng 2 running",
    "sim/flightmodel/engine/ENGN_running", 1)
ZREF.eng1_fire_ann = bind_first("EI_ENG1_FIRE_ANN", "Eng 1 fire annun", {
    "laminar/B738/annunciator/engine1_fire",
})
-- Zibo lights its fire warning from rel_engfir0, the same value that burns the
-- engine. EV.native raises it for Zibo; the add-on lowers it again.
ZREF.fire_show = find_first_dataref("Eng 1 fire warning (xlua add-on)", {
    "eventtester/eng1_fire_pass",
})
ZREF.ovht_det = bind_first("EI_OVHT_DET", "OVHT/DET six-pack", {
    "laminar/B738/annunciator/six_pack_fire",
})
ZREF.fire_bell = bind_first("EI_FIRE_BELL", "Fire bell", {
    "laminar/B738/annunciator/fire_bell_annun",
})
ZREF.eng1_bottle = bind_first("EI_ENG1_BOTTLE", "Eng 1 extinguisher", {
    "laminar/B738/fire/engine01/ext_switch/pos_disch",
})
-- Read only on purpose: FlyWithLua writes "writable" variables back after every
-- frame, which would put the fire value back to 6 after we clear it with set().
ZREF.xp_fire0 = bind_first("EI_XP_FIRE0", "X-Plane eng 1 fire", {
    "sim/operation/failures/rel_engfir0",
})
ZREF.xp_burning0 = bind_readonly_index("EI_XP_BURNING0", "Eng 1 fire intensity",
    "sim/flightmodel2/engines/is_on_fire", 0)
ZREF.xp_fail0 = bind_writable("EI_XP_FAIL0", "X-Plane eng 1 power loss", {
    "sim/operation/failures/rel_engfai0",
})
ZREF.xp_flameout0 = bind_writable("EI_XP_FLAMEOUT0", "X-Plane eng 1 flameout", {
    "sim/operation/failures/rel_engfla0",
})
ZREF.xp_seize0 = bind_writable("EI_XP_SEIZE0", "X-Plane eng 1 seize", {
    "sim/operation/failures/rel_seize_0",
})

-- No EFB failure for these. Zibo locks every door while an engine runs, and
-- the door ratios and annunciators are read-only to FlyWithLua (asking for
-- write access is logged as a script error). The xlua add-on holds the fwd
-- cargo door ajar instead; these are bound for readback only.
ZREF.cargo_ajar = find_first_dataref("Fwd cargo ajar (xlua add-on)", {
    "eventtester/fwd_cargo_ajar",
})
ZREF.door_fwd_cargo = bind_first("EI_DOOR_FWD_CARGO", "Fwd cargo door", {
    "737u/doors/Fwd_Cargo",
})
ZREF.fwd_cargo_light = bind_first("EI_FWD_CARGO_LIGHT", "FWD CARGO annun", {
    "laminar/B738/annunciator/fwd_cargo",
})
ZREF.doors_light = bind_first("EI_DOORS_LIGHT", "DOORS six-pack", {
    "laminar/B738/annunciator/six_pack_doors",
})
ZREF.master_caution = bind_first("EI_MASTER_CAUTION", "Master caution", {
    "laminar/B738/annunciator/master_caution_light",
})
ZREF.tocfg_light = bind_first("EI_TOCFG_LIGHT", "Takeoff config light", {
    "laminar/B738/annunciator/takeoff_config",
})
ZREF.tocfg_warn = bind_first("EI_TOCFG_WARN", "Takeoff config warn", {
    "laminar/B738/system/takeoff_config_warn",
})
-- The warning cannot be written; moving the speedbrake lever out of DOWN with
-- X-Plane's commands (zibomod handles them) makes Zibo raise it itself.
ZREF.sb_lever = bind_first("EI_SB_LEVER", "Speedbrake lever", {
    "laminar/B738/flt_ctrls/speedbrake_lever",
})
ZREF.sb_extend_cmd = find_command("Speedbrake extend one", "sim/flight_controls/speed_brakes_down_one")
ZREF.sb_stow_cmd = find_command("Speedbrake retract full", "sim/flight_controls/speed_brakes_up_all")

-- FO (correct) and Captain ASI, read only. zibomod.xpl owns override_ias and writes
-- both indicated airspeeds every frame, so FlyWithLua cannot change the Capt PFD
-- directly. The xlua add-on applies Capt = FO + offset inside Zibo's frame instead.
local REF_FO_ASI = bind_first("EI_FO_ASI", "FO indicated airspeed", {
    "sim/cockpit2/gauges/indicators/airspeed_kts_copilot",
})
local REF_CAPT_ASI = bind_first("EI_CAPT_ASI", "Captain indicated airspeed", {
    "sim/cockpit2/gauges/indicators/airspeed_kts_pilot",
})
local REF_ASI_OFFSET = find_first_dataref("Capt ASI offset (xlua add-on)", {
    "eventtester/capt_asi_offset",
})
local REF_IAS_DISAGREE = bind_first("EI_IAS_DISAGREE", "IAS disagree annun", {
    "laminar/B738/autopilot/ias_disagree",         -- set by zibomod, read only here
})

local REF_MIX1 = bind_first("EI_MIX1", "Eng 1 start lever", {
    "laminar/B738/engine/mixture_ratio1",          -- Zibo, 0 = CUTOFF, 1 = IDLE
})

local CMD_MIX1_CUTOFF = find_command("Eng 1 cutoff cmd", "laminar/B738/engine/mixture1_cutoff")

local REF_ENG1_FAIL = find_first_dataref("Eng 1 failure", {
    "sim/operation/failures/rel_engfai0",          -- 0 = working, 6 = failed
})

-- FMC takeoff V-speeds. Confirmed against the CDU. Triggers still read these.
-- Prefer the active bug values, then the entered *_set values, then *_calc.
local REF_V1 = bind_first("EI_V1", "FMC V1", {
    "laminar/B738/FMS/v1",
    "laminar/B738/FMS/v1_set",
    "laminar/B738/FMS/v1_calc",
})
local REF_VR = bind_first("EI_VR", "FMC VR", {
    "laminar/B738/FMS/vr",
    "laminar/B738/FMS/vr_set",
    "laminar/B738/FMS/vr_calc",
})
local REF_V2 = bind_first("EI_V2", "FMC V2", {
    "laminar/B738/FMS/v2",
    "laminar/B738/FMS/v2_set",
    "laminar/B738/FMS/v2_calc",
})

dataref("EI_RUN_TIME", "sim/time/total_running_time_sec", "readonly")

-- ============================================================
--  Live values and event building blocks
-- ============================================================
local function ias_kts()
    if REF_IAS == nil then return 0 end
    return EI_IAS
end

local function gs_kts()
    if REF_GS == nil then return 0 end
    return EI_GS * 1.94384449   -- m/s -> knots
end

local function alt_msl_ft()
    if REF_ALT_MSL == nil then return 0 end
    if ALT_MSL_IS_METERS then return EI_ALT_MSL * 3.28084 end
    return EI_ALT_MSL
end

local function fo_alt_ft()
    if REF_FO_ALT ~= nil then return EI_FO_ALT end
    return alt_msl_ft()
end

-- Missing radio altimeter reads as very high, so the 500 ft floor never blocks.
local function radio_alt_ft()
    if REF_RADIO_ALT == nil then return 99999 end
    if RADIO_ALT_IS_METERS then return EI_RADIO_ALT * 3.28084 end
    return EI_RADIO_ALT
end

local function vs_fpm()
    if REF_VS == nil then return 0 end
    return EI_VS
end

local function is_descending()
    return vs_fpm() <= -CFG.DESCENT_MIN_FPM
end

local function cabin_alt_ft()
    if REF_CABIN_ALT == nil then return 0 end
    return EI_CABIN_ALT
end

local function fo_asi_kts()
    if REF_FO_ASI ~= nil then return EI_FO_ASI end
    return ias_kts()   -- fall back to flight-model IAS if FO gauge missing
end

local function capt_asi_kts()
    if REF_CAPT_ASI ~= nil then return EI_CAPT_ASI end
    return ias_kts()
end

local function asi_gauge_kts()
    return capt_asi_kts()
end

-- 0 means not entered yet (FMC still shows ---).
local function fmt_vspd(val)
    if val == nil or val <= 0 then return "---" end
    return string.format("%d", math.floor(val + 0.5))
end

local function v1_kts()
    if REF_V1 == nil then return 0 end
    return EI_V1
end
local function vr_kts()
    if REF_VR == nil then return 0 end
    return EI_VR
end
local function v2_kts()
    if REF_V2 == nil then return 0 end
    return EI_V2
end

local function gear_is_down()
    if REF_GEAR == nil then return false end
    return EI_GEAR >= 0.99
end

local function lever_is_cutoff()
    return REF_MIX1 ~= nil and EI_MIX1 <= 0.1
end

-- Execution state of the current event, so the frame loop can verify / report it.
local exec = {
    method = nil, verify_at = nil, failure_used = false,
    at_ias = nil, at_asi = nil, at_fo = nil, at_gs = nil, at_value = nil,
}

local function apply_eng_fail()
    if not REF_ENG1_FAIL then return false end
    set(REF_ENG1_FAIL, 6)
    exec.failure_used = true
    return true
end

local function shutdown_engine1()
    local parts = {}

    -- Instant fuel cut (same as Zibo checklist SET:mixture_ratio1:0).
    if REF_MIX1 then
        set(REF_MIX1, 0)
        parts[#parts + 1] = "mixture_ratio1=0"
    end

    -- Keep the command so the lever animates in the cockpit.
    if CMD_MIX1_CUTOFF then
        command_once(CMD_MIX1_CUTOFF)
        parts[#parts + 1] = "cutoff cmd"
    end

    -- Immediate thrust loss so the yaw is felt this frame, not after spool-down.
    if CFG.INSTANT_ENG_FAIL and apply_eng_fail() then
        parts[#parts + 1] = "rel_engfai0=6"
    end

    if #parts == 0 then
        exec.method = "NONE AVAILABLE"
        log("no way to shut down engine 1 was found")
        exec.verify_at = nil
        return
    end

    exec.method = table.concat(parts, " + ")
    exec.verify_at = REF_MIX1 and (EI_RUN_TIME + CFG.VERIFY_DELAY_SEC) or nil
    log("engine 1 shutdown: " .. exec.method)
end

-- Called from the frame loop: escalate if the lever did not reach CUTOFF.
local function verify_shutdown()
    if exec.verify_at == nil or EI_RUN_TIME < exec.verify_at then return end
    exec.verify_at = nil
    if lever_is_cutoff() then return end
    if REF_MIX1 then
        set(REF_MIX1, 0)
        log("lever still not CUTOFF, re-set mixture_ratio1=0")
    end
    if not exec.failure_used and apply_eng_fail() then
        exec.method = (exec.method or "") .. " + rel_engfai0=6 (verify)"
        log("lever still not CUTOFF, applied X-Plane eng fail")
    end
end

-- ---- Captain ASI 10 kts high (ramp over 5 seconds, then hold) ----
-- We only drive the offset; the xlua add-on writes Capt = FO + offset each frame.
local asi_fault = { active = false, start_time = nil, offset_now = 0 }

local function clear_asi_fault()
    if REF_ASI_OFFSET then set(REF_ASI_OFFSET, 0) end
    if asi_fault.active then log("Captain ASI offset cleared") end
    asi_fault.active, asi_fault.start_time, asi_fault.offset_now = false, nil, 0
end

local function start_capt_asi_high()
    if REF_ASI_OFFSET == nil then
        exec.method = "xlua add-on NOT installed (eventtester/capt_asi_offset missing)"
        log(exec.method)
        return
    end
    asi_fault.active = true
    asi_fault.start_time = EI_RUN_TIME
    asi_fault.offset_now = 0
    set(REF_ASI_OFFSET, 0)
    exec.method = string.format("Captain ASI +%d kts over %ds, then hold (xlua add-on)",
        CFG.ASI_FAULT_OFFSET, CFG.ASI_FAULT_RAMP_SEC)
    log("Captain ASI fault started: " .. exec.method)
end

local function maintain_capt_asi_high()
    if not asi_fault.active then return end
    local elapsed = EI_RUN_TIME - (asi_fault.start_time or EI_RUN_TIME)
    local t = CFG.ASI_FAULT_RAMP_SEC > 0 and (elapsed / CFG.ASI_FAULT_RAMP_SEC) or 1
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
    asi_fault.offset_now = CFG.ASI_FAULT_OFFSET * t
    set(REF_ASI_OFFSET, asi_fault.offset_now)
end

-- ---- Rapid depressurization ----
local cabin_ramp = { active = false, start_time = nil, start_alt = 0, current = nil }

local function clear_rapid_dep()
    if REF_RAPID_DEP == nil then return end
    if EI_RAPID_DEP ~= 0 then
        EI_RAPID_DEP = 0
        log("Zibo rapid depressurization cleared")
    end
end

local function clear_cabin_ramp()
    if cabin_ramp.active then log("cabin altitude ramp stopped") end
    cabin_ramp.active = false
    cabin_ramp.start_time = nil
    cabin_ramp.current = nil
end

local function start_zibo_rapid_dep()
    if REF_RAPID_DEP == nil then
        exec.method = "Zibo rapid depress NOT FOUND (laminar/B738/failure/pressurisation[0])"
        log(exec.method)
        return
    end
    EI_RAPID_DEP = 1
    exec.method = "Zibo pressurisation[0] = 1 (Rapid depressurization)"
    log(exec.method)
end

-- ---- Zibo engine fire and flameout ----
-- Value 1 fails now (our trigger picks the moment). Value 4 waits for FMC V1.
local V1CUT_ARM_N1 = 75   -- % N1 on both engines = takeoff thrust set
local ZIBO_ENG_FAIL_TEXT = { [0] = "NO", "YES (failed)", "RAND", "AT 65 KT", "AT V1",
                             "AT V2", "AT 1000FT RA", "AT 10000FT", "AT GO-AROUND" }
local v1cut = { armed = false, fired = false }

-- Newer events keep their functions and state in this table (200-local limit).
local EV = {
    DOOR_CHECK_SEC = 1.0,  -- give Zibo a moment to react before reporting
    v1cut2 = { armed = false, fired = false },
    fire_only = { active = false, since = 0, stopped_at = nil, released = false },
    eng_owned = {},
    doors = { active = false, since = 0 },
    TOCFG_STEP_SEC = 1.0,  -- wait for Zibo after each lever step
    TOCFG_MAX_STEPS = 2,  -- lever steps before giving up
    TOCFG_LEVER_MAX = 0.5,  -- never push the lever past this
    tocfg = { active = false, moved = false, steps = 0, since = 0 },
}
EV.ENG_SLOT = {
    [0] = {
        ref = ZREF.eng1_fire,
        get = function() return EI_ZIBO_ENG1_FIRE end,
        set = function(v) EI_ZIBO_ENG1_FIRE = v end,
        clear = "Zibo L engine fire cleared (failure/engine[0] = 0)",
    },
    [2] = {
        ref = REF_ZIBO_ENG1_FAIL,
        get = function() return EI_ZIBO_ENG1_FAIL end,
        set = function(v) EI_ZIBO_ENG1_FAIL = v end,
        clear = "Zibo L engine flameout cleared (failure/engine[2] = 0)",
    },
    [3] = {
        ref = ZREF.eng2_fail,
        get = function() return EI_ZIBO_ENG2_FAIL end,
        set = function(v) EI_ZIBO_ENG2_FAIL = v end,
        clear = "Zibo R engine flameout cleared (failure/engine[3] = 0)",
    },
}

local function on_ground()
    return REF_ON_GROUND ~= nil and EI_ON_GROUND >= 1
end

local function n1_1() return REF_N1_1 and EI_N1_1 or 0 end
local function n1_2() return REF_N1_2 and EI_N1_2 or 0 end

local function takeoff_thrust()
    return n1_1() >= V1CUT_ARM_N1 and n1_2() >= V1CUT_ARM_N1
end

function EV.eng_fail_text(ref, getter)
    if ref == nil then return "NOT FOUND" end
    local v = math.floor(getter() + 0.5)
    return string.format("%d = %s", v, ZIBO_ENG_FAIL_TEXT[v] or "?")
end

local function zibo_eng1_fail_text()
    return EV.eng_fail_text(REF_ZIBO_ENG1_FAIL, function() return EI_ZIBO_ENG1_FAIL end)
end

function EV.ann_state(ref, value)
    if ref == nil then return "NOT FOUND" end
    if value >= 0.5 then return "ON" end
    return "off"
end

function EV.fwd_cargo_ratio()
    if ZREF.door_fwd_cargo == nil then return 0 end
    return EI_DOOR_FWD_CARGO
end

function EV.fmc_v1_bit()
    if v1_kts() > 0 then return string.format("%.0f kts", v1_kts()) end
    return "NOT SET"
end

function EV.note_method(msg)
    if exec.method == msg then return msg end
    exec.method = msg
    log(msg)
    return msg
end

-- Remember the index so deactivate can put it back to 0 without touching
-- a failure this script did not set.
function EV.eng_write(index, value)
    local slot = EV.ENG_SLOT[index]
    if slot == nil or slot.ref == nil then return false end
    slot.set(value)
    EV.eng_owned[index] = true
    return true
end

function EV.clear_zibo_engine()
    for index, slot in pairs(EV.ENG_SLOT) do
        if EV.eng_owned[index] and slot.ref and slot.get() ~= 0 then
            slot.set(0)
            log(slot.clear)
        end
    end
    EV.eng_owned = {}
    EV.release_fire_warn()
    EV.fire_only.active = false
    v1cut.armed, v1cut.fired = false, false
    EV.v1cut2.armed, EV.v1cut2.fired = false, false
end

local function start_zibo_v1_cut()
    if not EV.eng_write(2, 4) then
        exec.method = "Zibo engine failure NOT FOUND (laminar/B738/failure/engine[2])"
        log(exec.method)
        return
    end
    v1cut.armed, v1cut.fired = true, false
    exec.method = string.format("Zibo failure/engine[2] = 4 (L Engine Flameout AT V1), FMC V1 %s",
        EV.fmc_v1_bit())
    log(exec.method)
end

-- Immediate L engine flameout. Our trigger picks the moment; Zibo value 1 is
-- "YES (failed)", unlike value 4 which waits for the FMC V1.
local function start_zibo_eng1_now()
    if not EV.eng_write(2, 1) then
        exec.method = "Zibo engine failure NOT FOUND (laminar/B738/failure/engine[2])"
        log(exec.method)
        return
    end
    v1cut.armed, v1cut.fired = true, true
    exec.method = "Zibo failure/engine[2] = 1 (L Engine Flameout)"
    log(exec.method)
end

function EV.start_zibo_eng2_now()
    if not EV.eng_write(3, 1) then
        exec.method = "Zibo engine failure NOT FOUND (laminar/B738/failure/engine[3])"
        log(exec.method)
        return
    end
    EV.v1cut2.armed, EV.v1cut2.fired = true, true
    exec.method = "Zibo failure/engine[3] = 1 (R Engine Flameout)"
    log(exec.method)
end

function EV.start_zibo_v1_cut_eng2()
    if not EV.eng_write(3, 4) then
        exec.method = "Zibo engine failure NOT FOUND (laminar/B738/failure/engine[3])"
        log(exec.method)
        return
    end
    EV.v1cut2.armed, EV.v1cut2.fired = true, false
    exec.method = string.format("Zibo failure/engine[3] = 4 (R Engine Flameout AT V1), FMC V1 %s",
        EV.fmc_v1_bit())
    log(exec.method)
end

function EV.start_zibo_both_now()
    local parts = {}
    if EV.eng_write(2, 1) then
        v1cut.armed, v1cut.fired = true, true
        parts[#parts + 1] = "engine[2] = 1 (L Flameout)"
    else
        parts[#parts + 1] = "L Flameout NOT FOUND"
    end
    if EV.eng_write(3, 1) then
        EV.v1cut2.armed, EV.v1cut2.fired = true, true
        parts[#parts + 1] = "engine[3] = 1 (R Flameout)"
    else
        parts[#parts + 1] = "R Flameout NOT FOUND"
    end
    exec.method = "Zibo " .. table.concat(parts, " + ")
    log(exec.method)
end

-- Fire only. Flameout stays at 0 so the engine keeps running.
function EV.start_zibo_eng1_fire()
    if not EV.eng_write(0, 1) then
        exec.method = "Zibo engine fire NOT FOUND (laminar/B738/failure/engine[0])"
        log(exec.method)
        return
    end
    exec.method = "Zibo failure/engine[0] = 1 (L Engine fire, no flameout)"
    log(exec.method)
end

-- Warning only. X-Plane's engine model never sees the fire.
EV.FIRE_RETRY_SEC = 2.0  -- no light by then: keep the value up longer (mode 2)
EV.FIRE_TRACE_SEC = 5.0

-- Two native flight loops, because Zibo reads the fire value right after the
-- engine step, before FlyWithLua or xlua get a turn. X-Plane runs the newest
-- callback first, so they are made when the event starts, after zibomod.xpl.
--   after the engine step:  raise the value, so Zibo sees it
--   before the engine step: lower it, so the engine does not
-- If the frame loop stops arming them (script error), they stop themselves, so
-- X-Plane never calls into a closed Lua state.
EV.native = { arm = 0, leaks = 0, streak = 0, calls = 0 }
EV.NATIVE_ARM = 5  -- frames they keep running without the frame loop
EV.NATIVE_LEAK_LIMIT = 30  -- engine steps in a row with a fire before giving up

function EV.native_load()
    local n = EV.native
    if n.lib then return true end
    local ffi = require("ffi")
    for _, def in ipairs({
        "typedef float (*EI_flight_loop_f)(float, float, int, void *);",
        "typedef struct { int size; int phase; EI_flight_loop_f callback; void *refcon; } EI_flight_loop_t;",
        "void *XPLMCreateFlightLoop(void *);",
        "void XPLMDestroyFlightLoop(void *);",
        "void XPLMScheduleFlightLoop(void *, float, int);",
        "void *XPLMFindDataRef(const char *);",
        "int XPLMGetDatai(void *);",
        "void XPLMSetDatai(void *, int);",
    }) do
        pcall(ffi.cdef, def)  -- another script may have declared it already
    end
    local name = "XPLM_64"
    if SYSTEM == "LIN" then name = "Resources/plugins/XPLM_64.so" end
    if SYSTEM == "APL" then name = "Resources/plugins/XPLM.framework/XPLM" end
    local lib = ffi.load(name)
    local value = lib.XPLMFindDataRef("sim/operation/failures/rel_engfir0")
    if value == nil then error("rel_engfir0 not found") end

    local function after_step()
        if n.arm <= 0 then
            lib.XPLMSetDatai(value, 0)
            n.asleep = true
            return 0
        end
        n.arm = n.arm - 1
        n.calls = n.calls + 1
        if lib.XPLMGetDatai(value) == 6 then
            n.leaks, n.streak = n.leaks + 1, n.streak + 1
        else
            n.streak = 0
        end
        if n.streak >= EV.NATIVE_LEAK_LIMIT then n.blocked = true end
        lib.XPLMSetDatai(value, n.blocked and 0 or 6)
        return -1
    end
    local function before_step()
        lib.XPLMSetDatai(value, 0)
        if n.arm <= 0 then
            n.asleep = true
            return 0
        end
        return -1
    end
    if jit then jit.off(after_step, true); jit.off(before_step, true) end
    n.after_cb = ffi.cast("EI_flight_loop_f", after_step)
    n.before_cb = ffi.cast("EI_flight_loop_f", before_step)
    n.ffi, n.lib = ffi, lib
    return true
end

function EV.native_make(phase, callback)
    local n = EV.native
    local params = n.ffi.new("EI_flight_loop_t")
    params.size = n.ffi.sizeof("EI_flight_loop_t")
    params.phase, params.callback = phase, callback
    return n.lib.XPLMCreateFlightLoop(n.ffi.cast("void *", params))
end

function EV.native_start()
    local n = EV.native
    EV.native_stop()
    local ok, err = pcall(EV.native_load)
    if not ok then return false, tostring(err) end
    n.arm, n.leaks, n.streak, n.calls = EV.NATIVE_ARM, 0, 0, 0
    n.asleep, n.blocked = false, false
    n.before_id = EV.native_make(0, n.before_cb)
    n.after_id = EV.native_make(1, n.after_cb)
    n.lib.XPLMScheduleFlightLoop(n.before_id, -1, 1)
    n.lib.XPLMScheduleFlightLoop(n.after_id, -1, 1)
    return true
end

function EV.native_stop()
    local n = EV.native
    n.arm = 0
    if n.before_id then n.lib.XPLMDestroyFlightLoop(n.before_id) end
    if n.after_id then n.lib.XPLMDestroyFlightLoop(n.after_id) end
    n.before_id, n.after_id = nil, nil
end

function EV.native_keep_alive()
    local n = EV.native
    if n.after_id == nil then return end
    n.arm = EV.NATIVE_ARM
    if n.asleep then
        n.asleep = false
        n.lib.XPLMScheduleFlightLoop(n.before_id, -1, 1)
        n.lib.XPLMScheduleFlightLoop(n.after_id, -1, 1)
    end
end

-- 0 = off, 1 = the add-on lowers the value right after Zibo, 2 = it stays up
-- until just before the next engine step.
function EV.set_fire_show(mode)
    if ZREF.fire_show then set(ZREF.fire_show, mode) end
    if mode == 0 then
        EV.native_stop()
        if ZREF.xp_fire0 then set(ZREF.xp_fire0, 0) end
    else
        EV.native_keep_alive()
    end
end

function EV.release_fire_warn()
    if not EV.fire_only.active then return end
    EV.set_fire_show(0)
    log("engine 1 fire warning released")
end

function EV.fire_leaks()
    return EV.native.leaks
end

function EV.fire_lit()
    return ZREF.eng1_fire_ann ~= nil and EI_ENG1_FIRE_ANN > 0.01
end

function EV.fire_trace(t)
    log(string.format("fire trace %.0f s: mode %d, callbacks %d, value %s, Zibo fire %s, handle %.2f, bell %.2f, OVHT/DET %.2f, "
        .. "MC %.2f, burning %.2f, leaks %d, N1 %.1f / %.1f, running %s, start lever %.2f, XP fail %s, flameout %s, seize %s",
        t, EV.fire_only.mode, EV.native.calls, ZREF.xp_fire0 and tostring(EI_XP_FIRE0) or "-", ZREF.eng1_fire and tostring(EI_ZIBO_ENG1_FIRE) or "-",
        ZREF.eng1_fire_ann and EI_ENG1_FIRE_ANN or 0, ZREF.fire_bell and EI_FIRE_BELL or 0,
        ZREF.ovht_det and EI_OVHT_DET or 0, ZREF.master_caution and EI_MASTER_CAUTION or 0,
        ZREF.xp_burning0 and EI_XP_BURNING0 or 0, EV.fire_leaks(), n1_1(), n1_2(),
        REF_ENG1_RUNNING and tostring(EI_ENG1_RUNNING) or "-", REF_MIX1 and EI_MIX1 or 0,
        ZREF.xp_fail0 and tostring(EI_XP_FAIL0) or "-", ZREF.xp_flameout0 and tostring(EI_XP_FLAMEOUT0) or "-",
        ZREF.xp_seize0 and tostring(EI_XP_SEIZE0) or "-"))
end

function EV.start_eng1_fire_only()
    local f = EV.fire_only
    if ZREF.fire_show == nil then
        exec.method = "xlua add-on NOT updated (eventtester/eng1_fire_pass missing). "
            .. "Copy the new B738.a_0_event_tester into the Zibo xlua scripts."
        log(exec.method)
        return
    end
    local ok, err = EV.native_start()
    if not ok then
        exec.method = "Engine 1 fire warning could not start: " .. err
        log(exec.method)
        return
    end
    f.active, f.since, f.stopped_at, f.released = true, EI_RUN_TIME, nil, false
    f.was_lit, f.mode, f.next_trace = false, 1, 1
    EV.set_fire_show(f.mode)
    exec.method = "Engine 1 fire warning on. The fire is hidden from the engine, so it keeps running."
    log(exec.method)
end

function EV.maintain_eng1_fire_only()
    local f = EV.fire_only
    if not f.active then return nil end
    local t = EI_RUN_TIME - f.since
    -- The handle turns either way: -1 = left bottle, +1 = right bottle.
    if not f.released and ZREF.eng1_bottle and math.abs(EI_ENG1_BOTTLE) >= 0.5 then
        f.released = true
        EV.set_fire_show(0)
        log("fire only: extinguisher discharged, warning released")
    end
    if f.released then
        return EV.note_method("Extinguisher discharged. Fire warning released.")
    end
    if not f.was_lit and EV.fire_lit() then
        f.was_lit = true
        log(string.format("fire only: Zibo lit the fire warning at %.1f s, mode %d", t, f.mode))
    end
    if f.mode == 1 and not f.was_lit and t >= EV.FIRE_RETRY_SEC then
        f.mode = 2
        log("fire only: no fire light yet, keeping the fire value up between engine steps")
    end
    EV.set_fire_show(f.mode)
    if t >= f.next_trace then
        EV.fire_trace(t)
        f.next_trace = t + EV.FIRE_TRACE_SEC
    end
    local running = REF_ENG1_RUNNING and EI_ENG1_RUNNING or 1
    if f.stopped_at == nil and (running == 0 or (n1_2() >= 60 and n1_1() < n1_2() - 20)) then
        f.stopped_at = t
        log(string.format("fire only: engine 1 lost power at %.0f s", t))
        EV.fire_trace(t)
    end
    local engine = f.stopped_at and string.format("Engine 1 LOST POWER at %.0f s.", f.stopped_at)
        or "Engine 1 running."
    if EV.fire_leaks() > 0 then engine = engine .. " Fire reached the engine model." end
    return EV.note_method(string.format(
        "Engine 1 fire warning. Fire handle %s, bell %s, OVHT/DET %s, Master Caution %s. %s",
        EV.ann_state(ZREF.eng1_fire_ann, ZREF.eng1_fire_ann and EI_ENG1_FIRE_ANN or 0),
        EV.ann_state(ZREF.fire_bell, ZREF.fire_bell and EI_FIRE_BELL or 0),
        EV.ann_state(ZREF.ovht_det, ZREF.ovht_det and EI_OVHT_DET or 0),
        EV.ann_state(ZREF.master_caution, ZREF.master_caution and EI_MASTER_CAUTION or 0),
        engine))
end

function EV.start_zibo_eng1_fire_and_fail()
    local parts = {}
    if EV.eng_write(0, 1) then
        parts[#parts + 1] = "engine[0] = 1 (L Engine fire)"
    else
        parts[#parts + 1] = "L Engine fire NOT FOUND"
    end
    if EV.eng_write(2, 1) then
        v1cut.armed, v1cut.fired = true, true
        parts[#parts + 1] = "engine[2] = 1 (L Flameout)"
    else
        parts[#parts + 1] = "L Flameout NOT FOUND"
    end
    exec.method = "Zibo " .. table.concat(parts, " + ")
    log(exec.method)
end

-- Zibo may set the value to 1 when it fires; the engine stopping or N1 rolling
-- back well below the other engine also counts, in case it does not.
function EV.watch_engine_cut(state, ref, value, running_ref, running, own_n1, other_n1, which)
    if not state.armed or state.fired then return nil end
    local zibo_yes = ref ~= nil and value >= 0.5 and value < 1.5
    local stopped = running_ref ~= nil and running == 0
    local rollback = other_n1 >= 60 and own_n1 < other_n1 - 20
    if not (zibo_yes or stopped or rollback) then return nil end
    state.fired = true
    local how = zibo_yes and "Zibo value = 1" or (stopped and ("engine " .. which .. " not running") or "N1 rollback")
    local msg = string.format("Zibo failed engine %s at IAS %.0f (V1 %s) - %s.",
        which, ias_kts(), fmt_vspd(v1_kts()), how)
    exec.method = (exec.method or "") .. " | " .. msg
    log(msg)
    return msg
end

local function watch_zibo_v1_cut()
    local value = REF_ZIBO_ENG1_FAIL and EI_ZIBO_ENG1_FAIL or 0
    local running = REF_ENG1_RUNNING and EI_ENG1_RUNNING or 1
    return EV.watch_engine_cut(v1cut, REF_ZIBO_ENG1_FAIL, value, REF_ENG1_RUNNING, running,
        n1_1(), n1_2(), "1")
end

function EV.watch_zibo_eng2_v1()
    local value = ZREF.eng2_fail and EI_ZIBO_ENG2_FAIL or 0
    local running = ZREF.eng2_running and EI_ENG2_RUNNING or 1
    return EV.watch_engine_cut(EV.v1cut2, ZREF.eng2_fail, value, ZREF.eng2_running, running,
        n1_2(), n1_1(), "2")
end

-- ---- DOORS light and Master Caution (no EFB failure) ----
-- The xlua add-on holds the forward cargo door slightly ajar; Zibo then lights
-- FWD CARGO, DOORS, and Master Caution itself.
function EV.clear_doors_mc()
    local d = EV.doors
    if not d.active then return end
    if ZREF.cargo_ajar then set(ZREF.cargo_ajar, 0) end
    log("forward cargo door hold released")
    d.active = false
end

function EV.start_doors_mc()
    local d = EV.doors
    if ZREF.cargo_ajar == nil then
        exec.method = "xlua add-on NOT updated (eventtester/fwd_cargo_ajar missing). "
            .. "Copy the new B738.a_0_event_tester into the Zibo xlua scripts."
        log(exec.method)
        return
    end
    d.active = true
    d.since = EI_RUN_TIME
    set(ZREF.cargo_ajar, CFG.DOOR_AJAR_RATIO)
    exec.method = string.format("Holding forward cargo door ajar (ratio %.2f, xlua add-on)",
        CFG.DOOR_AJAR_RATIO)
    log(exec.method)
end

function EV.maintain_doors_mc()
    local d = EV.doors
    if not d.active then return nil end
    if (EI_RUN_TIME - d.since) < EV.DOOR_CHECK_SEC then return nil end
    local ratio = EV.fwd_cargo_ratio()
    if ZREF.door_fwd_cargo and ratio < 0.01 then
        return EV.note_method(string.format(
            "Forward cargo door reads %.3f. Zibo did not keep the add-on's value.", ratio))
    end
    return EV.note_method(string.format(
        "Forward cargo door ajar (%.3f). FWD CARGO %s, DOORS %s, Master Caution %s.", ratio,
        EV.ann_state(ZREF.fwd_cargo_light, ZREF.fwd_cargo_light and EI_FWD_CARGO_LIGHT or 0),
        EV.ann_state(ZREF.doors_light, ZREF.doors_light and EI_DOORS_LIGHT or 0),
        EV.ann_state(ZREF.master_caution, ZREF.master_caution and EI_MASTER_CAUTION or 0)))
end

-- ---- Takeoff configuration warning (speedbrake lever out of DOWN) ----
function EV.sb_lever()
    if ZREF.sb_lever == nil then return 0 end
    return EI_SB_LEVER
end

function EV.tocfg_on()
    return (ZREF.tocfg_warn ~= nil and EI_TOCFG_WARN >= 0.5)
        or (ZREF.tocfg_light ~= nil and EI_TOCFG_LIGHT >= 0.5)
end

function EV.clear_takeoff_config()
    local t = EV.tocfg
    if not t.active then return end
    if t.moved and ZREF.sb_stow_cmd and EV.sb_lever() > 0.01 then
        command_once(ZREF.sb_stow_cmd)
        log("speedbrake lever retracted (speed_brakes_up_all)")
    end
    t.active, t.moved, t.steps = false, false, 0
end

function EV.start_takeoff_config()
    local t = EV.tocfg
    if ZREF.sb_extend_cmd == nil then
        exec.method = "Speedbrake command NOT FOUND (sim/flight_controls/speed_brakes_down_one)"
        log(exec.method)
        return
    end
    t.active, t.moved, t.steps, t.since = true, false, 0, EI_RUN_TIME
    if EV.sb_lever() > 0.01 then
        exec.method = string.format("Speedbrake lever already out of DOWN (%.2f). Not moving it.", EV.sb_lever())
    else
        command_once(ZREF.sb_extend_cmd)
        t.moved, t.steps = true, 1
        exec.method = "Speedbrake lever moved out of DOWN (speed_brakes_down_one)"
    end
    log(exec.method)
end

function EV.maintain_takeoff_config()
    local t = EV.tocfg
    if not t.active then return nil end
    if (EI_RUN_TIME - t.since) < EV.TOCFG_STEP_SEC then return nil end
    local lever = EV.sb_lever()
    if EV.tocfg_on() then
        return EV.note_method(string.format(
            "Speedbrake lever %.2f. TO config warning %s, light %s.", lever,
            EV.ann_state(ZREF.tocfg_warn, ZREF.tocfg_warn and EI_TOCFG_WARN or 0),
            EV.ann_state(ZREF.tocfg_light, ZREF.tocfg_light and EI_TOCFG_LIGHT or 0)))
    end
    if t.moved and t.steps < EV.TOCFG_MAX_STEPS and lever < EV.TOCFG_LEVER_MAX then
        command_once(ZREF.sb_extend_cmd)
        t.steps, t.since = t.steps + 1, EI_RUN_TIME
        return EV.note_method(string.format(
            "Speedbrake lever %.2f, no warning yet. Moving it one more step.", lever))
    end
    if lever <= 0.01 then
        return EV.note_method("Speedbrake lever did not move. Zibo ignored the command.")
    end
    return EV.note_method(string.format(
        "Speedbrake lever %.2f but Zibo shows no TO config warning.", lever))
end

local function write_cabin_alt(ft)
    if REF_CABIN_ALT == nil then return end
    EI_CABIN_ALT = ft
    cabin_ramp.current = ft
end

local function cabin_ramp_value()
    local dest = fo_alt_ft()
    local elapsed = EI_RUN_TIME - (cabin_ramp.start_time or EI_RUN_TIME)
    local t = CFG.CABIN_RAMP_SEC > 0 and (elapsed / CFG.CABIN_RAMP_SEC) or 1
    if t < 0 then t = 0 elseif t > 1 then t = 1 end
    return cabin_ramp.start_alt + (dest - cabin_ramp.start_alt) * t
end

local function start_cabin_ramp()
    if REF_CABIN_ALT == nil then
        exec.method = "cabin altitude indicator NOT FOUND"
        log(exec.method)
        return
    end
    cabin_ramp.active = true
    cabin_ramp.start_time = EI_RUN_TIME
    cabin_ramp.start_alt = cabin_alt_ft()
    write_cabin_alt(cabin_ramp.start_alt)
    exec.method = string.format("cabin alt %.0f ft -> FO alt over %ds, then hold",
        cabin_ramp.start_alt, CFG.CABIN_RAMP_SEC)
    log(exec.method)
end

local function maintain_cabin_ramp()
    if not cabin_ramp.active then return end
    write_cabin_alt(cabin_ramp_value())
end

-- ---- Audio callouts ----
-- FlyWithLua plays WAV only (OpenAL); the MP3 originals are converted to WAV.
local sounds = {}

local function audio_dir()
    local dir = SCRIPT_DIRECTORY or ""
    if dir ~= "" and not dir:match("[/\\]$") then dir = dir .. "/" end
    return dir .. CFG.AUDIO_FOLDER .. "/"
end

local function load_sound(key, label, file)
    local path = audio_dir() .. file
    local f = io.open(path, "rb")
    if f == nil or load_WAV_file == nil then
        if f then f:close() end
        sources[#sources + 1] = { label = label, name = "NOT FOUND" }
        log(label .. " -> NOT FOUND (" .. path .. ")")
        return
    end
    f:close()
    sounds[key] = load_WAV_file(path)
    sources[#sources + 1] = { label = label, name = CFG.AUDIO_FOLDER .. "/" .. file }
    log(label .. " -> " .. path)
end

local function play_callout(key)
    local id = sounds[key]
    if id == nil then return false end
    play_sound(id)
    return true
end

local function stop_callouts()
    if stop_sound == nil then return end
    for _, id in pairs(sounds) do stop_sound(id) end
end

-- key -> { label, file }; order is the order shown in the debug panel.
local CALLOUTS = {
    { key = "ga_windshear", label = "GA windshear", file = "Go around, windshear ahead.wav" },
    { key = "tcas_climb",   label = "TCAS climb",   file = "Traffic, Climb.wav" },
}
for _, c in ipairs(CALLOUTS) do
    load_sound(c.key, "Sound " .. c.label, c.file)
end

-- Returns an execute function that plays one callout and reports it.
local function callout_execute(key)
    return function()
        for _, c in ipairs(CALLOUTS) do
            if c.key == key then
                if play_callout(key) then
                    exec.method = "played '" .. c.file:gsub("%.wav$", "") .. "'"
                else
                    exec.method = "sound NOT FOUND (" .. audio_dir() .. c.file .. ")"
                end
            end
        end
        log(exec.method)
    end
end

-- ============================================================
--  Catalog, trigger files, and the two windows (v0.11.0)
--  Ranges:  <Scripts>/event_inducer_ranges.txt
--  Scenarios: <Scripts>/event_inducer_scenarios.txt, one [name] section each
-- ============================================================

local flight_track = { peak = 0, descended = false, ready = false }

local function update_flight_track()
    local alt = alt_msl_ft()
    -- Slow and on the ground means a new taxi / a new takeoff, so the
    -- departure-climb memory starts over.
    if on_ground() and ias_kts() < 30 then
        flight_track.peak = alt
        flight_track.descended = false
        flight_track.ready = true
        return
    end
    if not flight_track.ready then
        flight_track.peak = alt
        flight_track.ready = true
    end
    if alt > flight_track.peak then flight_track.peak = alt end
    if flight_track.peak - alt >= CFG.CLIMB_SPLIT_FT then
        flight_track.descended = true
    end
end

local function flaps_at_least_1()
    if REF_FLAP == nil then return false end
    if FLAP_IS_DETENT then return EI_FLAP >= 1 end
    return EI_FLAP >= 0.01
end

-- Phase gates. The V2 group is not the general climb gate: V2 happens at
-- rotation, often before a stable 100 fpm climb.
local function gate_takeoff()
    return gear_is_down() and on_ground() and takeoff_thrust()
end

local function gate_climb()
    return (not on_ground()) and vs_fpm() >= CFG.CLIMB_MIN_FPM and not flight_track.descended
end

local function gate_v2()
    return takeoff_thrust() and radio_alt_ft() < CFG.V2_RADIO_MAX_FT and not flight_track.descended
end

local function gate_approach()
    return is_descending() and flaps_at_least_1()
end

local GATES = {
    takeoff = gate_takeoff,
    climb = gate_climb,
    v2 = gate_v2,
    approach = gate_approach,
}

local function gate_ok(ev)
    local fn = GATES[ev.gate]
    if fn == nil then return true end
    return fn()
end

-- ------------------------------------------------------------
--  Trigger ranges and the event catalog
-- ------------------------------------------------------------
local PHASES = {
    { id = "takeoff", label = "During Takeoff",
      note = "Gear down, on the ground, and takeoff thrust (both N1 at or above 75%)." },
    { id = "climb", label = "During Climb",
      note = "Airborne and climbing, before altitude has dropped 1,000 ft from the highest point this flight." },
    { id = "approach", label = "During Approach",
      note = "Descending, flaps at 1 or greater. The trigger is aircraft altitude." },
}

local GROUPS = {}
local GROUPS_BY_ID = {}
local EVENTS = {}
local EVENTS_BY_ID = {}

do
    local function rng(label, unit, op, get, e_mode, e_val, e_min, e_max, l_mode, l_val, l_min, l_max)
        return {
            kind = "value", label = label, unit = unit, op = op, get = get,
            earliest = { mode = e_mode, value = e_val, min = e_min, max = e_max },
            latest   = { mode = l_mode, value = l_val, min = l_min, max = l_max },
        }
    end

    local function rng_ias(earliest, latest)
        return rng("IAS", "kts", "ge", ias_kts, "abs", earliest, 0, 250, "abs", latest, 0, 250)
    end

    local function rng_to_v1(earliest, offset)
        return rng("IAS", "kts", "ge", ias_kts, "abs", earliest, 0, 250, "v1", offset, -80, 40)
    end

    local function rng_to_vr(earliest, offset)
        return rng("IAS", "kts", "ge", ias_kts, "abs", earliest, 0, 250, "vr", offset, -80, 40)
    end

    local function rng_v2(earliest_off, latest_off)
        return rng("IAS", "kts", "ge", ias_kts, "v2", earliest_off, -40, 80, "v2", latest_off, -40, 80)
    end

    local function rng_alt(earliest, latest, op, get, label)
        return rng(label or "Alt", "ft", op, get or alt_msl_ft,
            "abs", earliest, 0, 45000, "abs", latest, 0, 45000)
    end

    local function rng_fixed_v1()
        return { kind = "fixed", text = "IAS = V1 (Zibo fires the flameout)" }
    end

    -- Wording comes from Master Event List-1.md (working doc, not the mockup).
    local function add_group(id, phase, label, gate, note)
        local g = { id = id, phase = phase, label = label, gate = gate, note = note, events = {} }
        GROUPS[#GROUPS + 1] = g
        GROUPS_BY_ID[id] = g
    end

    local function add_event(id, group_id, short, range, execute, maintain, hold)
        local g = GROUPS_BY_ID[group_id]
        local ev = {
            id = id,
            group = group_id,
            short = short,
            name = short,
            phase = g.phase,
            gate = g.gate,
            range = range,
            execute = execute,
            maintain = maintain,
            hold = hold and true or false,
        }
        EVENTS[#EVENTS + 1] = ev
        EVENTS_BY_ID[id] = ev
        g.events[#g.events + 1] = ev
    end

    -- During Takeoff
    add_group("to_before_100", "takeoff", "Event Before 100 kt", "takeoff")
    add_event("doors_before_100", "to_before_100",
        '"Doors" light, Master Caution (takeoff, before 100 kt)', rng_ias(50, 95),
        EV.start_doors_mc, EV.maintain_doors_mc)
    add_event("tocfg_before_100", "to_before_100",
        "Takeoff Configuration Warning (takeoff, before 100 kt)", rng_ias(50, 95),
        EV.start_takeoff_config, EV.maintain_takeoff_config)

    add_group("to_reject", "takeoff", "Event after 100 kt, before V1 (and Should Reject)", "takeoff")
    add_event("e1_fo_reject", "to_reject",
        "Engine 1 Failure, Flameout (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5), start_zibo_eng1_now)
    add_event("e2_fo_reject", "to_reject",
        "Engine 2 Failure, Flameout (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5), EV.start_zibo_eng2_now)
    add_event("e1_fire_only_reject", "to_reject",
        "Engine 1 Fire; no Failure (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5),
        EV.start_eng1_fire_only, EV.maintain_eng1_fire_only)
    add_event("e2_fire_reject", "to_reject",
        "Engine 2 Fire; no Failure (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5))
    add_event("e1_fire_reject", "to_reject",
        "Engine 1 Fire; delayed Failure (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5),
        EV.start_zibo_eng1_fire)
    add_event("e1_ff_reject", "to_reject",
        "Engine 1 Fire; Immediate Failure (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5),
        EV.start_zibo_eng1_fire_and_fail)
    add_event("e2_ff_reject", "to_reject",
        "Engine 2 Fire; Immediate Failure (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5))
    add_event("windshear_reject", "to_reject",
        "Windshear (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5))
    add_event("tower_reject", "to_reject",
        "Tower Calls Abort (takeoff, after 100 kt, before V1)", rng_to_v1(101, -5))

    add_group("to_continue", "takeoff", "Event after 100 knots (and Should Continue)", "takeoff")
    add_event("doors_continue", "to_continue",
        '"Doors" Light, Master Caution (takeoff, after 100 kt)', rng_to_vr(101, 0))
    add_event("hyd_continue", "to_continue",
        '"Hyd" Light, Master Caution (takeoff, after 100 kt)', rng_to_vr(101, 0))
    add_event("tocfg_continue", "to_continue",
        "Takeoff Configuration Warning (takeoff, after 100 kt)", rng_to_vr(101, 0))

    add_group("to_v1", "takeoff", "Engine Failure at V1 (V1 Cut)", "takeoff")
    add_event("e1_fo_v1", "to_v1", "Engine 1 Failure, Flameout (V1)", rng_fixed_v1(),
        start_zibo_v1_cut, watch_zibo_v1_cut)
    add_event("e2_fo_v1", "to_v1", "Engine 2 Failure, Flameout (V1)", rng_fixed_v1(),
        EV.start_zibo_v1_cut_eng2, EV.watch_zibo_eng2_v1)
    add_event("e1_ff_v1", "to_v1", "Engine 1 Fire; Immediate Failure (V1)", rng_fixed_v1())
    add_event("e2_ff_v1", "to_v1", "Engine 2 Fire; Immediate Failure (V1)", rng_fixed_v1())

    -- During Climb
    add_group("cl_v2", "climb", "Engine Failure or Fire at or soon after V2", "v2",
        "Takeoff thrust set and radio altitude below 1,500 ft. Numbers are knots from FMC V2.")
    add_event("e1_fo_v2", "cl_v2", "Engine 1 Failure, Flameout (climb, at or soon after V2)",
        rng_v2(0, 10), start_zibo_eng1_now)
    add_event("e2_fo_v2", "cl_v2", "Engine 2 Failure, Flameout (climb, at or soon after V2)",
        rng_v2(0, 10), EV.start_zibo_eng2_now)
    add_event("e1_ff_v2", "cl_v2", "Engine 1 Fire; Immediate Failure (climb, at or soon after V2)", rng_v2(0, 10))
    add_event("e2_ff_v2", "cl_v2", "Engine 2 Fire; Immediate Failure (climb, at or soon after V2)", rng_v2(0, 10))

    add_group("cl_windshear", "climb", "Windshear", "climb",
        "Hold for now. Radio altitude, so this still works at a high-elevation airport.")
    add_event("windshear_climb", "cl_windshear", "Windshear (climb)",
        rng_alt(400, 1000, "ge", radio_alt_ft, "Radio alt"))

    add_group("cl_fire", "climb", "Engine Fire or Overheat", "climb")
    add_event("e1_fire_climb", "cl_fire", "Engine 1 Fire; no Failure (climb)", rng_alt(400, 14000, "ge"))
    add_event("e2_fire_climb", "cl_fire", "Engine 2 Fire; no Failure (climb)", rng_alt(400, 14000, "ge"))
    add_event("e1_ovht_climb", "cl_fire", "Engine 1 Overheat; no Failure (climb)", rng_alt(400, 14000, "ge"))
    add_event("e2_ovht_climb", "cl_fire", "Engine 2 Overheat; no Failure (climb)", rng_alt(400, 14000, "ge"))

    add_group("cl_airspeed", "climb", "Unreliable Airspeed", "climb", "Hold for now.")
    add_event("unreliable_asi", "cl_airspeed", "Unreliable Airspeed (climb)",
        rng_alt(1000, 1500, "ge"), nil, nil, true)

    add_group("cl_turb", "climb", "Unexpected Moderate Turbulence", "climb", "Hold for now.")
    add_event("turb_climb", "cl_turb", "Unexpected Moderate Turbulence (climb)", rng_alt(1000, 10000, "ge"))

    add_group("cl_upset", "climb", "Upset", "climb", "Hold for now.")
    add_event("upset_climb", "cl_upset", "Upset (climb)", rng_alt(1000, 10000, "ge"))

    add_group("cl_tcas", "climb", "TCAS", "climb", "Hold for now.")
    add_event("tcas_climb", "cl_tcas", "TCAS (climb)", rng_alt(1000, 10000, "ge"))

    add_group("cl_cabin", "climb", "Cabin Altitude Warning and Rapid Decompression", "climb")
    add_event("cabin_zibo", "cl_cabin",
        "Cabin Altitude Warning and Rapid Decompression (climb)",
        rng_alt(10000, 14000, "ge"), start_zibo_rapid_dep)

    add_group("cl_smoke", "climb", "Smoke, Fire, Fumes", "climb", "Hold for now.")
    add_event("smoke_climb", "cl_smoke", "Smoke, Fire, Fumes (climb)", rng_alt(1000, 10000, "ge"))

    add_group("cl_door", "climb", "Flight Deck Door EMER Entry Active", "climb", "Hold for now.")
    add_event("door_climb", "cl_door", "Flight Deck Door EMER Entry Active (climb)",
        rng_alt(1000, 10000, "ge"))

    add_group("cl_dual", "climb", "Loss of Thrust in Both Engines", "climb")
    add_event("dual_engine", "cl_dual", "Engine 1 and 2 Failure (climb)",
        rng_alt(2000, 14000, "ge"), EV.start_zibo_both_now)

    -- During Approach
    add_group("ap_engine", "approach", "Engine Failure or Fire", "approach")
    add_event("e1_fo_app", "ap_engine", "Engine 1 Failure, Flameout (approach)",
        rng_alt(14000, 1000, "lt"), start_zibo_eng1_now)
    add_event("e2_fo_app", "ap_engine", "Engine 2 Failure, Flameout (approach)",
        rng_alt(14000, 1000, "lt"), EV.start_zibo_eng2_now)
    add_event("e1_fire_app", "ap_engine", "Engine 1 Fire; no Failure (approach)", rng_alt(14000, 1000, "lt"))
    add_event("e2_fire_app", "ap_engine", "Engine 2 Fire; no Failure (approach)", rng_alt(14000, 1000, "lt"))
    add_event("e1_ff_app", "ap_engine", "Engine 1 Fire; Immediate Failure (approach)", rng_alt(14000, 1000, "lt"))
    add_event("e2_ff_app", "ap_engine", "Engine 2 Fire; Immediate Failure (approach)", rng_alt(14000, 1000, "lt"))
    add_event("e1_ovht_app", "ap_engine", "Engine 1 Overheat; no Failure (approach)", rng_alt(14000, 1000, "lt"))
    add_event("e2_ovht_app", "ap_engine", "Engine 2 Overheat; no Failure (approach)", rng_alt(14000, 1000, "lt"))

    add_group("ap_upset", "approach", "Upset", "approach", "Hold for now.")
    add_event("upset_app", "ap_upset", "Upset (approach)", rng_alt(14000, 1000, "lt"))

    add_group("ap_gpws", "approach", "GPWS", "approach", "Hold for now.")
    add_event("gpws_app", "ap_gpws", "GPWS (approach)", rng_alt(14000, 1000, "lt"))

    add_group("ap_tcas", "approach", "TCAS", "approach", "Hold for now.")
    add_event("tcas_app", "ap_tcas", "TCAS, Climb (approach)",
        rng_alt(14000, 1000, "lt"), callout_execute("tcas_climb"))

    add_group("ap_ga_med", "approach", "Go-around - Medium Altitude", "approach", "Hold for now.")
    add_event("ga_med", "ap_ga_med", "Go-around - Medium Altitude (approach)",
        rng_alt(14000, 1000, "lt"))

    add_group("ap_ga_low", "approach", "Go-around - Low Altitude", "approach", "Hold for now.")
    add_event("ga_tower", "ap_ga_low", "Tower called", rng_alt(14000, 1000, "lt"))
    add_event("ga_windshear", "ap_ga_low", "Go Around, Windshear Ahead",
        rng_alt(14000, 1000, "lt"), callout_execute("ga_windshear"))
end

local function base_dir()
    local dir = SCRIPT_DIRECTORY or ""
    if dir ~= "" and not dir:match("[/\\]$") then dir = dir .. "/" end
    return dir
end

local function ranges_path()
    return base_dir() .. "event_inducer_ranges.txt"
end

local function scenarios_path()
    return base_dir() .. "event_inducer_scenarios.txt"
end

-- All saved scenarios share one file, one "[name]" section each, in save order.
local function read_scenario_file()
    local list = {}
    local f = io.open(scenarios_path(), "r")
    if not f then return list end
    local current = nil
    for line in f:lines() do
        local name = line:match("^%[(.+)%]$")
        if name then
            current = { name = name, lines = {} }
            list[#list + 1] = current
        elseif current and line ~= "" then
            current.lines[#current.lines + 1] = line
        end
    end
    f:close()
    return list
end

local live_ranges = {}
local shown_ranges = nil

local function default_ranges()
    live_ranges = {}
    for _, ev in ipairs(EVENTS) do
        if ev.range.kind == "value" then
            live_ranges[ev.id] = {
                earliest = ev.range.earliest.value,
                latest = ev.range.latest.value,
            }
        end
    end
end

local function clamp_num(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function load_range_file()
    local f = io.open(ranges_path(), "r")
    if not f then return false end
    local parsed = {}
    for line in f:lines() do
        local id, a, b = line:match("^([%w_]+)=(%-?%d+),(%-?%d+)$")
        local ev = id and EVENTS_BY_ID[id]
        if ev and ev.range.kind == "value" then
            parsed[id] = {
                earliest = clamp_num(tonumber(a), ev.range.earliest.min, ev.range.earliest.max),
                latest = clamp_num(tonumber(b), ev.range.latest.min, ev.range.latest.max),
            }
        end
    end
    f:close()
    default_ranges()
    for id, pair in pairs(parsed) do live_ranges[id] = pair end
    return true
end

local function write_range_file()
    local f, err = io.open(ranges_path(), "w")
    if not f then return false, tostring(err) end
    f:write("# Single-Event Generator trigger values. id=earliest,latest\n")
    for _, ev in ipairs(EVENTS) do
        local pair = live_ranges[ev.id]
        if pair then
            f:write(string.format("%s=%d,%d\n", ev.id, pair.earliest, pair.latest))
        end
    end
    f:close()
    return true
end

local function snapshot_ranges()
    load_range_file()
    shown_ranges = {}
    for id, pair in pairs(live_ranges) do
        shown_ranges[id] = { earliest = pair.earliest, latest = pair.latest }
    end
end

local function ranges_differ()
    if shown_ranges == nil then return false end
    for id, pair in pairs(live_ranges) do
        local shown = shown_ranges[id]
        if shown == nil or shown.earliest ~= pair.earliest or shown.latest ~= pair.latest then
            return true
        end
    end
    return false
end

default_ranges()
load_range_file()

local function bound_label(mode, value)
    if mode == "abs" then return tostring(value) end
    local tag = "V2"
    if mode == "v1" then tag = "V1" elseif mode == "vr" then tag = "VR" end
    if value == 0 then return tag end
    if value > 0 then return tag .. "+" .. value end
    return tag .. tostring(value)
end

local function range_text(ev, store)
    if ev.range.kind == "fixed" then return ev.range.text end
    local pair = store[ev.id]
    if pair == nil then return ev.range.label end
    return string.format("%s: %s to %s", ev.range.label,
        bound_label(ev.range.earliest.mode, pair.earliest),
        bound_label(ev.range.latest.mode, pair.latest))
end

local function field_label(bound, side, unit)
    if bound.mode == "abs" then return side .. " (" .. unit .. ")" end
    if bound.mode == "v1" then return side .. " (knots from V1)" end
    if bound.mode == "vr" then return side .. " (knots from VR)" end
    return side .. " (knots from V2)"
end

local function resolve_bound(bound, typed)
    if bound.mode == "abs" then return typed end
    local base, name = v2_kts(), "V2"
    if bound.mode == "v1" then
        base, name = v1_kts(), "V1"
    elseif bound.mode == "vr" then
        base, name = vr_kts(), "VR"
    end
    if base == nil or base <= 0 then
        return nil, name .. " is not set on the FMC."
    end
    return base + typed
end

local function resolved_hint(ev, pair)
    if ev.range.kind ~= "value" then
        return "FMC V1 now " .. fmt_vspd(v1_kts()) .. " kt"
    end
    local function one(bound, typed)
        if bound.mode == "abs" then
            return tostring(typed) .. " " .. ev.range.unit
        end
        local value, err = resolve_bound(bound, typed)
        if err then return err end
        return string.format("%s = %.0f %s", bound_label(bound.mode, typed), value, ev.range.unit)
    end
    return "Resolved now: " .. one(ev.range.earliest, pair.earliest)
        .. "   to   " .. one(ev.range.latest, pair.latest)
end

local function validate_typed(ev, earliest, latest)
    local e, l = ev.range.earliest, ev.range.latest
    if earliest < e.min or earliest > e.max then
        return false, string.format("Earliest must be from %d to %d.", e.min, e.max)
    end
    if latest < l.min or latest > l.max then
        return false, string.format("Latest must be from %d to %d.", l.min, l.max)
    end
    if e.mode == l.mode then
        if ev.range.op == "lt" and earliest < latest then
            return false, "For a descending trigger, earliest is the higher number and latest is the lower number."
        end
        if ev.range.op ~= "lt" and earliest > latest then
            return false, "Earliest cannot be past latest."
        end
    end
    return true
end

-- ------------------------------------------------------------
--  Selection state
-- ------------------------------------------------------------
local function new_page()
    local page = { groups = {}, events = {}, secondary = {}, no_event = "off", custom = 50 }
    for _, g in ipairs(GROUPS) do page.secondary[g.id] = "none" end
    return page
end

local pages = { primary = new_page(), a = new_page(), b = new_page() }
local scenario_tab = "primary"
local scenario_name = "Scenario 1"
local scenario_pick = ""
local scenario_names = {}

local single_id = nil
for _, ev in ipairs(EVENTS) do
    if ev.execute then single_id = ev.id; break end
end
if single_id == nil then single_id = EVENTS[1].id end

local draft_e, draft_l = 0, 0
local draft_for = nil
local show_debug = CFG.SHOW_DEBUG_DEFAULT
local ui_notice = ""

local session = {
    owner = nil,       -- "single" | "scenario"
    state = "idle",    -- "idle" | "active" | "active_none"
    items = {},
    status = "Not active.",
    reveal = false,
    note = nil,
}

local function implemented_list(group)
    local list = {}
    for _, ev in ipairs(group.events) do
        if ev.execute then list[#list + 1] = ev end
    end
    return list
end

local function set_group(page, group, on)
    page.groups[group.id] = on and true or false
    for _, ev in ipairs(group.events) do
        if on and ev.execute then
            page.events[ev.id] = true
        else
            page.events[ev.id] = nil
        end
    end
end

local function set_event(page, ev, on)
    if on then
        page.events[ev.id] = true
        page.groups[ev.group] = true
        return
    end
    page.events[ev.id] = nil
    local still = false
    for _, other in ipairs(GROUPS_BY_ID[ev.group].events) do
        if page.events[other.id] then still = true end
    end
    if not still then page.groups[ev.group] = false end
end

local function eligible_groups(page)
    local list = {}
    for _, group in ipairs(GROUPS) do
        local picked = {}
        for _, ev in ipairs(group.events) do
            if ev.execute and page.events[ev.id] then
                picked[#picked + 1] = ev
            end
        end
        if #picked > 0 then
            list[#list + 1] = { group = group, events = picked }
        end
    end
    return list
end

local function page_problems(page, title)
    local msgs = {}
    for _, group in ipairs(GROUPS) do
        if page.groups[group.id] then
            local any = false
            for _, ev in ipairs(group.events) do
                if ev.execute and page.events[ev.id] then any = true end
            end
            if not any then
                msgs[#msgs + 1] = title .. ' "' .. group.label .. '" is checked, but no available event inside it is selected.'
            end
        end
    end
    return msgs
end

local function pct_text(value)
    local nearest = math.floor(value + 0.5)
    if math.abs(value - nearest) < 0.05 then return nearest .. "%" end
    return string.format("%.1f%%", value)
end

-- Returns kind "event" (event, group), "none", or "error" (message).
local function roll_page(page)
    local groups = eligible_groups(page)
    local n = #groups
    local mode = page.no_event
    if n == 0 and mode == "off" then
        return "error", "Select an event group or No Event."
    end
    if mode == "custom" and (page.custom < 0 or page.custom > 100) then
        return "error", "Custom probability must be from 0 to 100."
    end
    if mode == "custom" and n == 0 and page.custom < 100 then
        return "error", "Custom No Event is below 100%, but no group is selected to take the rest."
    end
    local roll = math.random() * 100
    local function pick(index)
        local bucket = groups[index]
        return "event", bucket.events[math.random(#bucket.events)], bucket.group
    end
    if mode == "custom" then
        if roll < page.custom or n == 0 then return "none" end
        local share = (100 - page.custom) / n
        local index = math.floor((roll - page.custom) / share) + 1
        if index < 1 then index = 1 end
        if index > n then index = n end
        return pick(index)
    end
    if mode == "default" then
        local share = 100 / (n + 1)
        local index = math.floor(roll / share) + 1
        if index > n then return "none" end
        return pick(index)
    end
    local share = 100 / n
    local index = math.floor(roll / share) + 1
    if index > n then index = n end
    return pick(index)
end

local function arm_item(ev, role, store)
    local item = {
        event_id = ev.id, role = role, fired = false, missed = false, prev = nil,
    }
    if ev.range.kind == "fixed" then
        item.text = ev.range.text
        return item
    end
    local pair = store[ev.id]
    local earliest, e_err = resolve_bound(ev.range.earliest, pair.earliest)
    if e_err then return nil, ev.short .. ": " .. e_err end
    local latest, l_err = resolve_bound(ev.range.latest, pair.latest)
    if l_err then return nil, ev.short .. ": " .. l_err end
    if ev.range.op == "lt" and earliest < latest then
        return nil, string.format("%s: earliest (%.0f) is below latest (%.0f).", ev.short, earliest, latest)
    end
    if ev.range.op ~= "lt" and earliest > latest then
        return nil, string.format("%s: earliest (%.0f) is past latest (%.0f).", ev.short, earliest, latest)
    end
    local lo = math.floor(math.min(earliest, latest) + 0.5)
    local hi = math.floor(math.max(earliest, latest) + 0.5)
    if lo < 0 then lo = 0 end
    if hi < lo then hi = lo end
    item.lo, item.hi = lo, hi
    item.target = math.random(lo, hi)
    return item
end

local function item_blurb(item)
    local ev = EVENTS_BY_ID[item.event_id]
    if item.detail then return item.role .. ": " .. item.detail end
    if item.fired then return item.role .. " fired: " .. ev.short end
    if item.missed then
        return item.role .. " missed: " .. ev.short .. " (trigger window already passed)"
    end
    if ev.range.kind == "fixed" then
        return item.role .. " waiting: " .. ev.short .. " (" .. item.text .. ")"
    end
    return string.format("%s waiting: %s (%s %d %s)",
        item.role, ev.short, ev.range.label, item.target, ev.range.unit)
end

local function rebuild_status()
    if session.state == "idle" then return end
    local who = (session.owner == "single") and "Single-Event" or "Scenario"
    session.status = who .. " active."
end

local function clear_effects()
    clear_asi_fault()
    clear_rapid_dep()
    clear_cabin_ramp()
    EV.clear_zibo_engine()
    EV.clear_doors_mc()
    EV.clear_takeoff_config()
    stop_callouts()
    exec.method, exec.verify_at = nil, nil
    exec.at_ias, exec.at_asi, exec.at_fo, exec.at_gs = nil, nil, nil, nil
    exec.at_value = nil
end

local function window_passed(item, ev, value)
    -- Descending windows (approach) are often below the aircraft on the ground.
    -- Do not cancel them until the airplane has been inside the window and then
    -- left through the bottom, or is already on the approach below the window.
    if ev.range.op == "lt" then
        if value >= item.lo then
            item.seen_window = true
            return false
        end
        if item.seen_window then return true end
        return is_descending() and flaps_at_least_1()
    end
    return value > item.hi
end

local function value_hit(item, ev, value)
    local prev = item.prev
    if ev.range.op == "lt" then
        if value <= item.target and value >= item.lo then return true end
        if prev ~= nil and prev > item.target and value <= item.target then return true end
        return false
    end
    if value >= item.target and value <= item.hi then return true end
    if prev ~= nil and prev < item.target and value >= item.target then return true end
    return false
end

local function fire_item(item, ev)
    item.fired = true
    exec.at_value = item.last_val or ias_kts()
    exec.at_ias = ias_kts()
    exec.at_asi = asi_gauge_kts()
    exec.at_fo = fo_asi_kts()
    exec.at_gs = gs_kts()
    ev.execute()
    log("fired " .. item.role .. ": " .. ev.name .. " | " .. tostring(exec.method))
    rebuild_status()
end

local function sync_draft()
    if draft_for == single_id then return end
    draft_for = single_id
    local ev = EVENTS_BY_ID[single_id]
    if ev.range.kind == "value" then
        local pair = live_ranges[ev.id]
        draft_e, draft_l = pair.earliest, pair.latest
    end
end

local function commit_draft()
    local ev = EVENTS_BY_ID[single_id]
    if ev.range.kind ~= "value" then
        ui_notice = "This event has no typed range."
        return
    end
    if type(draft_e) ~= "number" or type(draft_l) ~= "number" then
        ui_notice = "Enter a number in both fields."
        return
    end
    local ok, err = validate_typed(ev, draft_e, draft_l)
    if not ok then
        ui_notice = err
        return
    end
    live_ranges[ev.id].earliest = draft_e
    live_ranges[ev.id].latest = draft_l
    local wrote, werr = write_range_file()
    if not wrote then
        ui_notice = "Could not save trigger ranges (" .. tostring(werr) .. ")."
        return
    end
    ui_notice = "Saved " .. range_text(ev, live_ranges) .. "."
    log("range saved " .. ev.id .. " " .. ui_notice .. " -> " .. ranges_path())
end

local function pending_tag(ev)
    if ev.hold then return "on hold" end
    return "not available yet"
end

local function group_pending_tag(group)
    for _, ev in ipairs(group.events) do
        if not ev.hold then return "not available yet" end
    end
    return "on hold"
end

local function activate_single()
    if session.state ~= "idle" then return end
    local ev = EVENTS_BY_ID[single_id]
    if ev.execute == nil then
        if ev.hold then
            ui_notice = "This event is on hold. It needs an update before it can be used."
        else
            ui_notice = "This event is not available yet. You can still save its trigger range."
        end
        return
    end
    local item, err = arm_item(ev, "Event", live_ranges)
    if not item then
        ui_notice = err
        return
    end
    clear_effects()
    session.owner = "single"
    session.state = "active"
    session.items = { item }
    session.reveal = false
    session.note = nil
    ui_notice = ""
    rebuild_status()
    log("single armed: " .. ev.name .. " | " .. item_blurb(item))
end

local function activate_scenario()
    if session.state ~= "idle" then return end
    if shown_ranges == nil then snapshot_ranges() end
    local problems = {}
    local function take(list)
        for _, msg in ipairs(list) do problems[#problems + 1] = msg end
    end
    take(page_problems(pages.primary, "Primary"))
    take(page_problems(pages.a, "Secondary A"))
    take(page_problems(pages.b, "Secondary B"))
    if #problems > 0 then
        ui_notice = table.concat(problems, " ")
        return
    end

    local kind, ev, group = roll_page(pages.primary)
    if kind == "error" then ui_notice = ev; return end

    local items = {}
    local note = nil
    if kind == "event" then
        local item, err = arm_item(ev, "Primary", shown_ranges)
        if not item then ui_notice = err; return end
        items[#items + 1] = item
        log("scenario primary: " .. ev.name .. " | " .. item_blurb(item))
        local which = pages.primary.secondary[group.id] or "none"
        if which == "a" or which == "b" then
            local sec_page = (which == "a") and pages.a or pages.b
            local skind, sev, sgroup = roll_page(sec_page)
            if skind == "error" then
                ui_notice = "Secondary " .. string.upper(which) .. ": " .. sev
                return
            end
            if skind == "event" then
                if sev.id == ev.id then
                    note = "Secondary rolled the same event, so it runs once."
                    log("scenario secondary skipped, same event " .. sev.id)
                else
                    local sitem, serr = arm_item(sev, "Secondary", shown_ranges)
                    if not sitem then ui_notice = serr; return end
                    items[#items + 1] = sitem
                    log("scenario secondary: " .. sev.name .. " from " .. sgroup.label)
        end
    else
                log("scenario secondary roll: no event")
            end
        end
    else
        log("scenario roll: no event")
    end

    clear_effects()
    session.owner = "scenario"
    session.items = items
    if #items == 0 then
        session.state = "active_none"
    else
        session.state = "active"
    end
    session.note = note
    session.reveal = false
    ui_notice = ""
    rebuild_status()
end

local function deactivate()
    clear_effects()
    session.owner = nil
    session.state = "idle"
    session.items = {}
    session.reveal = false
    session.note = nil
    session.status = "Deactivated. Scripted failures were cleared."
    log("deactivated")
end

local function reset_all()
    deactivate()
    if REF_ENG1_FAIL then set(REF_ENG1_FAIL, 0) end
    exec.failure_used = false
    session.status = "Reset. Put a start lever back to IDLE yourself if it was moved to cutoff."
    ui_notice = ""
    log("reset")
end

local function safe_name(text)
    local name = tostring(text or "")
    name = name:gsub("^%s+", ""):gsub("%s+$", "")
    name = name:gsub("[^%w%s%-%_]", "")
    name = name:gsub("%s+", " ")
    if name == "" then return nil end
    if #name > 60 then name = name:sub(1, 60) end
    return name
end

local function refresh_scenario_names()
    scenario_names = {}
    for _, entry in ipairs(read_scenario_file()) do
        scenario_names[#scenario_names + 1] = entry.name
    end
    table.sort(scenario_names)
end

local function save_scenario()
    local name = safe_name(scenario_name)
    if not name then
        ui_notice = "Enter a scenario name before saving."
        return
    end
    scenario_name = name
    local lines = { "version=1" }
    local function write_page(key, page)
        lines[#lines + 1] = string.format("%s.no_event=%s", key, page.no_event)
        lines[#lines + 1] = string.format("%s.custom=%d", key, page.custom or 0)
        for _, group in ipairs(GROUPS) do
            if page.groups[group.id] then
                lines[#lines + 1] = string.format("%s.group.%s=1", key, group.id)
            end
            if key == "primary" and page.secondary[group.id] and page.secondary[group.id] ~= "none" then
                lines[#lines + 1] = string.format("primary.secondary.%s=%s", group.id, page.secondary[group.id])
            end
        end
        for _, ev in ipairs(EVENTS) do
            if page.events[ev.id] then
                lines[#lines + 1] = string.format("%s.event.%s=1", key, ev.id)
            end
        end
    end
    write_page("primary", pages.primary)
    write_page("a", pages.a)
    write_page("b", pages.b)

    local all = read_scenario_file()
    local replaced = false
    for _, entry in ipairs(all) do
        if entry.name == name then
            entry.lines = lines
            replaced = true
        end
    end
    if not replaced then all[#all + 1] = { name = name, lines = lines } end

    local f, err = io.open(scenarios_path(), "w")
    if not f then
        ui_notice = "Could not save scenario (" .. tostring(err) .. ")."
        return
    end
    for _, entry in ipairs(all) do
        f:write("[" .. entry.name .. "]\n")
        for _, line in ipairs(entry.lines) do f:write(line .. "\n") end
        f:write("\n")
    end
    f:close()
    scenario_pick = name
    refresh_scenario_names()
    ui_notice = 'Saved scenario "' .. name .. '".'
    log(ui_notice .. " -> " .. scenarios_path())
end

local function load_scenario(name)
    local found = nil
    for _, entry in ipairs(read_scenario_file()) do
        if entry.name == name then found = entry end
    end
    if not found then
        ui_notice = 'Could not find scenario "' .. name .. '".'
        return
    end
    local fresh = { primary = new_page(), a = new_page(), b = new_page() }
    for _, line in ipairs(found.lines) do
        local key, val = line:match("^([^=]+)=(.*)$")
        if key ~= "version" and key ~= nil then
            local pg, kind, id = key:match("^(%w+)%.(%w+)%.(.+)$")
            if pg and fresh[pg] then
                if kind == "group" and GROUPS_BY_ID[id] and val == "1" then
                    fresh[pg].groups[id] = true
                elseif kind == "event" and EVENTS_BY_ID[id] and val == "1" then
                    fresh[pg].events[id] = true
                elseif kind == "secondary" and pg == "primary"
                    and (val == "a" or val == "b" or val == "none") then
                    fresh[pg].secondary[id] = val
                end
            else
                local pg2, field = key:match("^(%w+)%.(%w+)$")
                if pg2 and fresh[pg2] and field == "no_event"
                    and (val == "off" or val == "default" or val == "custom") then
                    fresh[pg2].no_event = val
                elseif pg2 and fresh[pg2] and field == "custom" then
                    local n = tonumber(val)
                    if n then fresh[pg2].custom = clamp_num(math.floor(n), 0, 100) end
                end
            end
        end
    end
    for _, page in pairs(fresh) do
        for _, ev in ipairs(EVENTS) do
            if page.events[ev.id] and ev.execute == nil then page.events[ev.id] = nil end
            if page.events[ev.id] then page.groups[ev.group] = true end
        end
    end
    pages = fresh
    scenario_name = name
    scenario_pick = name
    ui_notice = 'Loaded scenario "' .. name .. '".'
    log(ui_notice)
end

-- ------------------------------------------------------------
--  Per-frame check
-- ------------------------------------------------------------
-- Creating a float window from inside another window's ImGui builder crashes
-- FlyWithLua. Buttons only set this flag; the frame loop opens it next frame.
local pending_sg_open = false

function ei_frame()
    if pending_sg_open then
        pending_sg_open = false
        local ok, err = pcall(sg_show_window)
        if not ok then
            log("Scenario Generator open failed: " .. tostring(err))
            ui_notice = "Could not open Scenario Generator: " .. tostring(err)
        end
    end
    update_flight_track()
    if session.state ~= "active" then return end
    verify_shutdown()
    for _, item in ipairs(session.items) do
        local ev = EVENTS_BY_ID[item.event_id]
        if item.fired then
            if ev.maintain then
                local msg = ev.maintain()
                if type(msg) == "string" and msg ~= item.detail then
                    item.detail = msg
                    rebuild_status()
                end
            end
        elseif not item.missed then
            if ev.range.kind == "fixed" then
                if gate_ok(ev) then
                    fire_item(item, ev)
                elseif ev.gate == "takeoff" and (not on_ground()) and ias_kts() > 80 then
                    item.missed = true
                    log("missed " .. item.role .. ": " .. ev.name .. " (already airborne)")
                    rebuild_status()
                end
            else
                local value = ev.range.get()
                item.last_val = value
                if gate_ok(ev) and value_hit(item, ev, value) then
                    fire_item(item, ev)
                elseif window_passed(item, ev, value) then
                    item.missed = true
                    log("missed " .. item.role .. ": " .. ev.name .. " value=" .. tostring(value))
                    rebuild_status()
                end
                item.prev = value
            end
        end
    end
end
do_every_frame("ei_frame()")

function ei_draw()
    if cabin_ramp.active and cabin_ramp.current ~= nil and REF_CABIN_ALT then
        EI_CABIN_ALT = cabin_ramp.current
    end
end
do_every_draw("ei_draw()")

function ei_on_exit()
    clear_effects()
end
do_on_exit("ei_on_exit()")

local avail_count = 0
for _, ev in ipairs(EVENTS) do
    if ev.execute then avail_count = avail_count + 1 end
end
log(string.format("v0.12.11 ready: %d events in the master list, %d available now", #EVENTS, avail_count))

-- ------------------------------------------------------------
--  GUI
-- ------------------------------------------------------------
local COL = {   -- ImGui format 0xAABBGGRR
    CYAN = 0xFFFFE655,
    AMBER = 0xFF30D8FF,
    RED = 0xFF5050FF,
    GREEN = 0xFF60E060,
    GREY = 0xFFB0B0B0,
    BLUE = 0xFFE09040,
    PURPLE = 0xFFC060C0,
    GROUP = 0xFF0090BF,  -- Master Event List group gold, #bf9000
    EVENT = 0xFFFF0099,  -- Master Event List event purple, #9900ff
    TRIGGER = 0xFF2541CC,  -- Master Event List trigger red, #cc4125
}
local BTN = {
    GREEN = 0xFF3C9C1E,
    RED = 0xFF2020B0,
    GREY = 0xFF505050,
    BLUE = 0xFFB06020,
    PURPLE = 0xFF804080,
}

local has_colors = imgui.PushStyleColor and imgui.constant and imgui.constant.Col

local function ctext(color, text)
    if has_colors then
        imgui.PushStyleColor(imgui.constant.Col.Text, color)
        imgui.TextUnformatted(text)
        imgui.PopStyleColor()
    else
        imgui.TextUnformatted(text)
    end
end

local function colored_checkbox(label, selected, color)
    if not has_colors then return imgui.Checkbox(label, selected) end
    imgui.PushStyleColor(imgui.constant.Col.Text, color)
    local changed, value = imgui.Checkbox(label, selected)
    imgui.PopStyleColor()
    return changed, value
end

local function color_button(label, color, w, h)
    if not has_colors then return imgui.Button(label, w, h) end
    imgui.PushStyleColor(imgui.constant.Col.Button, color)
    imgui.PushStyleColor(imgui.constant.Col.ButtonHovered, color)
    imgui.PushStyleColor(imgui.constant.Col.ButtonActive, color)
    local pressed = imgui.Button(label, w, h)
    imgui.PopStyleColor()
    imgui.PopStyleColor()
    imgui.PopStyleColor()
    return pressed
end

local function input_int(label, value, lo, hi)
    if imgui.InputInt then
        local c, v = imgui.InputInt(label, value, 1, 10)
        return c, v
    end
    return imgui.SliderInt(label, value, lo, hi, "%d")
end

local function input_text(label, text, maxlen)
    if imgui.InputText == nil then
        imgui.TextUnformatted(label .. ": " .. tostring(text or ""))
        return false, text or ""
    end
    local ok, changed, value = pcall(imgui.InputText, label, tostring(text or ""), maxlen or 80)
    if not ok then
        imgui.TextUnformatted(label .. ": " .. tostring(text or ""))
        return false, text or ""
    end
    if value == nil then return changed and true or false, text or "" end
    return changed and true or false, value
end

local function session_locked()
    return session.state ~= "idle"
end

local function draw_status_line()
    local col = COL.GREEN
    if session.state == "active" or session.state == "active_none" then col = COL.AMBER end
    for _, item in ipairs(session.items) do
        if item.fired then col = COL.RED end
    end
    ctext(col, "Status: " .. session.status)
    if ui_notice ~= "" then ctext(COL.AMBER, ui_notice) end
end

local function draw_debug()
    ctext(COL.CYAN, "--- DEBUG ---")
    imgui.TextUnformatted(string.format("IAS (flight model) : %6.1f kts", ias_kts()))
    imgui.TextUnformatted(string.format("Capt ASI           : %6.1f kts", capt_asi_kts()))
    imgui.TextUnformatted(string.format("FO ASI (correct)   : %6.1f kts", fo_asi_kts()))
    imgui.TextUnformatted(string.format("GS                  : %6.1f kts", gs_kts()))
    imgui.TextUnformatted(string.format("Alt MSL             : %6.0f ft", alt_msl_ft()))
    imgui.TextUnformatted(string.format("FO alt (PFD)        : %6.0f ft", fo_alt_ft()))
    imgui.TextUnformatted(string.format("Cabin alt           : %6.0f ft", cabin_alt_ft()))
    imgui.TextUnformatted(string.format("Radio alt           : %6.0f ft", radio_alt_ft()))
    ctext(is_descending() and COL.GREEN or COL.GREY,
        string.format("Vertical speed      : %6.0f fpm (%s)", vs_fpm(),
            is_descending() and "descending" or "not descending"))
    imgui.TextUnformatted(string.format("Peak alt this flight: %6.0f ft   descended %d ft: %s",
        flight_track.peak, CFG.CLIMB_SPLIT_FT, flight_track.descended and "yes" or "no"))
    imgui.TextUnformatted("Flaps: " .. (REF_FLAP
        and string.format("%.2f (%s)", EI_FLAP, flaps_at_least_1() and "1 or greater" or "up")
        or "NOT FOUND"))
    local function gate_line(label, ok)
        ctext(ok and COL.GREEN or COL.GREY, string.format("%-22s [%s]", label, ok and "OK" or "--"))
    end
    gate_line("Takeoff gate", gate_takeoff())
    gate_line("Climb gate", gate_climb())
    gate_line("V2 gate", gate_v2())
    gate_line("Approach gate", gate_approach())

    for _, cl in ipairs(CALLOUTS) do
        local loaded = sounds[cl.key] ~= nil
        ctext(loaded and COL.GREY or COL.RED,
            string.format("%-20s: %s", cl.label .. " sound", loaded and "loaded" or "NOT FOUND"))
        if loaded then
            imgui.SameLine()
            if imgui.Button("Test##" .. cl.key) then play_callout(cl.key) end
        end
    end
    if REF_RAPID_DEP then
        local depress = EI_RAPID_DEP >= 0.5
        ctext(depress and COL.RED or COL.GREY,
            "Zibo rapid depress  : " .. (depress and "DEPRESS (1)" or "NONE (0)"))
    else
        ctext(COL.RED, "Zibo rapid depress  : NOT FOUND")
    end
    if cabin_ramp.active then
        ctext(COL.RED, string.format("Cabin ramp          : %.0f ft  (FO now %.0f ft)",
            cabin_ramp.current or 0, fo_alt_ft()))
    end
    imgui.TextUnformatted("Gear : " .. (gear_is_down() and "DOWN" or "UP / OFF / TRANSIT"))
    imgui.TextUnformatted("Air/ground sensor   : " ..
        (REF_ON_GROUND and (on_ground() and "GROUND" or "AIR") or "NOT FOUND"))
    ctext(takeoff_thrust() and COL.GREEN or COL.GREY,
        string.format("N1 eng 1 / eng 2     : %5.1f / %5.1f %%  (arm at >= %d%%)",
            n1_1(), n1_2(), V1CUT_ARM_N1))
    if REF_ENG1_RUNNING then
        imgui.TextUnformatted("Eng 1 running       : " .. (EI_ENG1_RUNNING == 1 and "yes" or "NO"))
    end
    if ZREF.eng2_running then
        imgui.TextUnformatted("Eng 2 running       : " .. (EI_ENG2_RUNNING == 1 and "yes" or "NO"))
    end
    ctext((ZREF.eng1_fire and EI_ZIBO_ENG1_FIRE ~= 0) and COL.RED or COL.GREY,
        "Zibo L eng fire     : " .. EV.eng_fail_text(ZREF.eng1_fire, function() return EI_ZIBO_ENG1_FIRE end))
    ctext((REF_ZIBO_ENG1_FAIL and EI_ZIBO_ENG1_FAIL ~= 0) and COL.RED or COL.GREY,
        string.format("Zibo L eng flameout : %s   (FMC V1 %s)", zibo_eng1_fail_text(), fmt_vspd(v1_kts())))
    ctext((ZREF.eng2_fail and EI_ZIBO_ENG2_FAIL ~= 0) and COL.RED or COL.GREY,
        "Zibo R eng flameout : " .. EV.eng_fail_text(ZREF.eng2_fail, function() return EI_ZIBO_ENG2_FAIL end))
    ctext((ZREF.eng1_fire_ann and EI_ENG1_FIRE_ANN >= 0.5) and COL.RED or COL.GREY,
        "Eng 1 fire light    : " .. EV.ann_state(ZREF.eng1_fire_ann, ZREF.eng1_fire_ann and EI_ENG1_FIRE_ANN or 0))
    ctext(EV.fire_only.active and COL.RED or COL.GREY,
        string.format("Eng 1 fire warning  : %s   (add-on %s, leaks %d)",
            EV.fire_only.active and (EV.fire_only.released and "released" or "ON") or "off",
            ZREF.fire_show and "installed" or "NOT updated", EV.fire_leaks()))
    ctext(COL.GREY, string.format("XP eng 1 failures   : fire %s  power %s  flameout %s  seize %s  burning %s",
        ZREF.xp_fire0 and tostring(EI_XP_FIRE0) or "-", ZREF.xp_fail0 and tostring(EI_XP_FAIL0) or "-",
        ZREF.xp_flameout0 and tostring(EI_XP_FLAMEOUT0) or "-", ZREF.xp_seize0 and tostring(EI_XP_SEIZE0) or "-",
        ZREF.xp_burning0 and string.format("%.2f", EI_XP_BURNING0) or "-"))
    ctext((ZREF.door_fwd_cargo and EI_DOOR_FWD_CARGO > 0.001) and COL.RED or COL.GREY,
        string.format("Fwd cargo door      : %.3f   (add-on %s)", EV.fwd_cargo_ratio(),
            ZREF.cargo_ajar and "installed" or "NOT updated"))
    ctext((ZREF.fwd_cargo_light and EI_FWD_CARGO_LIGHT >= 0.5) and COL.RED or COL.GREY,
        "FWD CARGO light     : " .. EV.ann_state(ZREF.fwd_cargo_light, ZREF.fwd_cargo_light and EI_FWD_CARGO_LIGHT or 0))
    ctext((ZREF.doors_light and EI_DOORS_LIGHT >= 0.5) and COL.RED or COL.GREY,
        "DOORS light         : " .. EV.ann_state(ZREF.doors_light, ZREF.doors_light and EI_DOORS_LIGHT or 0))
    ctext((ZREF.master_caution and EI_MASTER_CAUTION >= 0.5) and COL.RED or COL.GREY,
        "Master caution      : " .. EV.ann_state(ZREF.master_caution, ZREF.master_caution and EI_MASTER_CAUTION or 0))
    ctext((ZREF.tocfg_light and EI_TOCFG_LIGHT >= 0.5) and COL.RED or COL.GREY,
        "TO config light     : " .. EV.ann_state(ZREF.tocfg_light, ZREF.tocfg_light and EI_TOCFG_LIGHT or 0))
    ctext((ZREF.tocfg_warn and EI_TOCFG_WARN >= 0.5) and COL.RED or COL.GREY,
        "TO config warn      : " .. EV.ann_state(ZREF.tocfg_warn, ZREF.tocfg_warn and EI_TOCFG_WARN or 0))
    ctext((ZREF.sb_lever and EI_SB_LEVER > 0.01) and COL.RED or COL.GREY,
        string.format("Speedbrake lever    : %s",
            ZREF.sb_lever and string.format("%.2f", EI_SB_LEVER) or "NOT FOUND"))
    if REF_MIX1 then
        imgui.TextUnformatted(string.format("Eng 1 start lever : %.2f (%s)",
            EI_MIX1, lever_is_cutoff() and "CUTOFF" or "IDLE"))
    end
    ctext(REF_ASI_OFFSET and COL.GREY or COL.RED,
        "xlua add-on        : " .. ((REF_ASI_OFFSET == nil and "NOT installed")
            or (ZREF.cargo_ajar == nil and "OLD version (no door hold), copy the new one")
            or "installed (ASI + door hold)"))
    if asi_fault.active then
        ctext(COL.RED, string.format("ASI fault offset   : +%.1f kts (target +%d)",
            asi_fault.offset_now, CFG.ASI_FAULT_OFFSET))
        local delta = capt_asi_kts() - fo_asi_kts()
        ctext(math.abs(delta - asi_fault.offset_now) < 1 and COL.GREEN or COL.RED,
            string.format("Capt - FO          : %+.1f kts  (want %+.1f)", delta, asi_fault.offset_now))
        if REF_IAS_DISAGREE then
            ctext(EI_IAS_DISAGREE > 0 and COL.GREEN or COL.GREY,
                "IAS DISAGREE annun : " .. (EI_IAS_DISAGREE > 0 and "ON" or "off"))
        end
    end

end

local function draw_debug_session()
    if #session.items == 0 and session.state == "active_none" then
        ctext(COL.GREY, "Rolled: No event")
    end
    for _, item in ipairs(session.items) do
        local ev = EVENTS_BY_ID[item.event_id]
        ctext(COL.GREY, item_blurb(item))
        local g_ok = gate_ok(ev)
        ctext(g_ok and COL.GREEN or COL.RED,
            string.format("  gate %-10s [%s]", ev.gate, g_ok and "OK" or "--"))
        if ev.range.kind == "value" and item.target then
            local value = ev.range.get()
            local hit = value_hit(item, ev, value)
            ctext(hit and COL.GREEN or COL.RED,
                string.format("  %s %.0f  target %d  window %d-%d [%s]",
                    ev.range.label, value, item.target, item.lo, item.hi, hit and "OK" or "--"))
        end
    end
    if exec.at_value then
        ctext(COL.AMBER, string.format("Fired at value %.1f | IAS %.1f | Capt %.1f | FO %.1f | GS %.1f",
            exec.at_value, exec.at_ias or 0, exec.at_asi or 0, exec.at_fo or 0, exec.at_gs or 0))
    end
    if exec.method then ctext(COL.AMBER, "Execute method: " .. exec.method) end

    ctext(COL.GREY, "Sources:")
    for _, s in ipairs(sources) do
        ctext(s.name == "NOT FOUND" and COL.RED or COL.GREY,
            string.format("  %-22s %s", s.label, s.name))
    end
end

local draw_reveal_button

local function draw_single()
    local ev = EVENTS_BY_ID[single_id]
    local locked = session_locked()
    sync_draft()

    ctext(COL.AMBER, "SINGLE-EVENT GENERATOR")
    imgui.SameLine()
    -- Do not call float_wnd_create here. That crashes FlyWithLua mid-draw.
    if imgui.Button("Open Scenario Generator", 200, 22) then
        pending_sg_open = true
        ui_notice = "Opening Scenario Generator..."
    end
    ctext(COL.GREY, "Activate always runs this event. There is no probability here.")
    ctext(COL.GREY, "Scenario Generator can also be opened from Plugins > FlyWithLua > FlyWithLua Macros.")
    imgui.PushItemWidth(720)
    local combo_label = ev.name
    if ev.execute == nil then combo_label = combo_label .. "  [" .. pending_tag(ev) .. "]" end
    if imgui.BeginCombo("Event", combo_label) then
        for _, candidate in ipairs(EVENTS) do
            local available = candidate.execute ~= nil
            local label = candidate.name
            if not available then label = label .. "  [" .. pending_tag(candidate) .. "]" end
            if not available and has_colors then
                imgui.PushStyleColor(imgui.constant.Col.Text, COL.GREY)
            end
            if imgui.Selectable(label, candidate.id == single_id) and not locked then
                single_id = candidate.id
                draft_for = nil
            end
            if not available and has_colors then
                imgui.PopStyleColor()
            end
        end
        imgui.EndCombo()
    end
    imgui.PopItemWidth()

    if ev.execute == nil then
        if ev.hold then
            ctext(COL.GREY, "On hold. It needs an update before it can be used.")
        else
            ctext(COL.AMBER, "Not available yet. You can still set its trigger range for the scenario list.")
        end
    end

    if ev.range.kind == "fixed" then
        ctext(COL.GREY, "Trigger: " .. ev.range.text)
        ctext(COL.GREY, resolved_hint(ev, nil))
    else
        local pair = live_ranges[ev.id]
        if ev.range.op == "lt" then
            ctext(COL.GREY, "Descending trigger. Earliest is the higher number, latest is the lower number.")
        else
            ctext(COL.GREY, "One value between earliest and latest is chosen when you activate.")
        end
        if ev.range.earliest.mode ~= "abs" or ev.range.latest.mode ~= "abs" then
            ctext(COL.GREY, "Type the offset from the FMC speed. -5 means V1 minus 5. 0 means VR. 10 means V2 plus 10.")
        end
        imgui.PushID(ev.id)
        imgui.PushItemWidth(160)
        local c, v
        c, v = input_int(field_label(ev.range.earliest, "Earliest", ev.range.unit),
            draft_e, ev.range.earliest.min, ev.range.earliest.max)
        if c then draft_e = v end
        c, v = input_int(field_label(ev.range.latest, "Latest", ev.range.unit),
            draft_l, ev.range.latest.min, ev.range.latest.max)
        if c then draft_l = v end
        imgui.PopItemWidth()
        imgui.PopID()
        if color_button("Update", BTN.GREEN, 120, 28) then commit_draft() end
        imgui.SameLine()
        ctext(COL.GREY, "Saved: " .. range_text(ev, live_ranges))
        ctext(COL.GREY, resolved_hint(ev, { earliest = draft_e, latest = draft_l }))
        if draft_e ~= pair.earliest or draft_l ~= pair.latest then
            ctext(COL.AMBER, "Entered values are not saved until you click Update.")
        end
    end
    imgui.Separator()

    if not locked then
        local color = ev.execute and BTN.GREEN or BTN.GREY
        if color_button("Activate", color, 140, 30) then activate_single() end
    else
        color_button("Activate", BTN.GREY, 140, 30)
    end
    imgui.SameLine()
    if color_button("Deactivate", locked and BTN.RED or BTN.GREY, 140, 30) and locked then
        deactivate()
    end
    imgui.SameLine()
    if imgui.Button("Reset", 80, 30) then reset_all() end
    imgui.Separator()
    draw_status_line()
    draw_reveal_button(false)

    local changed, debug_on = imgui.Checkbox("Show debug", show_debug)
    if changed then show_debug = debug_on end
    if show_debug then
        imgui.Separator()
        draw_debug()
        draw_debug_session()
    end
end

local function draw_choice(id, label, selected)
    local c, v = imgui.Checkbox(label .. "##" .. id, selected)
    return c and v
end

local function draw_secondary_choice(page, group)
    imgui.TextUnformatted("    Secondary event:")
    imgui.SameLine()
    local function one(id, label, last)
        if draw_choice(group.id .. id, label, page.secondary[group.id] == id) and not session_locked() then
            page.secondary[group.id] = id
        end
        if not last then imgui.SameLine() end
    end
    one("none", "None", false)
    one("a", "A", false)
    one("b", "B", true)
end

local function draw_group(page, group, is_primary, store)
    local available = implemented_list(group)
    local locked = session_locked()
    imgui.PushID(group.id)
    if #available == 0 then
        local tag = group_pending_tag(group)
        ctext(COL.GROUP, group.label)
        imgui.SameLine()
        ctext(COL.GREY, "   (" .. tag .. ")")
        if group.note then ctext(COL.GREY, "    " .. group.note) end
        for _, ev in ipairs(group.events) do
            if #group.events > 1 then
                ctext(COL.EVENT, "        " .. ev.short)
                imgui.SameLine()
                ctext(COL.GREY, "    " .. range_text(ev, store) .. "   (" .. pending_tag(ev) .. ")")
            else
                ctext(COL.GREY, "        " .. range_text(ev, store) .. "   (" .. pending_tag(ev) .. ")")
            end
        end
        imgui.PopID()
        imgui.Separator()
        return
    end

    local checked = page.groups[group.id] and true or false
    local c, v = colored_checkbox(group.label, checked, COL.GROUP)
    if c and not locked then set_group(page, group, v) end
    if #group.events == 1 then
        imgui.SameLine()
        ctext(COL.AMBER, range_text(group.events[1], store))
    end
    if group.note then ctext(COL.GREY, "    " .. group.note) end
    if #group.events == 1 and group.events[1].short ~= group.label then
        ctext(COL.GREY, "        Runs: ")
        imgui.SameLine()
        ctext(COL.EVENT, group.events[1].short)
    end
    if #group.events > 1 then
        for _, ev in ipairs(group.events) do
            if ev.execute then
                imgui.PushID(ev.id)
                local on = page.events[ev.id] and true or false
                local ec, ev_on = colored_checkbox("    " .. ev.short, on, COL.EVENT)
                if ec and not locked then set_event(page, ev, ev_on) end
                imgui.SameLine()
                ctext(COL.AMBER, range_text(ev, store))
                imgui.PopID()
            else
                ctext(COL.EVENT, "        " .. ev.short)
                imgui.SameLine()
                ctext(COL.GREY, "    " .. range_text(ev, store) .. "   (" .. pending_tag(ev) .. ")")
            end
        end
    end
    if is_primary then draw_secondary_choice(page, group) end
    imgui.PopID()
    imgui.Separator()
end

local function phase_label(id)
    for _, phase in ipairs(PHASES) do
        if phase.id == id then return phase.label end
    end
    return id
end

local function draw_selection_tree(page, no_label, is_primary)
    local groups = eligible_groups(page)
    local n = #groups
    if n == 0 and page.no_event == "off" then
        ctext(COL.GREY, "Nothing selected on this page.")
        return
    end
    if page.no_event == "custom" and n == 0 then
        ctext(COL.GREY, string.format("%s custom %d%%. No group is selected for the other %d%%.",
            no_label, page.custom, 100 - page.custom))
        return
    end
    local no_pct, group_pct
    if page.no_event == "custom" then
        no_pct = page.custom
        group_pct = (100 - page.custom) / n
    elseif page.no_event == "default" then
        no_pct = 100 / (n + 1)
        group_pct = no_pct
    else
        group_pct = 100 / n
    end
    ctext(COL.GREY, "Selection")
    if no_pct then
        ctext(COL.GREY, "  " .. no_label .. "  " .. pct_text(no_pct))
    else
        ctext(COL.GREY, "  " .. no_label .. " is not in the roll.")
    end
    local phase_id = nil
    for _, bucket in ipairs(groups) do
        local group = bucket.group
        if group.phase ~= phase_id then
            phase_id = group.phase
            ctext(COL.CYAN, "  " .. phase_label(phase_id))
        end
        ctext(COL.GROUP, "    " .. group.label .. "  " .. pct_text(group_pct))
        local each = group_pct / #bucket.events
        for _, ev in ipairs(bucket.events) do
            ctext(COL.EVENT, "      " .. ev.short .. "  " .. pct_text(each))
        end
        if is_primary then
            local which = page.secondary[group.id]
            if which == "a" or which == "b" then
                local name = (which == "a") and "Secondary A" or "Secondary B"
                ctext(COL.GREY, "      If this group is picked, also roll " .. name .. ".")
            end
        end
    end
end

local function draw_armed_lines()
    if session.state == "idle" then
        ctext(COL.GREY, "Not active.")
        return
    end
    if session.state == "active_none" then
        ctext(COL.TRIGGER, "No event. The roll chose no failure.")
    else
        for _, item in ipairs(session.items) do
            ctext(COL.TRIGGER, item_blurb(item))
        end
    end
    if session.note and session.note ~= "" then
        ctext(COL.TRIGGER, session.note)
    end
end

function draw_reveal_button(plural)
    local label
    if session.reveal then
        label = plural and "Hide Activated Event(s)" or "Hide Activated Event"
    else
        label = plural and "Show Activated Event(s)" or "Show Activated Event"
    end
    if imgui.Button(label, plural and 220 or 200, 26) then
        session.reveal = not session.reveal
    end
    if session.reveal then draw_armed_lines() end
end

local function draw_no_event(page, title, is_primary)
    local locked = session_locked()
    local on = page.no_event ~= "off"
    local c, v = imgui.Checkbox(title, on)
    if c and not locked then
        if v then
            if page.no_event == "off" then page.no_event = "default" end
        else
            page.no_event = "off"
        end
    end
    if page.no_event ~= "off" then
        if draw_choice(title .. "def", "    Default probability (same probability as the other selected groups)",
            page.no_event == "default") and not locked then
            page.no_event = "default"
        end
        if draw_choice(title .. "cus", "    Custom percent", page.no_event == "custom") and not locked then
            page.no_event = "custom"
        end
        if page.no_event == "custom" then
    imgui.SameLine()
            imgui.PushItemWidth(110)
            local ic, iv = input_int("##custom" .. title, page.custom, 0, 100)
            imgui.PopItemWidth()
            imgui.SameLine()
            imgui.TextUnformatted("%")
            if ic and not locked then page.custom = clamp_num(iv, 0, 100) end
        end
    end
    draw_selection_tree(page, title, is_primary)
    draw_reveal_button(true)
end

local function draw_scenario_page(page, page_key, is_primary, no_label)
    local store = shown_ranges or live_ranges
    imgui.PushID(page_key)
    ctext(COL.GREY, "Checked events inside a group have an equal chance if that group is picked. One of them runs.")
    for _, phase in ipairs(PHASES) do
        local open = true
        if imgui.TreeNode then
            open = imgui.TreeNode(phase.label)
        else
            ctext(COL.CYAN, phase.label)
        end
        if open then
            ctext(COL.GREY, phase.note)
    imgui.Separator()
            for _, group in ipairs(GROUPS) do
                if group.phase == phase.id then
                    draw_group(page, group, is_primary, store)
                end
            end
            if imgui.TreeNode and imgui.TreePop then imgui.TreePop() end
        end
    end
    ctext(COL.CYAN, no_label .. "?")
    draw_no_event(page, no_label, is_primary)
    local problems = page_problems(page, is_primary and "Primary" or no_label)
    for _, msg in ipairs(problems) do ctext(COL.AMBER, msg) end
    imgui.PopID()
end

local function draw_scenario()
    local locked = session_locked()
    if shown_ranges == nil then snapshot_ranges() end

    ctext(COL.AMBER, "SCENARIO GENERATOR")
    ctext(COL.GREY, #EVENTS .. " events in the master list, " .. avail_count .. " available now. A row you cannot check is not available yet. A row marked on hold is waiting for an update.")
    if ranges_differ() then
        ctext(COL.AMBER, "Trigger ranges were saved in the Single-Event Generator. Click Update Triggers to load them here.")
    else
        ctext(COL.GREY, "Ranges were loaded when this window opened. Update Triggers reloads any that were saved after that.")
    end

    if color_button("Update Triggers", BTN.GREY, 150, 30) then
        snapshot_ranges()
        ui_notice = "Trigger ranges reloaded."
        log("scenario ranges reloaded from " .. ranges_path())
    end
    imgui.SameLine()
    if not locked then
        if color_button("Activate Scenario", BTN.GREEN, 170, 30) then activate_scenario() end
    else
        color_button("Activate Scenario", BTN.GREY, 170, 30)
    end
    imgui.SameLine()
    if color_button("Deactivate", locked and BTN.RED or BTN.GREY, 130, 30) and locked then
        deactivate()
    end
    imgui.SameLine()
    if imgui.Button("Reset", 80, 30) then reset_all() end

    imgui.PushItemWidth(240)
    local nc, nv = input_text("Scenario name", scenario_name, 80)
    if nc then scenario_name = nv end
    imgui.PopItemWidth()
    imgui.SameLine()
    if imgui.Button("Save Scenario", 140, 30) then save_scenario() end
    imgui.SameLine()
    imgui.PushItemWidth(220)
    if imgui.BeginCombo("Saved", scenario_pick ~= "" and scenario_pick or "(none)") then
        refresh_scenario_names()
        if #scenario_names == 0 then
            imgui.TextUnformatted("(no saved scenarios)")
        end
        for _, name in ipairs(scenario_names) do
            if imgui.Selectable(name, name == scenario_pick) then scenario_pick = name end
        end
        imgui.EndCombo()
    end
    imgui.PopItemWidth()
    imgui.SameLine()
    if imgui.Button("Load Scenario", 140, 30) then
        if locked then
            ui_notice = "Deactivate before loading a scenario."
        elseif scenario_pick == "" then
            ui_notice = "Choose a saved scenario first."
        else
            load_scenario(scenario_pick)
        end
    end

    local function tab(id, label, color)
        local bg = (scenario_tab == id) and color or BTN.GREY
        if color_button(label, bg, 200, 28) then scenario_tab = id end
    end
    tab("primary", "Primary Events", BTN.GREEN)
    imgui.SameLine()
    tab("a", "Secondary Event A", BTN.BLUE)
    imgui.SameLine()
    tab("b", "Secondary Event B", BTN.PURPLE)
        imgui.Separator()
    draw_status_line()

    -- No BeginChild here. Some FlyWithLua builds crash on nested child windows.
    if scenario_tab == "primary" then
        ctext(COL.AMBER, "Primary Events")
        draw_scenario_page(pages.primary, "primary", true, "No Event")
    elseif scenario_tab == "a" then
        ctext(COL.BLUE, "Secondary Event A")
        draw_scenario_page(pages.a, "a", false, "No Secondary Event")
    else
        ctext(COL.PURPLE, "Secondary Event B")
        draw_scenario_page(pages.b, "b", false, "No Secondary Event")
    end
end

function ei_build_gui(wnd, x, y)
    local ok, err = pcall(draw_single)
    if not ok then
        imgui.TextUnformatted("GUI ERROR:")
        imgui.TextUnformatted(tostring(err))
        log("single GUI error: " .. tostring(err))
    end
end

function sg_build_gui(wnd, x, y)
    local ok, err = pcall(draw_scenario)
    if not ok then
        imgui.TextUnformatted("GUI ERROR:")
        imgui.TextUnformatted(tostring(err))
        log("scenario GUI error: " .. tostring(err))
    end
end

    ei_wnd = nil
sg_wnd = nil

function ei_on_close(wnd) ei_wnd = nil end
function sg_on_close(wnd) sg_wnd = nil end

function ei_show_window()
    if ei_wnd then return end
    ei_wnd = float_wnd_create(860, 740, 1, true)
    float_wnd_set_title(ei_wnd, "Single-Event Generator v0.12.11")
    float_wnd_set_imgui_builder(ei_wnd, "ei_build_gui")
    float_wnd_set_onclose(ei_wnd, "ei_on_close")
    float_wnd_set_position(ei_wnd, 80, 60)
end

function ei_hide_window()
    if ei_wnd then float_wnd_destroy(ei_wnd); ei_wnd = nil end
end

function ei_toggle_window()
    if ei_wnd then ei_hide_window() else ei_show_window() end
end

function sg_show_window()
    if sg_wnd then return end
    snapshot_ranges()
    -- Slightly smaller than before so it fits common 1080p panels.
    sg_wnd = float_wnd_create(980, 720, 1, true)
    float_wnd_set_title(sg_wnd, "Scenario Generator v0.12.11")
    float_wnd_set_imgui_builder(sg_wnd, "sg_build_gui")
    float_wnd_set_onclose(sg_wnd, "sg_on_close")
    float_wnd_set_position(sg_wnd, 120, 40)
    log("Scenario Generator window opened")
end

function sg_hide_window()
    if sg_wnd then float_wnd_destroy(sg_wnd); sg_wnd = nil end
end

function sg_toggle_window()
    if sg_wnd then sg_hide_window() else sg_show_window() end
end

add_macro("Single-Event Generator: show window", "ei_show_window()", "ei_hide_window()", "activate")
add_macro("Scenario Generator: show window", "sg_show_window()", "sg_hide_window()", "activate")
create_command("FlyWithLua/EventTester/toggle_window", "Toggle Single-Event Generator",
    "ei_toggle_window()", "", "")
create_command("FlyWithLua/EventTester/toggle_scenario", "Toggle Scenario Generator",
    "sg_toggle_window()", "", "")
