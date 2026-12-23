import Image from "next/image";
import Link from "next/link";
import { Fragment } from "react";
import { site } from "@/lib/site";

export const metadata = { alternates: { canonical: "/" } };

const themes = [
  ["Studio", "#ff8030"],
  ["Tape", "#ee9a44"],
  ["Cobalt", "#51b0ff"],
  ["Terminal", "#91ee81"],
  ["Orchid", "#efa4db"],
  ["Field", "#e8d245"],
  ["Ice", "#4bdcca"],
  ["Mono", "#d9dce0"],
] as const;

function MixerPreview() {
  return (
    <fieldset className="preview">
      <legend className="sr-only">Preview the eight Mac mixer themes</legend>
      <div className="theme-bank">
        {themes.map(([name, accent], index) => {
          const id = name.toLowerCase();
          const src = `/mixer/mixer-${id}.png`;
          return (
            <Fragment key={id}>
              <input className="sr-only theme-radio" type="radio" name="theme" value={id}
                id={id} defaultChecked={index === 0} aria-controls={`preview-${id}`} />
              <label htmlFor={id}>
                <span aria-hidden="true" style={{ backgroundColor: accent }} />
                {name}
              </label>
              <figure id={`preview-${id}`}>
                <Image src={src} alt={`Mac mixer in ${name}, with six instrument channels, individual faders and a master meter`}
                  width={1992} height={1204} preload={index === 0}
                  sizes="(min-width: 1520px) 790px, (min-width: 980px) 54vw, 90vw" />
                <figcaption>
                  <span>Mac mixer <b>/</b> {name}</span>
                  <a href={src} aria-label={`View the ${name} mixer at full size`}>Full size <span aria-hidden="true">↗</span></a>
                </figcaption>
              </figure>
            </Fragment>
          );
        })}
      </div>
    </fieldset>
  );
}

function MobileAvailability() {
  if (site.iosAppStoreUrl) return <a className="button" href={site.iosAppStoreUrl}>Get it on the App Store</a>;
  if (site.iosTestFlightUrl) return <a className="button" href={site.iosTestFlightUrl}>Join the TestFlight beta</a>;
  return <p className="beta-status">The iPad and iPhone beta is closed to new testers.</p>;
}

export default function Home() {
  return (
    <>
      <header className="home-header">
        <Link className="home-brand" href="/" aria-label="Keyframe home">
          <Image src="/keyframe-app-icon.png" alt="" width={44} height={44} preload />
          KEYFRAME
        </Link>
        <nav className="home-nav" aria-label="Primary">
          <a href="#ipad">iPad &amp; iPhone</a>
          <Link href="/support">Support</Link>
          <a href={site.repositoryUrl}>GitHub <span aria-hidden="true">↗</span></a>
        </nav>
        <a className="header-action" href={site.macDownloadUrl} aria-label="Download Keyframe for Mac">
          Download <span aria-hidden="true">↓</span>
        </a>
      </header>

      <main id="main-content" className="home-main">
        <section className="keyframe-frame" aria-labelledby="headline">
          <div className="hero-copy">
            <p className="eyebrow"><i aria-hidden="true" /> Keyframe 1.1 for Mac</p>
            <h1 id="headline">Your live rig,<br />in one frame.</h1>
            <p className="hero-description">
              Layer Audio Units, mix live inputs and save a sound for each song section. Switch between them with your MIDI controller.
            </p>
            <div className="hero-actions">
              <a className="button" href={site.macDownloadUrl}>
                <svg aria-hidden="true" width="18" height="18" viewBox="0 0 20 20" fill="none" stroke="currentColor" strokeWidth="1.8">
                  <path d="M10 2v11m-5-5 5 5 5-5M3 13v4h14v-4" />
                </svg>
                Download for Mac
              </a>
              <a className="text-link" href={site.macReleaseUrl}>What’s new in 1.1 <span aria-hidden="true">↗</span></a>
            </div>
            <p className="availability">macOS 14+ · Apple silicon and Intel<br />Signed and notarized</p>
          </div>
          <MixerPreview />
          <dl className="system-strip">
            <div><dt>01 <span>Mixer</span></dt><dd>Set levels, route MIDI and add effects to each channel.</dd></div>
            <div><dt>02 <span>Songs</span></dt><dd>Save your mix and MIDI settings for the verse, chorus or bridge.</dd></div>
            <div><dt>03 <span>Setlist</span></dt><dd>Order your Mac presets, add cues and see what comes next.</dd></div>
          </dl>
        </section>

        <section className="mobile-feature" id="ipad" aria-labelledby="ipad-heading">
          <div className="stage-image">
            <Image src="/ipad-performance.png" alt="Keyframe on iPad with the chorus selected, twelve section pads and four mixer channels"
              width={2420} height={1668} sizes="(min-width: 1520px) 690px, (min-width: 980px) 45vw, 90vw" />
          </div>
          <div className="stage-copy">
            <p className="eyebrow">iPad &amp; iPhone</p>
            <h2 id="ipad-heading">Take the set on stage.</h2>
            <p>Tap a pad to change sections. Lock the mixer to keep your levels in place, or use your phone as a remote over the local network.</p>
            <h3>Prepare on your Mac</h3>
            <p>Use the separate KeyframeKit command line or MCP server to see the plug-ins on your iPad and build a setlist. Send it over iCloud Drive or pair nearby with a four-character code.</p>
            <a className="text-link" href={site.setupUrl}>Set up KeyframeKit <span aria-hidden="true">↗</span></a>
            <MobileAvailability />
          </div>
        </section>
      </main>
    </>
  );
}
