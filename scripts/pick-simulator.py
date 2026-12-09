import json
import sys

data = json.load(sys.stdin)["devices"]
for runtime in sorted((key for key in data if ".iOS-" in key), reverse=True):
    for name in ("iPhone 17 Pro", "iPhone 16 Pro", "iPhone 17", "iPhone 16"):
        for device in data[runtime]:
            if device["name"] == name and device.get("isAvailable"):
                print(device["udid"])
                raise SystemExit(0)
raise SystemExit("No compatible iPhone simulator is available")
