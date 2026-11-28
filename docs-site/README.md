# Hippo Documentation Site

Zero-build static documentation site for [Hippo](https://github.com/adhwaithAS/hippo), built on a strict 8px spacing scale (`8px`, `16px`, `24px`, `32px`, `48px`, `64px`, `80px`) with native light and dark themes matching `hippo-app`.

## Structure

```text
docs-site/
├── index.html              # Landing page, interactive 4-step walkthrough, transport explorer, quick start
├── 404.html                # Custom 404 page
├── robots.txt
├── sitemap.xml
├── assets/
│   ├── fonts/              # Self-hosted variable Instrument Sans + JetBrains Mono woff2
│   ├── config.js           # Optional video player configuration
│   ├── favicon.svg         # Armored Hippo vector emblem
│   ├── hippo-mascot.jpg    # Project mascot
│   ├── og.png              # Open Graph social card image (1200x630)
│   ├── style.css           # Light/dark theme tokens, 8px layout scale, components
│   └── main.js             # Theme toggle, ARIA tabs, copy buttons, video mount, TOC tracking
└── docs/
    ├── cli.html            # CLI reference and ~/.hippo state directory
    ├── security.html       # Cryptographic handshake, AEAD framing, path jail, IDE bridge guard
    ├── protocol.html       # Relay envelopes, ClientMessage/HostMessage RPCs, JobEvents
    └── contributing.html   # Test suites, adding CLI adapters, local packaging, video setup
```

## Running locally

Serve `docs-site/` with any static HTTP server:

```bash
python3 -m http.server 8080 --directory docs-site
```

Then open `http://localhost:8080`.

## Adding a walkthrough video

1. Place your recording in `docs-site/assets/` (for example `demo.mp4` and optionally `demo.webm`, `demo-poster.jpg`, `demo-en.vtt`).
2. Update `docs-site/assets/config.js`:

```js
window.HIPPO_DOCS_CONFIG = {
  videoSrc: "assets/demo.mp4",
  webmSrc: "assets/demo.webm",
  posterSrc: "assets/demo-poster.jpg",
  captionsSrc: "assets/demo-en.vtt",
  videoTitle: "Hippo end-to-end mobile workflow walkthrough",
};
```

When `videoSrc` and `webmSrc` are `null`, the site displays the interactive 4-tab workflow stage with zero missing media requests.
