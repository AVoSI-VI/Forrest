(() => {
  "use strict";

  // Branch / tag switcher auto-submits its GET form on selection change
  document.addEventListener("change", (event) => {
    const select = event.target.closest("[data-ref-switcher]");
    if (!select) {
      return;
    }
    const form = select.closest("form");
    if (form) {
      form.submit();
    }
  });

  // Highlight hash-targeted source code line (#L42)
  function highlightHashLine() {
    const prev = document.querySelectorAll(".code-table tr.line-highlight");
    prev.forEach((row) => row.classList.remove("line-highlight"));
    const hash = window.location.hash || "";
    if (!/^#L\d+$/.test(hash)) {
      return;
    }
    const target = document.getElementById(hash.slice(1));
    if (target) {
      target.classList.add("line-highlight");
    }
  }

  window.addEventListener("hashchange", highlightHashLine);
  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", highlightHashLine);
  } else {
    highlightHashLine();
  }

  // Instant Unified <-> Split diff toggle with URL state sync
  document.addEventListener("click", (event) => {
    const btn = event.target.closest("[data-diff-toggle]");
    if (!btn) {
      return;
    }
    const container = document.getElementById("diff-container");
    if (!container) {
      return;
    }
    event.preventDefault();
    const mode = btn.getAttribute("data-diff-toggle") === "split" ? "split" : "unified";
    container.setAttribute("data-diff-mode", mode);

    container.querySelectorAll(".diff-view-unified").forEach((el) => {
      el.classList.toggle("hidden", mode === "split");
    });
    container.querySelectorAll(".diff-view-split").forEach((el) => {
      el.classList.toggle("hidden", mode !== "split");
    });

    document.querySelectorAll("[data-diff-toggle]").forEach((toggle) => {
      const active = toggle.getAttribute("data-diff-toggle") === mode;
      toggle.classList.toggle("btn-primary", active);
    });

    try {
      const url = new URL(window.location.href);
      url.searchParams.set("diff", mode);
      window.history.replaceState(null, "", url.toString());
    } catch (_err) {
      // Ignore history API restrictions
    }
  });
})();
