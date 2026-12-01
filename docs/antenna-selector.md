# Antenna selector

Optional. With a remote-controlled antenna switch between the antennas and the
receivers, a preset can name the antenna its station is received on, and
choosing the preset switches to it. One use: a station that comes in cleaner
on a cable-TV FM retransmission than off the air gets a preset at the cable
frequency on the cable input, while the off-air stations stay on the outdoor
antenna.

Part of [deck-rx](../README.md). The plugin, Deck RX Solo and the iPad app all
do this, the same way.

## What deck-rx expects

The switch is your own hardware; deck-rx only talks to a small HTTP server
that drives it, on any computer on the network. Two calls:

| Request | Answer |
| --- | --- |
| `GET /state` | `200` and `{"connected": true, "input": 2, …}` — `connected` says whether the switch is plugged into this computer, `input` is the input selected now (1–4) |
| `POST /select` with `{"input": N}` | `200` once input N (1–4) is selected; anything else is a failure |

The port is 8790 unless the address says otherwise. Plain HTTP with no
authentication, so keep it on a network you trust.

The switch may hang off either of two computers, each running the same
server: list both, and deck-rx asks each one's `/state` and switches the one
that answers `"connected": true` (asked first next time).

## Settings

Per device; they do not sync.

| Receiver | Where |
| --- | --- |
| Solo | Options → SERVER → **Antsel host** (the address, applied on Enter) and **Default ANT** (pick from its list) |
| iPad | Options → RECEIVER → **Antsel host** (tap to enter) and **Default ANT** (pick from its list) |
| plugin | `"antselHosts": "host"` and `"antselDefault": N` in `config.json`; read on every preset choice, so no restart |

**Antsel host** is `host` or `host:port`, or a URL; more than one,
comma-separated. Empty (the default) is no switch: nothing below happens, and
the preset editors do not show an antenna.

**Default ANT** is the input a preset without one of its own switches to, 1–4;
off (0 in `config.json`, the default) leaves the switch where it is for such
presets.

Neither is a switch: they say where the switch is and what presets do. To
switch by hand, use the Antenna row below.

## Switching by hand

Solo and the iPad have an **Antenna** row under RF in Options (shown with a
selector configured): it shows the input the switch is on now, and picking
ANT 1–4 there switches at once, whatever is tuned. When the receiver is on a
preset at 30 MHz and up, the pick is also kept as that preset's antenna, so
choosing the preset again comes back to it; picking the **Default ANT**'s own
number sets the preset back to the default. Off a preset it only switches,
and the next preset chosen switches again as that preset says. The plugin has
no such control.

## The antenna of a preset

| Receiver | Where |
| --- | --- |
| Solo | the preset list's **Edit** → **Antenna**: Default, or ANT 1–4; or, tuned to the preset, Options → RF → **Antenna** |
| iPad | long-press a preset → the **Antenna** field: 1–4, empty for the default; or, tuned to the preset, Options → RF → **Antenna** |
| plugin | the Tune dial's settings: pick the **Station**, then its **Antenna** |

It is stored with the preset (`"antenna": N` in the preset store, absent for the
default) and, with a [sync hub](sync.md), reaches the other devices like the
rest of the preset.

Only presets at 30 MHz and up have one. Below that a preset never switches:
the selector is for the VHF antennas, and medium and short wave come in
through an antenna of their own. Changing a preset's frequency to below
30 MHz drops its antenna.

## When it switches

Whenever a preset is chosen: a click or tap in the preset list, a turn of the
Tune dial in preset mode, a preset key, a band button (or the Combo dial's band
push) that lands on a preset, and the external knob's preset step. Tuning by
other means — the VFO, the digits, a click on the trace — never switches.

Also at once, without choosing the preset again: when the antenna of the
preset being listened to is changed (Solo's Edit sheet, the iPad's long-press
dialog, the Tune dial's settings), and, in Solo and on the iPad, when Default
ANT or the address changes in Options while the receiver is on a preset.

The tune never waits for the switch. Choices made in quick succession send
only the last; if the switch is already on that input nothing is sent. What
happened goes to the log under `[antsel]`: the switch, "already there", or "no
selector connected" when no listed host has it. The plugin writes it to its own
log; Solo and the iPad write it to the system log under the subsystem
`deck-rx`, which on the Mac reads as

```sh
log show --last 30m --predicate 'subsystem == "deck-rx"'
```

and for the iPad in Console.app with the iPad selected and `subsystem:deck-rx`
in the search field.

## Testing

`DECK_RX_ANTSEL_HOSTS` in the environment overrides the hosts (empty: none).
The test runners set it empty; a sandboxed plugin instance
(`DECK_RX_CONFIG_PATH`) and an iPad simulator build never reach a switch
unless the variable names one. The tests run against fake servers
(`test/antennaSelector.test.ts`, `native-app/Tests/AntennaSelectorTests.swift`).
