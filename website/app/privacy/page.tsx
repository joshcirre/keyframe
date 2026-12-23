import type { Metadata } from "next";
import Link from "next/link";

export const metadata: Metadata = {
  title: "Privacy Policy",
  alternates: { canonical: "/privacy" },
  description: "How Keyframe handles data across the Mac, iPhone, iPad, and website.",
};

export default function PrivacyPage() {
  return (
    <main id="main-content" className="legal-page">
      <div className="legal-nav"><Link href="/">← KEYFRAME</Link><span>PRIVACY / REV. 2026.12</span></div>
      <header><span className="section-index">PRIVACY POLICY</span><h1>Your performance stays yours.</h1><p>Effective December 23, 2026</p></header>
      <div className="legal-layout">
        <aside><span>SUMMARY</span><strong>No account.</strong><strong>No ads.</strong><strong>No tracking.</strong><strong>Local-first.</strong></aside>
        <article>
          <section><h2>Information we collect</h2><p>Keyframe does not require an account and does not collect personal information, usage analytics, advertising identifiers, or contact data through the Mac, iPhone, or iPad apps.</p></section>
          <section>
            <h2>Audio and performance data</h2>
            <p>Keyframe processes audio and MIDI on your device. Sessions, presets, plug-in state and recordings are saved locally. Keyframe does not send this content to our servers.</p>
          </section>
          <section>
            <h2>iCloud and Mac setlists</h2>
            <p>If Keyframe has access to iCloud Drive, your Apple Account can store the songs, notes, links and setlists you send using KeyframeKit. The app also shares a device report through iCloud so your Mac can check a set before you play.</p>
            <p>The report includes a device name and identifier, installed Audio Unit plug-ins, the current session’s channels and delivery receipts. Receipts identify received setlists and can include the session name and any setup problems.</p>
            <p>If you scan plug-ins under Sounds, the report can also include plug-in versions, factory and user preset names, parameter names, ranges and values, and audio and MIDI capabilities. Larger catalogs use iCloud Drive.</p>
            <p>If you choose to make previews, Keyframe saves short audio samples to your iCloud Drive. It generates test notes for instruments and effects without recording your microphone or guitar. A Mac with access to this folder can play the samples.</p>
            <p>If you connect KeyframeKit to an assistant, it can request your library, device reports and individual audio previews. The service you choose handles that information under its own privacy policy.</p>
            <p>Apple handles iCloud storage under its privacy policy. To stop using iCloud for this data, turn off iCloud Drive access for Keyframe in your device settings.</p>
          </section>
          <section>
            <h2>Nearby sync and remote control</h2>
            <p>Keyframe uses Bonjour to discover devices on your local network. When you pair a Mac, it can exchange setlists and device reports directly with the app. To stop nearby sync with that Mac, choose Forget under Mac setlists.</p>
            <p>Remote control shares performance state and control changes directly between devices on the local network.</p>
          </section>
          <section><h2>Bluetooth and MIDI</h2><p>Bluetooth permission may be used to connect compatible wireless MIDI hardware. MIDI device names and messages are used only to provide the controls you configure.</p></section>
          <section><h2>Website</h2><p>This website does not use advertising cookies or behavioral analytics. Our hosting provider may process routine request information such as IP address, browser type, and server logs for security and reliable delivery.</p></section>
          <section><h2>Third-party plug-ins and links</h2><p>Audio Unit plug-ins are provided by their respective developers and may have their own privacy practices. Apple and GitHub handle downloads under their own policies. If you connect an assistant to the KeyframeKit MCP server, the assistant can read and change the library. The provider’s policies apply to data you share with it.</p></section>
          <section><h2>Children’s privacy</h2><p>Keyframe does not knowingly collect personal information from children.</p></section>
          <section><h2>Changes and contact</h2><p>We may update this policy as Keyframe evolves. The effective date above will change when revisions are published. Questions can be submitted through the <Link href="/support">Keyframe support page</Link>.</p></section>
        </article>
      </div>
    </main>
  );
}
