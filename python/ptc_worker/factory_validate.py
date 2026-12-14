"""Offline CLI entry, launched with python3 -I -S from the installed runtime."""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.factory import FactorySDK
from ptc_worker.sdk.factory_library import MachineLibrary
from ptc_worker.sdk.factory_machine import MachineError


def dispatch(request):
    command = request.get("command", "validate")
    workspace, home = request.get("workspace"), request.get("home")
    library = MachineLibrary(workspace, home)
    if command == "list":
        return library.list()
    path = request.get("path")
    if not path:
        raise MachineError(f"factory {command} requires a name or path")
    if command == "validate":
        sdk = FactorySDK(None, None, workspace=workspace, home=home)
        return sdk.validate(path, params=request.get("params"))
    if command == "compile":
        return library.compile(path, bindings=request.get("bindings", []), params=request.get("params"))
    if command == "import":
        return library.import_machine(path)
    if command in ("convert", "export"):
        if not request.get("out"):
            raise MachineError(f"factory {command} requires --out")
        if command == "convert":
            return library.convert(path, request["out"])
        return library.export_machine(path, request["out"])
    raise MachineError(f"unknown offline factory command {command!r}")


if __name__ == "__main__":
    try:
        request = json.load(sys.stdin)
        result = dispatch(request)
        indent = 2 if request.get("command") == "compile" else None
        print(json.dumps(result, ensure_ascii=False, allow_nan=False, indent=indent))
    except (ValueError, OSError) as exc:
        sys.exit(str(exc))
