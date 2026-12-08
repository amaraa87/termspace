# The Termspace website

The landing page at https://amaraa87.github.io/termspace/. It is static HTML with no build step, published to GitHub Pages by `.github/workflows/deploy-site.yml` when `site/` changes on `main`. The DMG is a GitHub release asset of this repo. All asset paths are relative, so the site works under `/termspace/` or on a custom domain.

To ship a new version, upload the DMG to a new release and then update the release facts. In `index.html` they live in the `data-version`, `data-size`, `data-sha`, `data-url` and `data-file` attributes on `<body>`, which `assets/js/site.js` copies into every element marked `data-r` / `data-r-href`. The same values also appear as static fallback text in those elements: the eyebrow, the download button (href and the version label), the file name, size and SHA-256 under it, the Install step 1 link, and the footer. `grep -nE 'data-(r|version|size|sha|url|file)|og\.png\?v=' site/index.html` finds all of them, whatever the version.

The version is also in the `?v=` of the `og:image` and `twitter:image` URLs (so link previews fetch the new picture) and drawn into `assets/img/og.png`: change it in `.github/og.html`, then from the repo root

    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --hide-scrollbars --force-device-scale-factor=1 --window-size=1200,630 --virtual-time-budget=4000 --screenshot=site/assets/img/og.png "file://$PWD/.github/og.html"
