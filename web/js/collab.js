(() => {
  "use strict";

  // Quick label buttons on New Issue form
  document.addEventListener("click", (event) => {
    const btn = event.target.closest("[data-add-label]");
    if (!btn) {
      return;
    }
    const label = (btn.getAttribute("data-add-label") || "").trim();
    const input = document.getElementById("issue-labels-input");
    if (!label || !(input instanceof HTMLInputElement)) {
      return;
    }
    const current = input.value
      .split(",")
      .map((s) => s.trim())
      .filter((s) => s.length > 0);
    const exists = current.some((s) => s.toLowerCase() === label.toLowerCase());
    if (!exists) {
      current.push(label);
      input.value = current.join(", ");
    }
    input.focus();
  });

  // Live branch comparison preview on New Pull Request page
  const compareForm = document.querySelector("[data-compare-api]");
  if (compareForm instanceof HTMLFormElement) {
    const apiBase = compareForm.getAttribute("data-compare-api") || "";
    const srcSelect = document.getElementById("pr-source-select");
    const tgtSelect = document.getElementById("pr-target-select");
    const srcHidden = document.getElementById("pr-source-hidden");
    const tgtHidden = document.getElementById("pr-target-hidden");
    const liveBox = document.getElementById("pr-compare-live");

    async function refreshCompare() {
      if (!(srcSelect instanceof HTMLSelectElement) || !(tgtSelect instanceof HTMLSelectElement)) {
        return;
      }
      const source = srcSelect.value;
      const target = tgtSelect.value;
      if (srcHidden instanceof HTMLInputElement) {
        srcHidden.value = source;
      }
      if (tgtHidden instanceof HTMLInputElement) {
        tgtHidden.value = target;
      }
      if (!liveBox || !apiBase) {
        return;
      }
      if (!source || !target) {
        liveBox.textContent = "Select both a source and target branch to compare.";
        return;
      }
      if (source === target) {
        liveBox.textContent = "Source and target branches must differ.";
        return;
      }
      liveBox.textContent = "Checking mergeability...";
      try {
        const url =
          apiBase +
          "?source=" +
          encodeURIComponent(source) +
          "&target=" +
          encodeURIComponent(target);
        const resp = await fetch(url, { credentials: "same-origin" });
        if (!resp.ok) {
          liveBox.textContent = "Could not compare selected branches.";
          return;
        }
        const data = await resp.json();
        const commits = Array.isArray(data.commits) ? data.commits.length : 0;
        const files = typeof data.files_changed === "number" ? data.files_changed : 0;
        if (data.mergeable) {
          liveBox.textContent =
            "Able to merge (" +
            data.merge_strategy +
            "): " +
            commits +
            " commit(s), " +
            files +
            " file(s) changed.";
        } else if (data.merge_strategy === "conflict") {
          const list = Array.isArray(data.conflicts) ? data.conflicts.join(", ") : "";
          liveBox.textContent =
            "Conflicts detected (" + list + ") across " + files + " file(s) changed.";
        } else if (data.merge_strategy === "up-to-date") {
          liveBox.textContent = "Source branch is already up to date with target branch.";
        } else {
          liveBox.textContent = "Branch status: " + (data.merge_strategy || "unavailable") + ".";
        }
      } catch (_err) {
        liveBox.textContent = "Could not load live comparison preview.";
      }
    }

    if (srcSelect) {
      srcSelect.addEventListener("change", refreshCompare);
    }
    if (tgtSelect) {
      tgtSelect.addEventListener("change", refreshCompare);
    }
  }
})();
