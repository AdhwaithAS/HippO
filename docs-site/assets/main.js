/* ============================================================================
   Hippo Documentation Site — Interactive Behaviors
   - Light / Dark / System color-scheme synchronization
   - Accessible ARIA tablists with keyboard arrow navigation
   - Mobile navigation drawer with focus and Escape handling
   - Copy-to-clipboard with centralized polite live region
   - Optional drop-in video mount from window.HIPPO_DOCS_CONFIG
   - Progressive scroll reveals and active TOC tracking
   ============================================================================ */

(() => {
  // Mark JS ready for progressive reveal enhancement
  document.documentElement.classList.add("js-ready");

  // ── Live Announcer (Screen reader status announcements) ─────────────────
  const announcer = document.createElement("div");
  announcer.className = "visually-hidden";
  announcer.setAttribute("aria-live", "polite");
  announcer.setAttribute("aria-atomic", "true");
  document.body.appendChild(announcer);

  function announce(msg) {
    announcer.textContent = "";
    requestAnimationFrame(() => {
      announcer.textContent = msg;
    });
  }

  // ── Theme Manager (Follows MWG dark-mode-toggle specification) ──────────
  const metaScheme = document.querySelector('meta[name="color-scheme"]');
  const mqlDark = window.matchMedia("(prefers-color-scheme: dark)");
  const headerThemeBtn = document.querySelector("[data-theme-toggle]");
  const segButtons = Array.from(
    document.querySelectorAll("[data-theme-choice]"),
  );

  function getStoredScheme() {
    try {
      const val = localStorage.getItem("color-scheme");
      return val === "light" || val === "dark" ? val : null;
    } catch {
      return null;
    }
  }

  function setStoredScheme(val) {
    try {
      if (val === "light" || val === "dark") {
        localStorage.setItem("color-scheme", val);
      } else {
        localStorage.removeItem("color-scheme");
      }
    } catch {
      // Storage blocked; in-memory meta update still works
    }
  }

  function resolvedScheme(stored = getStoredScheme()) {
    if (stored === "light" || stored === "dark") return stored;
    return mqlDark.matches ? "dark" : "light";
  }

  function syncThemeUI() {
    const stored = getStoredScheme();
    if (metaScheme) {
      metaScheme.setAttribute("content", stored ?? "light dark");
    }

    const activeChoice = stored ?? "system";
    for (const btn of segButtons) {
      const choice = btn.getAttribute("data-theme-choice");
      btn.setAttribute("aria-pressed", String(choice === activeChoice));
    }

    const systemLabel = document.querySelector("[data-system-scheme-label]");
    if (systemLabel) {
      systemLabel.textContent = mqlDark.matches
        ? "Auto (Dark)"
        : "Auto (Light)";
    }
  }

  if (headerThemeBtn) {
    headerThemeBtn.addEventListener("click", () => {
      const current = resolvedScheme();
      const target = current === "dark" ? "light" : "dark";
      const system = mqlDark.matches ? "dark" : "light";
      // Revert to system when target matches OS preference; otherwise pin target
      if (target === system) {
        setStoredScheme(null);
        announce(`Theme set to system (${system})`);
      } else {
        setStoredScheme(target);
        announce(`Theme set to ${target}`);
      }
      syncThemeUI();
    });
  }

  for (const btn of segButtons) {
    btn.addEventListener("click", () => {
      const choice = btn.getAttribute("data-theme-choice");
      if (choice === "system") {
        setStoredScheme(null);
        announce("Theme set to automatic system preference");
      } else if (choice === "light" || choice === "dark") {
        setStoredScheme(choice);
        announce(`Theme set to ${choice}`);
      }
      syncThemeUI();
    });
  }

  mqlDark.addEventListener("change", syncThemeUI);
  window.addEventListener("storage", (e) => {
    if (e.key === "color-scheme") syncThemeUI();
  });
  syncThemeUI();

  // ── Accessible ARIA Tabs (with ArrowLeft/Right/Home/End) ────────────────
  document.querySelectorAll("[data-tabs]").forEach((container) => {
    const tablist = container.querySelector('[role="tablist"]');
    if (!tablist) return;
    const tabs = Array.from(tablist.querySelectorAll('[role="tab"]'));
    const panels = tabs.map((t) => document.getElementById(t.dataset.panel));

    function activateTab(tab, focusTab = false) {
      tabs.forEach((t, idx) => {
        const selected = t === tab;
        t.setAttribute("aria-selected", String(selected));
        t.setAttribute("tabindex", selected ? "0" : "-1");
        const panel = panels[idx];
        if (panel) {
          panel.hidden = !selected;
          if (selected) panel.setAttribute("tabindex", "0");
          else panel.removeAttribute("tabindex");
        }
      });
      tab.scrollIntoView({ block: "nearest", inline: "nearest" });
      if (focusTab) tab.focus();
    }

    tabs.forEach((tab, idx) => {
      tab.addEventListener("click", () => activateTab(tab, false));
      tab.addEventListener("keydown", (e) => {
        let nextIdx = null;
        if (e.key === "ArrowRight") nextIdx = (idx + 1) % tabs.length;
        else if (e.key === "ArrowLeft")
          nextIdx = (idx - 1 + tabs.length) % tabs.length;
        else if (e.key === "Home") nextIdx = 0;
        else if (e.key === "End") nextIdx = tabs.length - 1;

        if (nextIdx !== null) {
          e.preventDefault();
          activateTab(tabs[nextIdx], true);
        }
      });
    });
  });

  // ── Mobile Navigation Drawer ────────────────────────────────────────────
  const menuToggle = document.querySelector("[data-menu-toggle]");
  const mobileDrawer = document.getElementById("mobile-menu");
  if (menuToggle && mobileDrawer) {
    function setDrawer(open) {
      mobileDrawer.hidden = !open;
      menuToggle.setAttribute("aria-expanded", String(open));
      if (open) {
        const firstLink = mobileDrawer.querySelector("a");
        if (firstLink) firstLink.focus();
      }
    }

    menuToggle.addEventListener("click", () => {
      setDrawer(mobileDrawer.hidden);
    });

    mobileDrawer.querySelectorAll("a").forEach((link) => {
      link.addEventListener("click", () => setDrawer(false));
    });

    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && !mobileDrawer.hidden) {
        setDrawer(false);
        menuToggle.focus();
      }
    });
  }

  // ── Copy-to-Clipboard on Code Blocks ────────────────────────────────────
  const copyIcon =
    '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" aria-hidden="true"><rect x="5" y="5" width="9" height="9" rx="1.5"/><path d="M11 3.5V3a1.5 1.5 0 0 0-1.5-1.5H3A1.5 1.5 0 0 0 1.5 3v6.5A1.5 1.5 0 0 0 3 11h.5"/></svg>';
  const checkIcon =
    '<svg width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.75" aria-hidden="true"><path d="M3 8.5 6.5 12 13 4" stroke-linecap="round" stroke-linejoin="round"/></svg>';

  function attachCopyHandler(btn, getText) {
    btn.addEventListener("click", async () => {
      const raw = getText();
      const cleaned = raw
        .split("\n")
        .map((line) => line.replace(/^\$\s+/, ""))
        .join("\n")
        .trim();
      try {
        await navigator.clipboard.writeText(cleaned);
        btn.innerHTML = `${checkIcon}<span>Copied</span>`;
        btn.classList.add("is-copied");
        btn.setAttribute("aria-label", "Copied to clipboard");
        announce("Code snippet copied to clipboard");
        setTimeout(() => {
          btn.innerHTML = `${copyIcon}<span>Copy</span>`;
          btn.classList.remove("is-copied");
          btn.setAttribute("aria-label", "Copy code snippet");
        }, 1800);
      } catch {
        announce("Clipboard access unavailable");
      }
    });
  }

  document.querySelectorAll(".terminal-card").forEach((card) => {
    const header = card.querySelector(".terminal-header");
    if (!header) return;
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "code-copy-btn";
    btn.setAttribute("aria-label", "Copy active terminal commands");
    btn.innerHTML = `${copyIcon}<span>Copy</span>`;
    header.appendChild(btn);
    attachCopyHandler(btn, () => {
      const activePanel = card.querySelector(
        '[role="tabpanel"]:not([hidden]) code',
      );
      return activePanel ? activePanel.textContent || "" : "";
    });
  });

  document.querySelectorAll("pre").forEach((pre) => {
    pre.setAttribute("tabindex", "0");
    if (pre.closest(".terminal-card")) return;
    const code = pre.querySelector("code");
    if (!code) return;

    const wrap = document.createElement("div");
    wrap.className = "code-wrap";

    const toolbar = document.createElement("div");
    toolbar.className = "code-toolbar";

    const txt = (code.textContent || "").trim();
    const label = document.createElement("span");
    label.className = "code-lang";
    label.textContent = txt.startsWith("{")
      ? "json"
      : txt.startsWith("//") ||
          txt.startsWith('"hippo-') ||
          txt.startsWith("shared =") ||
          txt.startsWith("nonce =")
        ? "protocol"
        : txt.startsWith("window.")
          ? "javascript"
          : "shell";

    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "code-copy-btn";
    btn.setAttribute("aria-label", "Copy code snippet");
    btn.innerHTML = `${copyIcon}<span>Copy</span>`;

    toolbar.appendChild(label);
    toolbar.appendChild(btn);

    pre.parentNode.insertBefore(wrap, pre);
    wrap.appendChild(toolbar);
    wrap.appendChild(pre);

    attachCopyHandler(btn, () => code.textContent || "");
  });

  // ── Optional Drop-in Video Mount (from config.js) ───────────────────────
  const videoSlot = document.getElementById("video-demo-slot");
  const cfg = window.HIPPO_DOCS_CONFIG;
  if (videoSlot && cfg && (cfg.videoSrc || cfg.webmSrc)) {
    videoSlot.classList.add("has-video");
    const figure = document.createElement("figure");
    const video = document.createElement("video");
    video.className = "video-player";
    video.controls = true;
    video.preload = "metadata";
    video.width = 1280;
    video.height = 720;
    video.setAttribute("loading", "lazy");
    if (cfg.posterSrc) video.poster = cfg.posterSrc;
    if (cfg.videoTitle) video.setAttribute("aria-label", cfg.videoTitle);

    if (cfg.webmSrc) {
      const sWebm = document.createElement("source");
      sWebm.src = cfg.webmSrc;
      sWebm.type = "video/webm";
      video.appendChild(sWebm);
    }
    if (cfg.videoSrc) {
      const sMp4 = document.createElement("source");
      sMp4.src = cfg.videoSrc;
      sMp4.type = "video/mp4";
      video.appendChild(sMp4);
    }
    if (cfg.captionsSrc) {
      const track = document.createElement("track");
      track.src = cfg.captionsSrc;
      track.kind = "captions";
      track.srclang = "en";
      track.label = "English";
      video.appendChild(track);
    }

    const caption = document.createElement("figcaption");
    caption.style.marginTop = "16px";
    caption.style.fontSize = "0.875rem";
    caption.style.color = "var(--muted)";
    caption.textContent = cfg.videoTitle || "Hippo walkthrough video";

    figure.appendChild(video);
    figure.appendChild(caption);
    videoSlot.innerHTML = "";
    videoSlot.appendChild(figure);
  }

  // ── Scroll Reveal (Respects reduced motion) ─────────────────────────────
  const revealEls = document.querySelectorAll("[data-reveal]");
  if (revealEls.length) {
    const prefersReduced = window.matchMedia(
      "(prefers-reduced-motion: reduce)",
    ).matches;
    if (prefersReduced || !("IntersectionObserver" in window)) {
      for (const el of revealEls) {
        el.classList.add("is-visible");
      }
    } else {
      const io = new IntersectionObserver(
        (entries) => {
          for (const entry of entries) {
            if (entry.isIntersecting) {
              entry.target.classList.add("is-visible");
              io.unobserve(entry.target);
            }
          }
        },
        { threshold: 0.08 },
      );
      for (const el of revealEls) {
        io.observe(el);
      }
    }
  }

  // ── Active TOC Link Tracking on Doc Pages ───────────────────────────────
  const tocLinks = Array.from(document.querySelectorAll("[data-toc-link]"));
  if (tocLinks.length && "IntersectionObserver" in window) {
    const headings = Array.from(
      document.querySelectorAll(".doc-article h2[id]"),
    );
    const io = new IntersectionObserver(
      (entries) => {
        for (const entry of entries) {
          if (entry.isIntersecting) {
            const href = `#${entry.target.id}`;
            for (const link of tocLinks) {
              link.classList.toggle(
                "is-active",
                link.getAttribute("href") === href,
              );
            }
          }
        }
      },
      { rootMargin: "-15% 0px -70% 0px" },
    );
    for (const heading of headings) {
      io.observe(heading);
    }
  }
})();
