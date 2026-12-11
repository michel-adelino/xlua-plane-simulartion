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
--  Engine fire warning: FlyWithLua sets eventtester/eng1_fire_warn to 1.
--  This writes the writable engine-fire warning every frame so X-Plane cannot
--  clear it. It does not start the engine fire failure, so the engine runs.
--  0 = no effect.
-- ============================================================

EVT_capt_asi_offset = create_dataref("eventtester/capt_asi_offset", "number", function() end)
EVT_fwd_cargo_ajar  = create_dataref("eventtester/fwd_cargo_ajar", "number", function() end)
EVT_eng1_fire_warn  = create_dataref("eventtester/eng1_fire_warn", "number", function() end)

simDR_capt_asi     = find_dataref("sim/cockpit2/gauges/indicators/airspeed_kts_pilot")
simDR_fo_asi       = find_dataref("sim/cockpit2/gauges/indicators/airspeed_kts_copilot")
simDR_override_ias = find_dataref("sim/operation/override/override_ias")
door_fwd_cargo     = find_dataref("737u/doors/Fwd_Cargo")
simDR_eng_fires    = find_dataref("sim/cockpit/warnings/annunciators/engine_fires")

function flight_start()
    EVT_capt_asi_offset = 0
    EVT_fwd_cargo_ajar = 0
    EVT_eng1_fire_warn = 0
end

function after_physics()
    if EVT_capt_asi_offset ~= 0 and simDR_override_ias == 1 then
        simDR_capt_asi = simDR_fo_asi + EVT_capt_asi_offset
    end
    if EVT_fwd_cargo_ajar > 0 and door_fwd_cargo < EVT_fwd_cargo_ajar then
        door_fwd_cargo = EVT_fwd_cargo_ajar
    end
    if EVT_eng1_fire_warn > 0 then
        simDR_eng_fires[0] = 1
    end
end
