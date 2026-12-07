"""Offline CLI entry, launched with python3 -I -S from the installed runtime."""

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ptc_worker.sdk.factory import FactorySDK
from ptc_worker.sdk.factory_machine import MachineError


if __name__ == "__main__":
    try:
        request = json.load(sys.stdin)
        plan = FactorySDK(None, None).validate(request["path"], params=request.get("params"))
        print(json.dumps(plan, ensure_ascii=False))
    except (MachineError, OSError) as exc:
        sys.exit(str(exc))
