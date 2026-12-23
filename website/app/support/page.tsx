import type { Metadata } from "next";
import Link from "next/link";
import { site } from "@/lib/site";

export const metadata: Metadata = {
  title: "Support",
  description: "Install Keyframe for Mac, send setlists to iPad and troubleshoot plug-ins, MIDI and remote control.",
  alternates: { canonical: "/support" },
};

const topics = [
  ["Install on Mac", "Quit Keyframe and back up your shows before upgrading. Unzip Keyframe-Mac.zip and move Keyframe.app to Applications. Version 1.1 supports Apple silicon and Intel Macs running macOS 14 or later."],
  ["Choose a theme", "The eight themes change the controls, meters and faders without changing your mix. On Mac, open Settings → Appearance. On iPad and iPhone, tap the theme name on Start or go to Edit → Settings → Appearance."],
  ["Save a Mac setlist", "Start with a Mac session that contains presets. Open Setlist, choose New and put the presets in order. Add your cues and save the session. A song section and a setlist preset are saved separately."],
  ["Lock the live mix", "Tap the lock in Play on iPad or iPhone to protect faders and mutes while you change presets. If notes hang, tap Panic to release them."],
  ["A show stalls while opening", "Choose “Continue with loaded plugins” to finish opening the show. Check the warning on the FX button. Reopen the session when you’re ready to try the skipped plug-ins again."],
  ["A plug-in is missing", "On Mac, check that the Audio Unit is installed for your account and reopen Keyframe. On iPad, open the instrument’s own app first, then check Edit → Settings → Plugins in Keyframe."],
  ["No MIDI input", "Choose a MIDI source for the instrument and check its channel. New instruments on iPad and iPhone start with input off. If a named device is offline, reconnect it and check the route before you play."],
  ["Audio after reconnecting", "Open Audio settings and check the output. On Mac, choose System default to follow the current audio device. On iPad, check microphone permission before using a live input."],
  ["Remote can’t find the host", "Tap Play on the iPad or iPhone making the sound, then choose Remote control on the other device. Allow Local Network access and connect both devices to the same network."],
] as const;

export default function SupportPage() {
  return (
    <main id="main-content" className="legal-page support-page">
      <div className="legal-nav"><Link href="/">← KEYFRAME</Link><span>SUPPORT / 1.1</span></div>
      <header>
        <span className="section-index">SUPPORT</span>
        <h1>Before you play.</h1>
        <p>Setup and sound check for Mac, iPad and iPhone.</p>
      </header>
      <section className="sync-guide" id="setlists">
        <h2>Send a setlist to iPad</h2>
        <p>The Mac app’s Setlist window orders presets in a local show. For iPad, use the separate <a href={site.setupUrl}>KeyframeKit CLI or MCP server</a>.</p>
        <ol>
          <li>Open <strong>Mac setlists</strong> in Keyframe on the iPad. Use iCloud Drive with the same Apple Account, or choose <strong>Pair a Mac</strong> and enter the four-character code on the Mac. Keep the code visible until pairing finishes.</li>
          <li>Run <code>keyframe get-ipad</code> and <code>keyframe list-plugins</code> on your Mac. Use the reported instruments when you create songs and order the set.</li>
          <li>Run <code>keyframe sync-ipad</code> to send all setlists. Keep the app open for nearby delivery. Run <code>keyframe check-setlist --setlist "Show name"</code> with your setlist name to check delivery.</li>
          <li>In <strong>Mac setlists</strong>, look for the new session. Save any live changes before tapping <strong>Open</strong>. Check each instrument’s sound, MIDI input and levels before performing.</li>
        </ol>
      </section>
      <div className="support-grid">
        {topics.map(([title, copy], index) => (
          <article key={title}><span aria-hidden="true">0{index + 1}</span><h2>{title}</h2><p>{copy}</p></article>
        ))}
      </div>
      <section className="support-contact">
        <div>
          <span className="section-index">STILL STUCK?</span>
          <h2>Report an issue.</h2>
          <p>Include your device, operating system, Keyframe version, hardware and steps to reproduce the problem. GitHub issues are public. Leave out pairing codes and private show details.</p>
        </div>
        <a className="button" href={site.issuesUrl}>Open GitHub issues <span aria-hidden="true">↗</span></a>
      </section>
    </main>
  );
}
