"""Compare Studio's native rehearsal deck with a paired iPad sound check."""
from argparse import ArgumentParser
from array import array
import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import wave


# Independent reconstruction of the line check in StageComparison.swift.
GAINS = {"halo": 0.64, "strings": 0.48, "pulse": 0.32, "bass": 0.59, "steel": 0.43, "felt": 0.6}
FRAMES = 110_250
MASTER = 0.68
RAMP_FRAMES = 96


def captures(bundle, target, names):
    with TemporaryDirectory() as directory:
        root = Path(directory) / "audio"
        subprocess.run(["xcrun", "xcresulttool", "export", "attachments", "--test-id", "StageComparison",
                        "--path", str(bundle), "--output-path", str(root)], check=True, stdout=subprocess.DEVNULL)
        tracks = {}
        for test in json.loads((root / "manifest.json").read_text()):
            if f"/{target}/StageComparison/" not in test["testIdentifierURL"]:
                continue
            for item in test["attachments"]:
                title = item["suggestedHumanReadableName"].split("_", 1)[0]
                if not title.startswith("render-"):
                    continue
                key = title[7:]
                if key not in names or key in tracks:
                    raise ValueError(f"Unexpected or repeated {target} recording {key}")
                data = (root / Path(item["exportedFileName"]).name).read_bytes()
                if len(data) != FRAMES * 4:
                    raise ValueError(f"{target} {key} has {len(data)} bytes, expected {FRAMES * 4}")
                samples = array("h", data)
                if not 32 < max(map(abs, samples)) < 32767:
                    raise ValueError(f"{target} {key} is silent or clipped")
                tracks[key] = samples
        if names - tracks.keys():
            raise ValueError(f"{bundle} is missing {target} audio for {sorted(names - tracks.keys())}")
        return tracks


def compare(mac, ipad):
    mix = [0.0] * (FRAMES * 2)
    for name, gain in GAINS.items():
        if mac[name] != ipad[name]:
            errors = [abs(x - y) for x, y in zip(mac[name], ipad[name])]
            raise ValueError(f"{name} differs at frame {next(i for i, d in enumerate(errors) if d) // 2}. "
                             f"Largest sample difference {max(errors)}")
        print(f"{name} matched over {FRAMES:,} stereo frames")
        for i, sample in enumerate(ipad[name]):
            mix[i] += sample * gain * MASTER
    for i in range(2 * RAMP_FRAMES):
        mix[i] *= (i // 2 + 1) / RAMP_FRAMES
    error = max(abs(x - y) for x, y in zip(mix, mac["mix"]))
    if error >= 1:
        raise ValueError(f"Mac mix differs from the summed iPad layers by {error:.4f} sample steps")
    print(f"Mac mix matched the summed iPad layers within {error:.4f} of one 16-bit step")


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("mac", type=Path, help="Mac .xcresult containing StageComparison")
    parser.add_argument("ipad", type=Path, help="iPad .xcresult containing StageComparison")
    parser.add_argument("--wav", type=Path, help="New directory for listening copies")
    args = parser.parse_args()
    mac = captures(args.mac, "KeyframeMacTests", set(GAINS) | {"mix"})
    ipad = captures(args.ipad, "KeyframeTests", set(GAINS))
    if args.wav:
        args.wav.mkdir()
        for platform, tracks in (("Mac", mac), ("iPad", ipad)):
            for name, samples in tracks.items():
                with wave.open(str(args.wav / f"{platform}-{name}.wav"), "wb") as stream:
                    stream.setparams((2, 2, 44100, FRAMES, "NONE", ""))
                    stream.writeframes(samples.tobytes())
    compare(mac, ipad)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from error
