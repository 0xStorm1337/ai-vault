/* ai-vault docs interactive enhancements: theme switcher, copy buttons, tabs, command search */
(function () {
  const root = document.documentElement;
  const saved = localStorage.getItem("ai-vault-theme");
  if (saved === "dark" || saved === "light") {
    root.setAttribute("data-theme", saved);
  }

  function currentTheme() {
    const explicit = root.getAttribute("data-theme");
    if (explicit === "dark" || explicit === "light") return explicit;
    return window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
  }

  function syncThemeUI() {
    const theme = currentTheme();
    const btn = document.getElementById("theme-toggle");
    if (btn) {
      btn.textContent = theme === "dark" ? "Light" : "Dark";
      btn.setAttribute("aria-label", theme === "dark" ? "Switch to light mode" : "Switch to dark mode");
    }
    document.querySelectorAll("img[data-dark][data-light]").forEach((img) => {
      const wanted = theme === "dark" ? img.dataset.dark : img.dataset.light;
      if (img.getAttribute("src") !== wanted) img.setAttribute("src", wanted);
    });
  }

  document.addEventListener("DOMContentLoaded", () => {
    syncThemeUI();

    const toggle = document.getElementById("theme-toggle");
    if (toggle) {
      toggle.addEventListener("click", () => {
        const next = currentTheme() === "dark" ? "light" : "dark";
        root.setAttribute("data-theme", next);
        localStorage.setItem("ai-vault-theme", next);
        syncThemeUI();
      });
    }

    window.matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => {
      if (!localStorage.getItem("ai-vault-theme")) syncThemeUI();
    });

    // Mobile nav drawer
    const menuBtn = document.getElementById("menu-toggle");
    const nav = document.getElementById("nav-links");
    if (menuBtn && nav) {
      menuBtn.addEventListener("click", () => {
        const open = nav.classList.toggle("open");
        menuBtn.setAttribute("aria-expanded", String(open));
      });
    }

    // Copy buttons for code blocks and inline install bar
    document.querySelectorAll("[data-copy]").forEach((btn) => {
      btn.addEventListener("click", async () => {
        let text = btn.getAttribute("data-copy-text");
        if (!text) {
          const target = btn.closest(".code-block")?.querySelector("pre");
          text = target ? target.innerText.trim() : "";
        }
        if (!text) return;
        try {
          await navigator.clipboard.writeText(text);
          const prev = btn.textContent;
          btn.textContent = "Copied";
          btn.classList.add("copied");
          setTimeout(() => {
            btn.textContent = prev;
            btn.classList.remove("copied");
          }, 1600);
        } catch {
          btn.textContent = "Select text";
        }
      });
    });

    // Generic accessible tab groups (showcase views & workflows)
    document.querySelectorAll("[data-tabs]").forEach((group) => {
      const buttons = group.querySelectorAll('[role="tab"]');
      const scope = group.getAttribute("data-tabs");
      const panels = document.querySelectorAll(`[data-tab-panel="${scope}"]`);
      buttons.forEach((btn) => {
        btn.addEventListener("click", () => {
          const id = btn.getAttribute("data-target");
          buttons.forEach((b) => b.setAttribute("aria-selected", String(b === btn)));
          panels.forEach((p) => {
            p.hidden = p.id !== id;
          });
        });
      });
    });

    // Interactive command reference search & category filter
    const search = document.getElementById("cmd-search");
    const chips = document.querySelectorAll("[data-cat]");
    const cards = document.querySelectorAll(".cmd-card");
    const empty = document.getElementById("cmd-empty");
    if (search && cards.length) {
      let activeCat = "all";
      function applyFilter() {
        const q = search.value.trim().toLowerCase();
        let shown = 0;
        cards.forEach((card) => {
          const catMatch = activeCat === "all" || card.dataset.category === activeCat;
          const textMatch = !q || card.textContent.toLowerCase().includes(q);
          const visible = catMatch && textMatch;
          card.hidden = !visible;
          if (visible) shown += 1;
        });
        if (empty) empty.hidden = shown > 0;
      }
      search.addEventListener("input", applyFilter);
      chips.forEach((chip) => {
        chip.addEventListener("click", () => {
          activeCat = chip.dataset.cat;
          chips.forEach((c) => c.setAttribute("aria-pressed", String(c === chip)));
          applyFilter();
        });
      });
      document.addEventListener("keydown", (e) => {
        if (e.key === "/" && document.activeElement !== search && !e.metaKey && !e.ctrlKey) {
          e.preventDefault();
          search.focus();
        }
      });
    }

    // Highlight active sidebar anchor on scroll in docs pages
    const sidebarLinks = Array.from(document.querySelectorAll(".docs-sidebar a[href^='#']"));
    if (sidebarLinks.length) {
      const sections = sidebarLinks
        .map((a) => ({ link: a, el: document.querySelector(a.getAttribute("href")) }))
        .filter((x) => x.el);
      const onScroll = () => {
        const y = window.scrollY + 120;
        let current = sections[0];
        for (const item of sections) {
          if (item.el.offsetTop <= y) current = item;
        }
        sections.forEach((s) => s.link.classList.toggle("active", s === current));
      };
      window.addEventListener("scroll", onScroll, { passive: true });
      onScroll();
    }
  });
})();
