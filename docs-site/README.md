# HippO Documentation Site

Zero-build static documentation site for [HippO](https://github.com/adhwaithAS/hippo), built on an 8px spacing scale with native Light and Dark themes matching `hippo-app`.

## Structure

```text
docs-site/
├── index.html              # Landing page, mobile app Light/Dark showcase, architecture, setup
├── 404.html                # Custom 404 page
├── robots.txt
├── sitemap.xml
├── assets/
│   ├── fonts/              # Self-hosted Instrument Sans + JetBrains Mono woff2
│   ├── hippo-logo.png      # HippO logo
│   ├── og.png              # Open Graph social card image (1200x630)
│   ├── style.css           # Light/dark theme tokens, 8px layout scale, components
│   └── main.js             # Theme toggle, ARIA tabs, copy buttons, TOC tracking
└── docs/
    ├── cli.html            # CLI reference and ~/.hippo state directory
    ├── security.html       # Cryptographic handshake, AEAD framing, path jail
    ├── protocol.html       # Relay envelopes, ClientMessage/HostMessage RPCs, JobEvents
    └── contributing.html   # Test suites, pre-commit hooks, CLI adapters, packaging
```

## Running locally

Serve `docs-site/` with any static HTTP server:

```sh
python3 -m http.server 8080 --directory docs-site
```

Then open `http://localhost:8080`.
