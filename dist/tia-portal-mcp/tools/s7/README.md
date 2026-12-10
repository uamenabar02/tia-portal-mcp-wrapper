# Live S7 debugger (vendored python-snap7)

`s7_debug.py` reads and writes PLC variables over S7comm/TCP 102. No TIA GUI, no
PLCSIM API, no global Python install. `s7_config.json` is the only place holding the
PLC IP, rack/slot, DB numbers and variable offsets; edit it when the device IP or the
project changes. Both CLI `--ip` and the `S7_PLC_IP` environment variable override it.

```
python s7_debug.py config
python s7_debug.py setip <ip>
python s7_debug.py diag
python s7_debug.py read
python s7_debug.py watch --interval 1 --count 10
python s7_debug.py write RawSetpoint 800
python s7_debug.py pulse Ack 0.5
python s7_debug.py reset
python s7_debug.py dump --group input
```

The project must allow PUT/GET access, the DBs must have standard (non-optimized)
layout, and classic PG communication must be enabled; see `RECOVERY_NOTES.md` in the
repository root for the full reasoning and the security trade-off.
