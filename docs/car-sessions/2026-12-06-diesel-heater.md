# 2026-12-06: fuel-fired heater does not start (Mondeo 2016, 2.0 TDCi)

**Status: open.** We changed the settings described below, but the heater still does not seem to work
properly. More work is planned.

## Setup

- forscan-mac, FORScan 2.3.71, Trial Extended licence, ELM327 via `obd-bridge.sh` → COM1.
- First real car session with this stack. Connecting, the module scan, DTC read, live data,
  As-Built read/write and service procedures all worked through the container chain.

## Symptom

The diesel auxiliary heater (AHCM) refuses to start. The car reports that there is no or too
little battery. The battery is new: Tudor TL752, 75 Ah, 730 A (EN).

## What we read

**DTCs**
- AHCM: U0013:00-48 and U0016:00-48 (MS-CAN bus +/- low). Both are history codes and were not
  present at the time of reading. Their freeze frames were taken at 0 °C and at -17 °C.
- Other modules: BCMii B115E (camera bus), APIM C1001/B1215/U0155, TRM U2100, CCMii C1A67.
  None of these looks related to the heater.

**BCMii live data before the changes** (ignition on, 12.0–12.1 V)

| PID | Value |
|---|---|
| LOAD_SHED_OC | **Active** |
| BATT_STATE_DET | **Out of Range** |
| BATTERY_TYPE | Varta 80Ah 700CCA H7 (does not match the fitted battery) |
| BATTERY_AGE | 0 days |
| BAT_ST_CHRG | 90–92 % |
| BAT_CURRENT | -12 A |
| LOW_VOLT_SYS | No Fault Detected |
| SS_IHBT_R_05/06/12 | FALSE |

**Hypothesis:** the BCM's battery monitoring had not learned the new battery ("Out of Range").
Load shedding was therefore active, and load shedding blocks the fuel-fired heater.

## Changes written to the car (BCMii)

1. **Battery Type:** Varta 80Ah 700CCA H7 → **Exide 70Ah 600CCA H6** (35). The list has no Tudor
   entry, and this is the nearest flooded type.
2. **Service procedure "Battery Monitoring System Reset":** completed successfully.
3. **Battery Monitoring System:** LIN → **None**, which turns off the battery monitoring sensor.
   The owner accepted the risk that the battery may run flat, and carries a booster.
   After this write, BCMii no longer reports its battery PIDs (blank values).

The ignition was cycled after each write.

**To undo:** set Battery Monitoring System back to LIN, then run Battery Monitoring System Reset.
Expect a valid BMS state only after the car has slept locked for 8 hours or more.

## Result

The heater still does not seem to work properly. Not yet investigated:

- Read AHCM and BCMii DTCs again after the changes, to see whether BMS = None raised new codes.
- AHCM live data: heater state, fault or lockout counters, and the voltage it sees.
- AHCM As-Built and service procedures: a heater lockout reset, or a low-voltage threshold.
- The MS-CAN low faults on AHCM (wiring or connector, which might matter in the cold).
- Glow plug, fuel dosing pump, and fuel level (many heaters refuse below about 1/4 tank).
- Whether BMS = None is the right end state, or whether LIN with a learnt battery is better.

## Tooling notes from the session

- FORScan's settings only save when it is closed with its own window X. `fsmac stop` does not
  save them.
- The BCMii configuration tab keeps "Executing service procedure…" until it is stopped (the
  stop button). Other service procedures do nothing until then.
- PID selection in live data: Shift-click does not multi-select over VNC. Add PIDs one at a
  time.
