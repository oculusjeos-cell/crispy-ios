"""Prints UI test screenshots as small base64 JPEGs between markers, named from the xcresult manifest."""
import base64, json, os, subprocess, sys

folder = sys.argv[1]
names = {}
try:
    for test in json.load(open(os.path.join(folder, "manifest.json"))):
        for a in test.get("attachments", []):
            names[a.get("exportedFileName")] = a.get("suggestedHumanReadableName", "")
except Exception as e:
    print("no manifest", e)
for file in sorted(os.listdir(folder)):
    if not file.endswith(".png"):
        continue
    src = os.path.join(folder, file)
    out = src + ".jpg"
    subprocess.run(["sips", "-Z", "640", "-s", "format", "jpeg", "-s", "formatOptions", "45", src, "--out", out],
                   capture_output=True)
    if not os.path.exists(out):
        continue
    data = base64.b64encode(open(out, "rb").read()).decode()
    print("SHOT-BEGIN " + (names.get(file) or file).split("_0_")[0])
    for i in range(0, len(data), 3000):
        print(data[i:i + 3000])
    print("SHOT-END")
