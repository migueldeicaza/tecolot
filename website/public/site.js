(() => {
  const SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle";
  const STORAGE_KEY = "tecolot-site-theme";

  function rootPrefix() {
    const raw = document.documentElement.getAttribute("data-root") || "./";
    return raw.endsWith("/") ? raw : raw + "/";
  }

  /* ---- Light / dark toggle ---- */

  function effectiveTheme() {
    const saved = localStorage.getItem(STORAGE_KEY);
    if (saved === "light" || saved === "dark") return saved;
    return window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
  }

  function applyTheme(mode) {
    if (mode === "light" || mode === "dark") {
      document.documentElement.setAttribute("data-theme", mode);
    } else {
      document.documentElement.removeAttribute("data-theme");
    }
    updateThemeButton();
  }

  function updateThemeButton() {
    const btn = document.getElementById("theme-toggle");
    if (!btn) return;
    const current = effectiveTheme();
    const next = current === "dark" ? "light" : "dark";
    btn.setAttribute("aria-label", `Switch to ${next} appearance`);
    btn.setAttribute("title", `Switch to ${next} appearance`);
    const label = btn.querySelector(".theme-toggle-label");
    if (label) label.textContent = current === "dark" ? "Light" : "Dark";
    const sun = btn.querySelector(".icon-sun");
    const moon = btn.querySelector(".icon-moon");
    if (sun && moon) {
      sun.style.display = current === "dark" ? "block" : "none";
      moon.style.display = current === "dark" ? "none" : "block";
    }
  }

  function initThemeToggle() {
    const saved = localStorage.getItem(STORAGE_KEY);
    if (saved === "light" || saved === "dark") {
      document.documentElement.setAttribute("data-theme", saved);
    }
    updateThemeButton();

    const btn = document.getElementById("theme-toggle");
    if (btn) {
      btn.addEventListener("click", () => {
        const next = effectiveTheme() === "dark" ? "light" : "dark";
        localStorage.setItem(STORAGE_KEY, next);
        applyTheme(next);
      });
    }

    const media = window.matchMedia("(prefers-color-scheme: dark)");
    media.addEventListener("change", () => {
      if (!localStorage.getItem(STORAGE_KEY)) {
        updateThemeButton();
      }
    });
  }

  /* ---- Sparkle appcast feeds ---- */

  function parseAppcast(xmlText) {
    const doc = new DOMParser().parseFromString(xmlText, "application/xml");
    const items = Array.from(doc.getElementsByTagName("item"));
    return items.map((item) => {
      const versionNode = item.getElementsByTagNameNS(SPARKLE_NS, "shortVersionString")[0];
      const minOsNode = item.getElementsByTagNameNS(SPARKLE_NS, "minimumSystemVersion")[0];
      const notesNode = item.getElementsByTagNameNS(SPARKLE_NS, "releaseNotesLink")[0];
      const pubDateNode = item.getElementsByTagName("pubDate")[0];
      const enclosure = item.getElementsByTagName("enclosure")[0];

      return {
        version: versionNode ? versionNode.textContent.trim() : "",
        minSystemVersion: minOsNode ? minOsNode.textContent.trim() : "",
        releaseNotesURL: notesNode ? notesNode.textContent.trim() : "",
        pubDate: pubDateNode ? pubDateNode.textContent.trim() : "",
        downloadURL: enclosure ? enclosure.getAttribute("url") || "" : "",
      };
    }).filter((entry) => entry.version);
  }

  function formatDate(raw) {
    if (!raw) return "";
    const parsed = new Date(raw);
    if (Number.isNaN(parsed.getTime())) return "";
    return parsed.toLocaleDateString("en-US", {
      year: "numeric",
      month: "short",
      day: "numeric",
    });
  }

  function loadFeeds() {
    const base = rootPrefix();

    fetch(base + "appcast.xml", { cache: "no-cache" })
      .then((res) => (res.ok ? res.text() : Promise.reject(new Error("stable feed unavailable"))))
      .then((xml) => {
        const entries = parseAppcast(xml);
        if (entries.length === 0) return;
        const latest = entries[0];

        document.querySelectorAll("[data-stable-version]").forEach((el) => {
          const prefix = el.getAttribute("data-version-prefix") || "v";
          el.textContent = prefix + latest.version;
        });

        const dateStr = formatDate(latest.pubDate);
        if (dateStr) {
          document.querySelectorAll("[data-stable-date]").forEach((el) => {
            el.textContent = dateStr;
          });
        }

        if (latest.releaseNotesURL) {
          document.querySelectorAll("[data-stable-notes]").forEach((el) => {
            el.setAttribute("href", latest.releaseNotesURL);
          });
        }

        const historyBody = document.getElementById("release-history-body");
        if (historyBody) {
          historyBody.textContent = "";
          entries.slice(0, 10).forEach((entry) => {
            const tr = document.createElement("tr");

            const tdVer = document.createElement("td");
            const code = document.createElement("code");
            code.textContent = "v" + entry.version;
            tdVer.appendChild(code);

            const tdDate = document.createElement("td");
            tdDate.textContent = formatDate(entry.pubDate) || "—";

            const tdMin = document.createElement("td");
            tdMin.textContent = entry.minSystemVersion
              ? "macOS " + entry.minSystemVersion.replace(/\.0$/, "") + "+"
              : "macOS 15.5+";

            const tdLink = document.createElement("td");
            tdLink.className = "num";
            const a = document.createElement("a");
            a.href = entry.releaseNotesURL || "https://github.com/migueldeicaza/tecolot/releases";
            a.textContent = "Release notes";
            tdLink.appendChild(a);

            tr.append(tdVer, tdDate, tdMin, tdLink);
            historyBody.appendChild(tr);
          });
        }
      })
      .catch(() => {});

    fetch(base + "appcast-preview.xml", { cache: "no-cache" })
      .then((res) => (res.ok ? res.text() : Promise.reject(new Error("preview feed unavailable"))))
      .then((xml) => {
        const entries = parseAppcast(xml);
        if (entries.length === 0) return;
        const latest = entries[0];

        document.querySelectorAll("[data-preview-version]").forEach((el) => {
          el.textContent = "v" + latest.version;
        });

        const dateStr = formatDate(latest.pubDate);
        if (dateStr) {
          document.querySelectorAll("[data-preview-date]").forEach((el) => {
            el.textContent = dateStr;
          });
        }

        if (latest.releaseNotesURL) {
          document.querySelectorAll("[data-preview-link]").forEach((el) => {
            el.setAttribute("href", latest.releaseNotesURL);
          });
        }
      })
      .catch(() => {});
  }

  /* ---- Theme preview cards (Home) & full 141-theme browser (Themes page) ---- */

  function createMiniCard(theme, interactive) {
    const el = document.createElement(interactive ? "button" : "a");
    if (interactive) {
      el.type = "button";
    } else {
      el.href = rootPrefix() + "themes/?theme=" + encodeURIComponent(theme.id);
    }
    el.className = "theme-card";
    el.dataset.themeId = theme.id;

    const preview = document.createElement("div");
    preview.className = "theme-preview-mini";
    preview.style.background = theme.bg;
    preview.style.color = theme.fg;

    const ansi = theme.ansi || [];
    const cGreen = ansi[2] || theme.fg;
    const cYellow = ansi[3] || theme.fg;
    const cBlue = ansi[4] || theme.fg;
    const cCyan = ansi[6] || theme.fg;

    const line1 = document.createElement("div");
    line1.innerHTML = `<span style="color:${cBlue}">~/src/tecolot</span> <span style="color:${cGreen}">main</span>`;

    const line2 = document.createElement("div");
    line2.innerHTML = `<span style="color:${cCyan}">$</span> git status -sb`;

    const line3 = document.createElement("div");
    line3.innerHTML = `<span style="color:${cYellow}">M</span> TerminalSessionView.swift`;

    preview.append(line1, line2, line3);

    const bar = document.createElement("div");
    bar.className = "theme-swatches-mini";
    for (let i = 1; i <= 6; i += 1) {
      const seg = document.createElement("span");
      seg.style.background = ansi[i] || theme.fg;
      bar.appendChild(seg);
    }

    const foot = document.createElement("div");
    foot.className = "theme-card-foot";

    const name = document.createElement("span");
    name.className = "theme-card-name";
    name.textContent = theme.name;

    const meta = document.createElement("span");
    meta.className = "theme-card-meta";
    meta.textContent = `${theme.kind} · ${theme.contrast}:1`;

    foot.append(name, meta);
    el.append(preview, bar, foot);
    return el;
  }

  function renderInspector(container, theme) {
    const ansi = theme.ansi || [];
    const cRed = ansi[1] || theme.fg;
    const cGreen = ansi[2] || theme.fg;
    const cYellow = ansi[3] || theme.fg;
    const cBlue = ansi[4] || theme.fg;
    const cMagenta = ansi[5] || theme.fg;
    const cCyan = ansi[6] || theme.fg;
    const cBrightBlack = ansi[8] || theme.fg;

    container.textContent = "";

    const term = document.createElement("div");
    term.className = "inspector-terminal";
    term.style.background = theme.bg;
    term.style.color = theme.fg;

    const rows = [
      `<span style="color:${cBlue}">~/src/tecolot</span> <span style="color:${cMagenta}">(main)</span> <span style="color:${cCyan}">$</span> swift test --filter PaneFocus`,
      `<span style="color:${cBrightBlack}">Building for debugging...</span>`,
      `<span style="color:${cGreen}">✓</span> Test Suite 'PaneFocusAnimationTests' passed`,
      `<span style="color:${cCyan}">$</span> git diff --stat`,
      ` Tecolot/TerminalPaneCardView.swift | <span style="color:${cGreen}">18 +++</span><span style="color:${cRed}">--</span>`,
      ` <span style="color:${cYellow}">1 file changed, 16 insertions(+), 2 deletions(-)</span>`,
      `<span style="color:${cCyan}">$</span> <span style="background:${theme.selection || cBlue};color:${theme.fg};padding:0 2px">echo $TERM</span><span style="display:inline-block;width:7px;height:13px;vertical-align:-2px;margin-left:3px;background:${theme.cursor || theme.fg}"></span>`,
    ];
    rows.forEach((html) => {
      const div = document.createElement("div");
      div.style.whiteSpace = "pre";
      div.innerHTML = html;
      term.appendChild(div);
    });

    const body = document.createElement("div");
    body.className = "inspector-body";

    const title = document.createElement("h2");
    title.className = "inspector-title";
    title.textContent = theme.name;

    const stats = document.createElement("div");
    stats.className = "inspector-stats";
    stats.innerHTML = `<span>${theme.kind}</span><span>Contrast ${theme.contrast}:1</span><span>16 ANSI colors</span>`;

    const core = document.createElement("div");
    core.className = "core-colors";
    [
      ["Background", theme.bg],
      ["Foreground", theme.fg],
      ["Cursor", theme.cursor || theme.fg],
      ["Selection", theme.selection || "—"],
    ].forEach(([label, hex]) => {
      const item = document.createElement("div");
      item.className = "core-color-item";
      const dot = document.createElement("span");
      dot.className = "core-color-dot";
      dot.style.background = hex === "—" ? "transparent" : hex;
      const text = document.createElement("span");
      text.textContent = `${label} ${hex}`;
      item.append(dot, text);
      core.appendChild(item);
    });

    const swatches = document.createElement("div");
    swatches.className = "swatch-grid";
    swatches.setAttribute("aria-label", "16 ANSI colors");
    ansi.forEach((hex, idx) => {
      const sw = document.createElement("span");
      sw.className = "swatch";
      sw.style.background = hex;
      sw.title = `ANSI ${idx}: ${hex}`;
      swatches.appendChild(sw);
    });

    body.append(title, stats, core, swatches);
    container.append(term, body);
  }

  function initHomeThemes() {
    const strip = document.getElementById("home-theme-strip");
    if (!strip) return;
    const featuredIds = [
      "night-owl",
      "catppuccin-mocha",
      "gruvbox-dark",
      "apple-system-colors-light",
    ];
    fetch(rootPrefix() + "assets/themes.json")
      .then((res) => (res.ok ? res.json() : Promise.reject(new Error("themes unavailable"))))
      .then((themes) => {
        const byId = new Map(themes.map((t) => [t.id, t]));
        const selected = featuredIds.map((id) => byId.get(id)).filter(Boolean);
        strip.textContent = "";
        selected.forEach((theme) => {
          strip.appendChild(createMiniCard(theme, false));
        });
      })
      .catch(() => {});
  }

  function initThemesBrowser() {
    const grid = document.getElementById("theme-grid");
    const inspector = document.getElementById("theme-inspector");
    if (!grid || !inspector) return;

    const searchInput = document.getElementById("theme-search");
    const sortSelect = document.getElementById("theme-sort");
    const countLabel = document.getElementById("theme-count");
    const filterButtons = Array.from(document.querySelectorAll("[data-theme-filter]"));

    let allThemes = [];
    let activeKind = "all";
    let query = "";
    let sortMode = "name";
    let selectedId = new URLSearchParams(window.location.search).get("theme") || "night-owl";

    function filteredAndSorted() {
      const q = query.trim().toLowerCase();
      const list = allThemes.filter((t) => {
        if (activeKind !== "all" && t.kind !== activeKind) return false;
        if (q && !t.name.toLowerCase().includes(q)) return false;
        return true;
      });
      if (sortMode === "contrast") {
        list.sort((a, b) => b.contrast - a.contrast || a.name.localeCompare(b.name));
      } else if (sortMode === "luminance-dark") {
        list.sort((a, b) => a.luminance - b.luminance || a.name.localeCompare(b.name));
      } else if (sortMode === "luminance-light") {
        list.sort((a, b) => b.luminance - a.luminance || a.name.localeCompare(b.name));
      } else {
        list.sort((a, b) => a.name.localeCompare(b.name));
      }
      return list;
    }

    function selectTheme(theme) {
      selectedId = theme.id;
      renderInspector(inspector, theme);
      grid.querySelectorAll(".theme-card").forEach((card) => {
        card.setAttribute("aria-selected", card.dataset.themeId === selectedId ? "true" : "false");
      });
    }

    function renderGrid() {
      const list = filteredAndSorted();
      if (countLabel) {
        countLabel.textContent = `${list.length} of ${allThemes.length} themes`;
      }
      grid.textContent = "";
      if (list.length === 0) {
        const empty = document.createElement("p");
        empty.style.color = "var(--text-muted)";
        empty.textContent = "No bundled themes match that filter.";
        grid.appendChild(empty);
        return;
      }

      const frag = document.createDocumentFragment();
      let currentTheme = list.find((t) => t.id === selectedId) || list[0];
      selectedId = currentTheme.id;

      list.forEach((theme) => {
        const card = createMiniCard(theme, true);
        card.setAttribute("aria-selected", theme.id === selectedId ? "true" : "false");
        card.addEventListener("click", () => selectTheme(theme));
        frag.appendChild(card);
      });
      grid.appendChild(frag);
      renderInspector(inspector, currentTheme);
    }

    filterButtons.forEach((btn) => {
      btn.addEventListener("click", () => {
        activeKind = btn.getAttribute("data-theme-filter") || "all";
        filterButtons.forEach((b) => b.setAttribute("aria-pressed", b === btn ? "true" : "false"));
        renderGrid();
      });
    });

    if (searchInput) {
      searchInput.addEventListener("input", () => {
        query = searchInput.value;
        renderGrid();
      });
    }

    if (sortSelect) {
      sortSelect.addEventListener("change", () => {
        sortMode = sortSelect.value;
        renderGrid();
      });
    }

    fetch(rootPrefix() + "assets/themes.json")
      .then((res) => (res.ok ? res.json() : Promise.reject(new Error("themes unavailable"))))
      .then((themes) => {
        allThemes = themes;
        renderGrid();
      })
      .catch(() => {
        grid.textContent = "Could not load theme index. Serve website/public over HTTP to browse all 141 themes.";
      });
  }

  document.addEventListener("DOMContentLoaded", () => {
    initThemeToggle();
    loadFeeds();
    initHomeThemes();
    initThemesBrowser();
  });
})();
