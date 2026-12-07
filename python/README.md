# python

## Overview
Python 3.12 execution subsystem for `pylon`, grouping the persistent PTC-first async REPL worker runtime, snapshot state persistence, offline Prime machine validator, and host-bridged Python SDKs.

## Subdirectories & Boundaries
- `ptc_worker`: [./ptc_worker/README.md](./ptc_worker/README.md) — Persistent Python 3.12 PTC-first async REPL worker (`rpc.py`, `runtime.py`, `state.py`, `factory_validate.py`) and its preloaded host-bridged SDK suite (`./ptc_worker/sdk/README.md`).
