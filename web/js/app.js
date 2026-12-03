(() => {
  "use strict";

  function csrfToken() {
    const meta = document.querySelector('meta[name="csrf-token"]');
    return meta ? meta.getAttribute("content") || "" : "";
  }

  document.addEventListener("click", async (event) => {
    const btn = event.target.closest("[data-copy-target]");
    if (!btn) {
      return;
    }
    const targetId = btn.getAttribute("data-copy-target");
    const el = targetId ? document.getElementById(targetId) : null;
    if (!el) {
      return;
    }
    const text = el.textContent || "";
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        await navigator.clipboard.writeText(text);
      } else {
        const tmp = document.createElement("textarea");
        tmp.value = text;
        document.body.appendChild(tmp);
        tmp.select();
        document.execCommand("copy");
        document.body.removeChild(tmp);
      }
      const prev = btn.textContent;
      btn.textContent = "Copied";
      window.setTimeout(() => {
        btn.textContent = prev;
      }, 1500);
    } catch (_err) {
      btn.textContent = "Copy failed";
    }
  });

  document.addEventListener("submit", (event) => {
    const form = event.target;
    if (!(form instanceof HTMLFormElement)) {
      return;
    }
    const msg = form.getAttribute("data-confirm");
    if (msg && !window.confirm(msg)) {
      event.preventDefault();
      return;
    }
    const method = (form.getAttribute("method") || "get").toLowerCase();
    if (method === "post" && !form.querySelector('input[name="_csrf"]')) {
      const token = csrfToken();
      if (token) {
        const input = document.createElement("input");
        input.type = "hidden";
        input.name = "_csrf";
        input.value = token;
        form.appendChild(input);
      }
    }
  });

  window.ForrestApp = {
    csrfToken,
    async apiFetch(path, options = {}) {
      const headers = new Headers(options.headers || {});
      const token = csrfToken();
      if (token && !headers.has("X-CSRF-Token")) {
        headers.set("X-CSRF-Token", token);
      }
      if (options.body && !headers.has("Content-Type")) {
        headers.set("Content-Type", "application/json");
      }
      return fetch(path, {
        credentials: "same-origin",
        ...options,
        headers,
      });
    },
  };
})();
