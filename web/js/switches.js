(() => {
  "use strict";

  const api = window.ForrestApp && window.ForrestApp.apiFetch;
  const initEl = document.getElementById("switches-initial-data");
  if (!api || !initEl) {
    return;
  }

  let stateByKey = new Map();
  let draftByKey = new Map();
  let activeCategory = "all";

  const statusBox = document.getElementById("admin-live-status");
  const unsavedPill = document.getElementById("sw-unsaved-pill");
  const modCountEl = document.getElementById("sw-modified-count");
  const searchInput = document.getElementById("sw-search-input");
  const modOnlyInput = document.getElementById("sw-modified-only");
  const saveBtn = document.getElementById("sw-save-btn");
  const resetAllBtn = document.getElementById("sw-reset-all-btn");
  const exportBtn = document.getElementById("sw-export-btn");
  const importBtn = document.getElementById("sw-import-btn");
  const importModal = document.getElementById("sw-import-modal");
  const importForm = document.getElementById("sw-import-form");
  const importFile = document.getElementById("sw-import-file");
  const importText = document.getElementById("sw-import-text");
  const importCancel = document.getElementById("sw-import-cancel");

  function showStatus(msg, isError) {
    if (!statusBox) return;
    statusBox.textContent = msg;
    statusBox.classList.remove("hidden", "alert-success", "alert-danger");
    statusBox.classList.add(isError ? "alert-danger" : "alert-success");
  }

  async function readErrorMessage(resp) {
    try {
      const data = await resp.json();
      if (data && data.error && data.error.message) {
        return data.error.message;
      }
    } catch (_err) {
      // ignore
    }
    return "Request failed (" + resp.status + ")";
  }

  function valuesEqual(a, b) {
    return JSON.stringify(a) === JSON.stringify(b);
  }

  function currentVal(key) {
    if (draftByKey.has(key)) return draftByKey.get(key);
    const item = stateByKey.get(key);
    return item ? item.value : undefined;
  }

  function loadSnapshot(payload) {
    stateByKey = new Map();
    draftByKey = new Map();
    for (const item of payload.switches || []) {
      stateByKey.set(item.key, item);
    }
    syncAllInputsFromState();
    updatePreview();
    applyFilters();
  }

  function syncControlValue(key, val) {
    const input = document.querySelector('[data-switch-input="' + key + '"]');
    if (!input) return;
    const kind = input.getAttribute("data-switch-kind");
    if (kind === "bool" && input instanceof HTMLInputElement) {
      input.checked = Boolean(val);
      const lbl = document.querySelector('[data-toggle-label="' + key + '"]');
      if (lbl) lbl.textContent = input.checked ? "Enabled" : "Disabled";
    } else if (kind === "int" && input instanceof HTMLInputElement) {
      input.value = String(val);
      const rng = document.querySelector('[data-range-for="' + key + '"]');
      if (rng instanceof HTMLInputElement) rng.value = String(val);
    } else if (kind === "color" && input instanceof HTMLInputElement) {
      input.value = String(val);
      const picker = document.querySelector('[data-color-picker="' + key + '"]');
      if (picker instanceof HTMLInputElement && /^#[0-9a-fA-F]{6}$/.test(String(val))) {
        picker.value = String(val);
      }
    } else if (input instanceof HTMLInputElement || input instanceof HTMLSelectElement) {
      input.value = String(val);
    }
  }

  function updateCardBadges() {
    let modCount = 0;
    let dirtyCount = 0;
    for (const [key, item] of stateByKey.entries()) {
      const cur = currentVal(key);
      const isMod = !valuesEqual(cur, item.default_value);
      const isDirty = draftByKey.has(key) && !valuesEqual(cur, item.value);
      if (isMod) modCount += 1;
      if (isDirty) dirtyCount += 1;
      const card = document.querySelector('[data-switch-card="' + key + '"]');
      if (card) card.setAttribute("data-modified", isMod ? "1" : "0");
      const badge = document.querySelector('[data-mod-badge="' + key + '"]');
      if (badge) badge.classList.toggle("hidden", !isMod);
      const rst = document.querySelector('[data-reset-key="' + key + '"]');
      if (rst) rst.classList.toggle("hidden", !isMod);
    }
    if (modCountEl) modCountEl.textContent = String(modCount);
    if (unsavedPill) {
      unsavedPill.classList.toggle("hidden", dirtyCount === 0);
      unsavedPill.textContent = dirtyCount + " unsaved";
    }
  }

  function syncAllInputsFromState() {
    for (const [key, item] of stateByKey.entries()) {
      syncControlValue(key, item.value);
    }
    updateCardBadges();
  }

  function applyFilters() {
    const q = (searchInput instanceof HTMLInputElement ? searchInput.value : "").trim().toLowerCase();
    const onlyMod = modOnlyInput instanceof HTMLInputElement ? modOnlyInput.checked : false;
    document.querySelectorAll("[data-switch-card]").forEach((card) => {
      const cat = card.getAttribute("data-category") || "";
      const mod = card.getAttribute("data-modified") === "1";
      const hay = card.getAttribute("data-search") || "";
      const matchCat = activeCategory === "all" || cat === activeCategory;
      const matchMod = !onlyMod || mod;
      const matchQ = !q || hay.includes(q);
      card.classList.toggle("hidden", !(matchCat && matchMod && matchQ));
    });
  }

  function isModified(key) {
    const item = stateByKey.get(key);
    if (!item) return false;
    return !valuesEqual(currentVal(key), item.default_value);
  }

  function updatePreview() {
    const canvas = document.getElementById("sw-preview-canvas");
    if (!canvas) return;
    const isLight = currentVal("theme.color_scheme") === "light";
    const pick = (key, lightFallback) => (isLight && !isModified(key) ? lightFallback : String(currentVal(key) || ""));

    canvas.style.setProperty("--pv-bg-primary", pick("theme.bg_primary", "#f6f8fa"));
    canvas.style.setProperty("--pv-bg-surface", pick("theme.bg_surface", "#ffffff"));
    canvas.style.setProperty("--pv-bg-elevated", isLight ? "#eef1f4" : "#1f2a35");
    canvas.style.setProperty("--pv-text-primary", pick("theme.text_primary", "#1f2328"));
    canvas.style.setProperty("--pv-text-muted", pick("theme.text_muted", "#59636e"));
    canvas.style.setProperty("--pv-border", pick("theme.border_color", "#d0d7de"));
    canvas.style.setProperty("--pv-accent", String(currentVal("theme.accent_color") || "#3fb950"));
    canvas.style.setProperty("--pv-danger", String(currentVal("theme.danger_color") || "#f85149"));
    canvas.style.setProperty("--pv-success", String(currentVal("theme.success_color") || "#3fb950"));
    canvas.style.setProperty("--pv-font-sans", String(currentVal("theme.font_sans") || "sans-serif"));
    canvas.style.setProperty("--pv-font-mono", String(currentVal("theme.font_mono") || "monospace"));
    canvas.style.setProperty("--pv-radius", String(currentVal("theme.radius_px") ?? 8) + "px");
    canvas.setAttribute("data-pv-density", String(currentVal("theme.density") || "comfortable"));

    const setText = (id, text) => {
      const el = document.getElementById(id);
      if (el) el.textContent = text;
    };
    const setShow = (id, show) => {
      const el = document.getElementById(id);
      if (el) el.classList.toggle("hidden", !show);
    };

    setText("prev-site-title", String(currentVal("branding.site_title") || "Forrest"));
    const badge = String(currentVal("branding.navbar_badge") || "").trim();
    setText("prev-navbar-badge", badge);
    setShow("prev-navbar-badge", badge.length > 0);
    setText("prev-hero-heading", String(currentVal("branding.hero_heading") || ""));
    setText("prev-hero-subtitle", String(currentVal("branding.hero_subtitle") || ""));
    setText("prev-footer-text", String(currentVal("branding.footer_text") || ""));
    setShow("prev-nav-help", String(currentVal("branding.help_url") || "").trim().length > 0);

    const bannerEl = document.getElementById("prev-banner");
    const bannerOn = Boolean(currentVal("branding.announcement_enabled"));
    const bannerTxt = String(currentVal("branding.announcement_text") || "").trim();
    const bannerLvl = String(currentVal("branding.announcement_level") || "info");
    if (bannerEl) {
      bannerEl.textContent = bannerTxt;
      bannerEl.className = "sw-prev-banner level-" + bannerLvl + (bannerOn && bannerTxt ? "" : " hidden");
    }

    setShow("prev-nav-explore", Boolean(currentVal("features.explore_enabled")));
    setShow("prev-nav-register", Boolean(currentVal("features.allow_registration")));
    setShow("prev-tab-issues", Boolean(currentVal("features.issues_enabled")));
    setShow("prev-tab-pulls", Boolean(currentVal("features.pulls_enabled")));
    setShow("prev-tab-search", Boolean(currentVal("features.enable_code_search")));
    setShow("prev-clone-box", Boolean(currentVal("ui.show_clone_helper")));
    setText("prev-chip-oid", "OID Timeline: " + (currentVal("features.show_oid_timeline") ? "on" : "off"));
    setText("prev-chip-raw", "Raw: " + (currentVal("features.allow_raw_download") ? "on" : "off"));
    setText("prev-chip-diff", "Diff: " + String(currentVal("ui.diff_style") || "unified"));
    setText("prev-chip-readme", "README: " + (currentVal("ui.readme_auto_render") ? "auto" : "off"));
  }

  function refreshLiveStylesheet(revision) {
    const link = document.querySelector('link[href^="/assets/switches.css"]');
    if (link) {
      link.setAttribute("href", "/assets/switches.css?v=" + String(revision || Date.now()));
    }
  }

  function recordDraft(key, nextVal) {
    const item = stateByKey.get(key);
    if (!item) return;
    if (valuesEqual(nextVal, item.value)) {
      draftByKey.delete(key);
    } else {
      draftByKey.set(key, nextVal);
    }
    updateCardBadges();
    updatePreview();
    if (modOnlyInput instanceof HTMLInputElement && modOnlyInput.checked) {
      applyFilters();
    }
  }

  // Input listeners
  document.addEventListener("input", (event) => {
    const t = event.target;
    if (t instanceof HTMLInputElement && t.hasAttribute("data-color-picker")) {
      const key = t.getAttribute("data-color-picker");
      const textInput = document.querySelector('[data-switch-input="' + key + '"]');
      if (textInput instanceof HTMLInputElement) textInput.value = t.value;
      recordDraft(key, t.value);
      return;
    }
    if (t instanceof HTMLInputElement && t.hasAttribute("data-range-for")) {
      const key = t.getAttribute("data-range-for");
      const numInput = document.querySelector('[data-switch-input="' + key + '"]');
      const n = parseInt(t.value, 10);
      if (numInput instanceof HTMLInputElement) numInput.value = String(n);
      if (!Number.isNaN(n)) recordDraft(key, n);
      return;
    }
    if (t instanceof HTMLElement && t.hasAttribute("data-switch-input")) {
      const key = t.getAttribute("data-switch-input");
      const kind = t.getAttribute("data-switch-kind");
      if (kind === "bool") return;
      if (kind === "int" && t instanceof HTMLInputElement) {
        const n = parseInt(t.value, 10);
        const rng = document.querySelector('[data-range-for="' + key + '"]');
        if (rng instanceof HTMLInputElement && !Number.isNaN(n)) rng.value = String(n);
        if (!Number.isNaN(n)) recordDraft(key, n);
      } else if (kind === "color" && t instanceof HTMLInputElement) {
        const picker = document.querySelector('[data-color-picker="' + key + '"]');
        if (picker instanceof HTMLInputElement && /^#[0-9a-fA-F]{6}$/.test(t.value.trim())) {
          picker.value = t.value.trim();
        }
        recordDraft(key, t.value);
      } else if (t instanceof HTMLInputElement || t instanceof HTMLSelectElement) {
        recordDraft(key, t.value);
      }
    }
  });

  document.addEventListener("change", (event) => {
    const t = event.target;
    if (t instanceof HTMLInputElement && t.hasAttribute("data-switch-input") &&
        t.getAttribute("data-switch-kind") === "bool") {
      const key = t.getAttribute("data-switch-input");
      const lbl = document.querySelector('[data-toggle-label="' + key + '"]');
      if (lbl) lbl.textContent = t.checked ? "Enabled" : "Disabled";
      recordDraft(key, t.checked);
    }
  });

  // Category tabs & filters
  document.addEventListener("click", async (event) => {
    const tab = event.target.closest("[data-cat-tab]");
    if (tab) {
      activeCategory = tab.getAttribute("data-cat-tab") || "all";
      document.querySelectorAll("[data-cat-tab]").forEach((btn) => {
        btn.classList.toggle("btn-primary", btn === tab);
      });
      applyFilters();
      return;
    }

    // Per-switch single-click Reset to default
    const rstBtn = event.target.closest("[data-reset-key]");
    if (rstBtn) {
      const key = rstBtn.getAttribute("data-reset-key") || "";
      const item = stateByKey.get(key);
      if (!item) return;
      if (!item.is_modified) {
        draftByKey.delete(key);
        syncControlValue(key, item.default_value);
        updateCardBadges();
        updatePreview();
        applyFilters();
        return;
      }
      const resp = await api("/api/v1/admin/switches/reset", {
        method: "POST",
        body: JSON.stringify({ keys: [key] }),
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      const data = await resp.json();
      loadSnapshot(data);
      refreshLiveStylesheet(data.revision);
      showStatus("Reset " + key + " to its default value.", false);
    }
  });

  if (searchInput) searchInput.addEventListener("input", applyFilters);
  if (modOnlyInput) modOnlyInput.addEventListener("change", applyFilters);

  // Bulk Save
  if (saveBtn) {
    saveBtn.addEventListener("click", async () => {
      if (draftByKey.size === 0) {
        showStatus("No unsaved switch changes to save.", false);
        return;
      }
      const updates = {};
      for (const [k, v] of draftByKey.entries()) {
        updates[k] = v;
      }
      const resp = await api("/api/v1/admin/switches", {
        method: "PATCH",
        body: JSON.stringify({ updates }),
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      const data = await resp.json();
      loadSnapshot(data);
      refreshLiveStylesheet(data.revision);
      showStatus("Saved " + Object.keys(updates).length + " switch update(s) live (revision " + data.revision + ").", false);
    });
  }

  // Reset all
  if (resetAllBtn) {
    resetAllBtn.addEventListener("click", async () => {
      if (!window.confirm("Reset ALL switches back to their compiled defaults?")) {
        return;
      }
      const resp = await api("/api/v1/admin/switches/reset", {
        method: "POST",
        body: JSON.stringify({ keys: [] }),
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      const data = await resp.json();
      loadSnapshot(data);
      refreshLiveStylesheet(data.revision);
      showStatus("All switches restored to defaults.", false);
    });
  }

  // Export JSON
  if (exportBtn) {
    exportBtn.addEventListener("click", () => {
      window.location.href = "/api/v1/admin/switches/export";
    });
  }

  // Import JSON modal
  function closeImportModal() {
    if (importModal) importModal.classList.add("hidden");
  }

  if (importBtn && importModal) {
    importBtn.addEventListener("click", () => {
      if (importText instanceof HTMLTextAreaElement) importText.value = "";
      if (importFile instanceof HTMLInputElement) importFile.value = "";
      importModal.classList.remove("hidden");
    });
  }
  if (importCancel) importCancel.addEventListener("click", closeImportModal);
  if (importFile instanceof HTMLInputElement) {
    importFile.addEventListener("change", () => {
      const f = importFile.files && importFile.files[0];
      if (!f) return;
      const reader = new FileReader();
      reader.onload = () => {
        if (importText instanceof HTMLTextAreaElement) {
          importText.value = String(reader.result || "");
        }
      };
      reader.readAsText(f);
    });
  }
  if (importForm instanceof HTMLFormElement) {
    importForm.addEventListener("submit", async (event) => {
      event.preventDefault();
      const raw = importText instanceof HTMLTextAreaElement ? importText.value.trim() : "";
      if (!raw) {
        showStatus("Paste or select a JSON profile first.", true);
        return;
      }
      let parsed;
      try {
        parsed = JSON.parse(raw);
      } catch (_err) {
        showStatus("Invalid JSON syntax in profile.", true);
        return;
      }
      const resp = await api("/api/v1/admin/switches/import", {
        method: "POST",
        body: JSON.stringify(parsed),
      });
      closeImportModal();
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      const data = await resp.json();
      loadSnapshot(data);
      refreshLiveStylesheet(data.revision);
      showStatus("Imported switches profile (revision " + data.revision + ").", false);
    });
  }

  // Hydrate initial payload
  try {
    loadSnapshot(JSON.parse(initEl.textContent || "{}"));
  } catch (_err) {
    showStatus("Failed to initialize switches view.", true);
  }
})();
