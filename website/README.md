# Website

GitHub Pages serves this site at `https://tecolot.com/`. It is published by
`.github/workflows/pages.yml`, not from a branch: the repository is configured
with a `workflow` build type, so a `CNAME` file is neither used nor needed. The
custom domain lives in the repository Pages settings.

`public/` holds the complete static site and is uploaded without a build step:

- `index.html` — Overview, throughput benchmark (`vtebench`), theme preview, and install links. Legacy `#features`, `#themes`, `#docs`, and `#download` URLs redirect automatically to their corresponding directories.
- `features/index.html` — Feature overview and full `vtebench` table.
- `themes/index.html` — Interactive browser for all 141 bundled themes loaded from `assets/themes.json`.
- `docs/index.html` — Getting started, persistent/remote sessions, default keyboard shortcuts, build instructions, and crash reports.
- `download/index.html` — Stable and Preview channels plus recent releases loaded from `appcast.xml`.
- `style.css` and `site.js` — Shared light/dark styles (system fonts, zero external CDN dependencies) and lightweight client-side scripts.

Serve `website/public` through HTTP for local development (needed for `fetch()` on `appcast.xml` and `assets/themes.json`):

```sh
python3 -m http.server 8000 --directory website/public
```

## Updating bundled theme data

`public/assets/themes.json` is generated from `Tecolot/Profiles/Resources/Themes/*.json`.
If bundled themes are added, removed, or edited, regenerate the website index:

```sh
python3 scripts/export-site-themes.py
```

## Adding app screenshots

`public/index.html` includes a commented-out screenshot section right below the hero.
Save captures to `public/assets/screenshot-light.png` and
`public/assets/screenshot-dark.png`, then uncomment the `<section class="screenshot-section">` block. Light and dark images switch automatically with both the macOS appearance and the site's appearance toggle.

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
