/**
 * Optional media configuration for the Hippo documentation site.
 *
 * To embed a recorded walkthrough video on the landing page:
 * 1. Place your video file(s) in `docs-site/assets/` (for example `demo.mp4` and/or `demo.webm`).
 * 2. Optional: add a poster image (`demo-poster.jpg`) and WebVTT captions (`demo-en.vtt`).
 * 3. Set `videoSrc` below (and optionally `webmSrc`, `posterSrc`, `captionsSrc`).
 *
 * When `videoSrc` is null, the site renders the interactive 4-step walkthrough stage
 * without issuing any missing media requests.
 */
window.HIPPO_DOCS_CONFIG = {
  videoSrc: null,
  webmSrc: null,
  posterSrc: null,
  captionsSrc: null,
  videoTitle: "Hippo end-to-end mobile workflow walkthrough",
  videoDuration: null,
};
