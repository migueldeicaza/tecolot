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

  document.addEventListener("DOMContentLoaded", () => {
    initThemeToggle();
    loadFeeds();
  });
})();
