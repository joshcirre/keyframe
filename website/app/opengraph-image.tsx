import { readFile } from "node:fs/promises";
import path from "node:path";
import { ImageResponse } from "next/og";

export const alt = "Keyframe 1.1 for Mac, with the mixer in the Studio theme";
export const size = { width: 1200, height: 630 };
export const contentType = "image/png";

async function capture(file: string) {
  const buffer = await readFile(path.join(process.cwd(), "public", file));
  return `data:image/png;base64,${buffer.toString("base64")}`;
}

export default async function Image() {
  const [icon, mixer] = await Promise.all([capture("keyframe-app-icon.png"), capture("mixer/mixer-studio.png")]);
  return new ImageResponse(
    <div style={{ width: "100%", height: "100%", display: "flex", flexDirection: "column", justifyContent: "space-between", background: "#faf5eb", color: "#141414", padding: "56px", fontFamily: "sans-serif" }}>
      <div style={{ display: "flex", alignItems: "center", gap: 16, fontSize: 24, letterSpacing: 4 }}>
        <img src={icon} alt="" width={62} height={62} style={{ borderRadius: 14 }} />
        KEYFRAME
      </div>
      <div style={{ display: "flex", flexDirection: "column", fontSize: 80, lineHeight: 1.01, letterSpacing: -5, fontWeight: 700 }}>
        <span>Your live rig,</span>
        <span>in one frame.</span>
      </div>
      <div style={{ display: "flex", alignItems: "center", gap: 12, fontSize: 21, letterSpacing: 2 }}>
        <div style={{ width: 16, height: 16, background: "#ff7300" }} />
        MAC · IPAD · IPHONE
      </div>
      <img src={mixer} alt="" width={660} height={399} style={{ position: "absolute", right: 36, top: 116, borderRadius: 12 }} />
    </div>,
    size,
  );
}
