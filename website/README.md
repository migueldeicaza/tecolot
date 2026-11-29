# Website

GitHub Pages serves this site at `https://tecolot.com/`. It is published by
`.github/workflows/pages.yml`, not from a branch: the repository is configured
with a `workflow` build type, so a `CNAME` file is neither used nor needed. The
custom domain lives in the repository Pages settings.

`public/` holds the complete site and is uploaded without a build step.
`index.html` is an interactive Design Canvas document. It uses `support.js` for
the client-side component runtime and `assets/owl.png` for the site artwork.
The runtime loads pinned React and Babel releases from unpkg. The site also
loads Archivo and JetBrains Mono from Google Fonts.

Serve this directory through HTTP for local development. Do not open
`index.html` through a `file:` URL:

```sh
python3 -m http.server 8000 --directory website/public
```

The site reads the current public versions from `appcast.xml` (Stable) and
`appcast-preview.xml` (Preview). If a feed is not available, the interface falls
back to `LATEST` / `PRERELEASE` and still links to GitHub Releases.

## public/appcast.xml and public/appcast-preview.xml

The Sparkle update feeds. **Both URLs are load-bearing.** Every installed copy
of Stable Tecolot reads `https://tecolot.com/appcast.xml`, and every installed
copy of Tecolot Preview reads `https://tecolot.com/appcast-preview.xml`, baked
into `SUFeedURL` from `TECOLOT_FEED_URL`. There is no way to tell an installed
copy about a different address. Never move or rename either file.

`.github/workflows/release.yml` adds an entry to the matching feed through
`scripts/update-appcast.py` on each release, then asks this workflow to publish
it. Do not edit either feed by hand.

Because the feeds ship with the site, a website build that fails also stops
update delivery. `pages.yml` runs `scripts/check-feed.py` to check that both
feeds are present, well formed, and match the Xcode build configurations before
it deploys, so a broken deploy leaves the previous feeds in place.
