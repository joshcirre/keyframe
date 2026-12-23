const repositoryUrl = "https://github.com/joshcirre/keyframe";
const releaseUrl = `${repositoryUrl}/releases`;

export const site = {
  name: "Keyframe",
  title: "Keyframe — Live mixer and setlists for Mac, iPad and iPhone",
  description:
    "Play Audio Units, mix live inputs and recall song sections on Mac. Prepare a set with KeyframeKit and play it on iPad or iPhone.",
  url: process.env.NEXT_PUBLIC_SITE_URL || "https://keyframeapp.com",
  macDownloadUrl:
    process.env.NEXT_PUBLIC_MAC_DOWNLOAD_URL || `${releaseUrl}/latest/download/Keyframe-Mac.zip`,
  macReleaseUrl: `${releaseUrl}/tag/v1.1.0`,
  iosTestFlightUrl: process.env.NEXT_PUBLIC_IOS_TESTFLIGHT_URL,
  iosAppStoreUrl: process.env.NEXT_PUBLIC_IOS_APP_STORE_URL,
  repositoryUrl,
  setupUrl: `${repositoryUrl}#prepare-an-ipad-setlist-on-a-mac`,
  issuesUrl: `${repositoryUrl}/issues`,
} as const;
