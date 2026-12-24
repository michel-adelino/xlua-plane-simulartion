-- ============================================================
--  Event Tester - Zibo xlua add-on (Captain ASI offset, cargo door ajar)
--  Install: copy the folder "B738.a_0_event_tester" into
--    <X-Plane>/Aircraft/B737-800X/plugins/xlua/scripts/
--
--  zibomod.xpl owns override_ias and writes both indicated airspeeds every
--  frame; Zibo's B738.glaresheild after_physics() then builds the PFD speed
--  digits from them. FlyWithLua cannot run between those two steps, but xlua
--  can: this module sorts before B738.glaresheild, so its after_physics()
--  runs first and the PFD is built from the offset Captain airspeed.
--
--  FlyWithLua's Event Tester ramps eventtester/capt_asi_offset (knots).
--  0 = no effect (Zibo values untouched).
--
--  Cargo door ajar: Zibo creates the 737u/doors/* ratios read-only to other
--  plugins and locks every door while an engine runs, so FlyWithLua cannot
--  open one. xlua scripts can write them. This module sorts before
--  B738.tablet, whose door animation only trims SIM_PERIOD / 7 per frame and
--  snaps to closed below 0.01, so a small ratio written here holds.
--  FlyWithLua sets eventtester/fwd_cargo_ajar to the ratio. 0 = no effect.
--
--  Engine 1 fire warning without a fire: Zibo lights the warning while
--  sim/operation/failures/rel_engfir0 is 6, and X-Plane burns the engine from
--  the same value. event_inducer.lua raises it to 6 right after each engine
--  step, just before zibomod.xpl reads it. This script puts it back to 0 after
--  zibomod.xpl, so neither the engine nor the outside view ever has a fire.
--  FlyWithLua sets eventtester/eng1_fire_pass every frame:
--    1 = lower it right after zibomod.xpl, 2 = leave it up until just before the
--    next engine step (event_inducer.lua lowers it). 0 = no effect.
-- ============================================================

EVT_capt_asi_offset = create_dataref("eventtester/capt_asi_offset", "number", function() end)
EVT_fwd_cargo_ajar  = create_dataref("eventtester/fwd_cargo_ajar", "number", function() end)
EVT_eng1_fire_pass  = create_dataref("eventtester/eng1_fire_pass", "number", function() end)

simDR_capt_asi     = find_dataref("sim/cockpit2/gauges/indicators/airspeed_kts_pilot")
simDR_fo_asi       = find_dataref("sim/cockpit2/gauges/indicators/airspeed_kts_copilot")
simDR_override_ias = find_dataref("sim/operation/override/override_ias")
door_fwd_cargo     = find_dataref("737u/doors/Fwd_Cargo")
simDR_eng1_fire    = find_dataref("sim/operation/failures/rel_engfir0")

fire_event = false    -- true while FlyWithLua is running the fire event
bell_wrapped = false

function lower_fire()
    if simDR_eng1_fire == 6 then simDR_eng1_fire = 0 end
end

-- Zibo's bell cutout may check the fire value when the button is pressed, and
-- it is normally 0 then. It is lowered again before the next engine step.
function before_bell_cutout(phase, duration)
    if phase == 0 and EVT_eng1_fire_pass > 0 then simDR_eng1_fire = 6 end
end

function after_bell_cutout(phase, duration) end

function wrap_bell_cutout()
    if bell_wrapped then return end
    bell_wrapped = true
    for i = 1, 2 do
        local name = "laminar/B738/push_button/fire_bell_light" .. i
        if find_command(name).cmd ~= nil then
            wrap_command(name, before_bell_cutout, after_bell_cutout)
        end
    end
end

function flight_start()
    EVT_capt_asi_offset = 0
    EVT_fwd_cargo_ajar = 0
    EVT_eng1_fire_pass = 0
    fire_event = false
    wrap_bell_cutout()
end

function before_physics()
    local pass = EVT_eng1_fire_pass
    if pass == 1 or (pass == 0 and fire_event) then lower_fire() end
    fire_event = pass > 0
    EVT_eng1_fire_pass = 0  -- FlyWithLua sets it again later in this frame
end

function after_physics()
    if EVT_eng1_fire_pass == 1 then lower_fire() end
    if EVT_capt_asi_offset ~= 0 and simDR_override_ias == 1 then
        simDR_capt_asi = simDR_fo_asi + EVT_capt_asi_offset
    end
    if EVT_fwd_cargo_ajar > 0 and door_fwd_cargo < EVT_fwd_cargo_ajar then
        door_fwd_cargo = EVT_fwd_cargo_ajar
    end
end
