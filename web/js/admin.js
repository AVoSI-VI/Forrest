(() => {
  "use strict";

  const api = window.ForrestApp && window.ForrestApp.apiFetch;
  if (!api) {
    return;
  }

  const statusBox = document.getElementById("admin-live-status");

  function showStatus(msg, isError) {
    if (!statusBox) {
      return;
    }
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
      // ignore parse failure
    }
    return "Request failed (" + resp.status + ")";
  }

  // User role selector
  document.addEventListener("change", async (event) => {
    const sel = event.target.closest("[data-user-role]");
    if (!(sel instanceof HTMLSelectElement)) {
      return;
    }
    const userId = sel.getAttribute("data-user-role");
    const role = sel.value;
    const resp = await api("/api/v1/admin/users/" + encodeURIComponent(userId), {
      method: "PATCH",
      body: JSON.stringify({ role }),
    });
    if (!resp.ok) {
      showStatus(await readErrorMessage(resp), true);
      return;
    }
    showStatus("Updated user role to " + role + ".", false);
  });

  // Suspend / ban modal wiring
  const modal = document.getElementById("user-status-modal");
  const modalForm = document.getElementById("user-status-form");
  const modalUserId = document.getElementById("status-modal-user-id");
  const modalStatus = document.getElementById("status-modal-status");
  const modalSummary = document.getElementById("status-modal-summary");
  const modalReason = document.getElementById("status-modal-reason");
  const modalCancel = document.getElementById("status-modal-cancel");

  function closeModal() {
    if (modal) {
      modal.classList.add("hidden");
    }
  }

  if (modalCancel) {
    modalCancel.addEventListener("click", closeModal);
  }

  if (modalForm instanceof HTMLFormElement) {
    modalForm.addEventListener("submit", async (event) => {
      event.preventDefault();
      const uid = modalUserId instanceof HTMLInputElement ? modalUserId.value : "";
      const status = modalStatus instanceof HTMLInputElement ? modalStatus.value : "";
      const banReason = modalReason instanceof HTMLTextAreaElement ? modalReason.value.trim() : "";
      const resp = await api("/api/v1/admin/users/" + encodeURIComponent(uid), {
        method: "PATCH",
        body: JSON.stringify({ status, ban_reason: banReason }),
      });
      closeModal();
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      window.location.reload();
    });
  }

  document.addEventListener("click", async (event) => {
    // Open suspend / ban modal
    const openModalBtn = event.target.closest("[data-open-status-modal]");
    if (openModalBtn && modal) {
      const uid = openModalBtn.getAttribute("data-open-status-modal") || "";
      const uname = openModalBtn.getAttribute("data-username") || "";
      const nextStatus = openModalBtn.getAttribute("data-next-status") || "suspended";
      if (modalUserId instanceof HTMLInputElement) modalUserId.value = uid;
      if (modalStatus instanceof HTMLInputElement) modalStatus.value = nextStatus;
      if (modalReason instanceof HTMLTextAreaElement) modalReason.value = "";
      if (modalSummary) {
        modalSummary.textContent =
          "Set account @" + uname + " to " + nextStatus + " and revoke all active sessions.";
      }
      modal.classList.remove("hidden");
      return;
    }

    // Reactivate user
    const actBtn = event.target.closest("[data-activate-user]");
    if (actBtn) {
      const uid = actBtn.getAttribute("data-activate-user") || "";
      const resp = await api("/api/v1/admin/users/" + encodeURIComponent(uid), {
        method: "PATCH",
        body: JSON.stringify({ status: "active", ban_reason: "" }),
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      window.location.reload();
      return;
    }

    // Revoke user sessions & tokens
    const revBtn = event.target.closest("[data-revoke-sessions]");
    if (revBtn) {
      const uid = revBtn.getAttribute("data-revoke-sessions") || "";
      if (!window.confirm("Revoke all active browser sessions and API tokens for this user?")) {
        return;
      }
      const resp = await api("/api/v1/admin/users/" + encodeURIComponent(uid) + "/revoke-sessions", {
        method: "POST",
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      showStatus("Revoked all active sessions and API tokens for user #" + uid + ".", false);
      return;
    }

    // Reset password
    const resetBtn = event.target.closest("[data-reset-password]");
    if (resetBtn) {
      const uid = resetBtn.getAttribute("data-reset-password") || "";
      const uname = resetBtn.getAttribute("data-username") || "";
      if (!window.confirm("Generate a temporary password and revoke sessions for @" + uname + "?")) {
        return;
      }
      const resp = await api("/api/v1/admin/users/" + encodeURIComponent(uid) + "/reset-password", {
        method: "POST",
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      const data = await resp.json();
      const box = document.getElementById("temp-pw-reveal");
      const val = document.getElementById("temp-pw-value");
      if (box && val) {
        val.textContent = data.temporary_password || "";
        box.classList.remove("hidden");
      }
      showStatus("Temporary password generated for @" + uname + ".", false);
      return;
    }

    // Repo archive / quarantine toggle
    const flagBtn = event.target.closest("[data-repo-flag]");
    if (flagBtn) {
      const repoId = flagBtn.getAttribute("data-repo-flag") || "";
      const field = flagBtn.getAttribute("data-field") || "";
      const val = flagBtn.getAttribute("data-value") === "true";
      const payload = {};
      payload[field] = val;
      const resp = await api("/api/v1/admin/repos/" + encodeURIComponent(repoId), {
        method: "PATCH",
        body: JSON.stringify(payload),
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      window.location.reload();
      return;
    }

    // Repo transfer owner
    const xferBtn = event.target.closest("[data-repo-transfer]");
    if (xferBtn) {
      const repoId = xferBtn.getAttribute("data-repo-transfer") || "";
      const label = xferBtn.getAttribute("data-repo-label") || "";
      const newOwner = window.prompt("Transfer " + label + " to username:");
      if (!newOwner || !newOwner.trim()) {
        return;
      }
      const resp = await api("/api/v1/admin/repos/" + encodeURIComponent(repoId), {
        method: "PATCH",
        body: JSON.stringify({ owner_username: newOwner.trim() }),
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      window.location.reload();
      return;
    }

    // Repo delete
    const delBtn = event.target.closest("[data-repo-delete]");
    if (delBtn) {
      const repoId = delBtn.getAttribute("data-repo-delete") || "";
      const label = delBtn.getAttribute("data-repo-label") || "";
      if (!window.confirm("Permanently delete repository " + label + " and its bare storage?")) {
        return;
      }
      const resp = await api("/api/v1/admin/repos/" + encodeURIComponent(repoId), {
        method: "DELETE",
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      window.location.reload();
      return;
    }

    // Moderation queue report actions
    const repBtn = event.target.closest("[data-report-action]");
    if (repBtn) {
      const repId = repBtn.getAttribute("data-report-action") || "";
      const status = repBtn.getAttribute("data-status") || "resolved";
      const action = repBtn.getAttribute("data-action") || "none";
      const noteInput = document.querySelector('[data-report-note="' + repId + '"]');
      const note = noteInput instanceof HTMLInputElement ? noteInput.value.trim() : "";
      if (action === "suspend_user" && !window.confirm("Suspend the target account and resolve this report?")) {
        return;
      }
      const resp = await api("/api/v1/admin/reports/" + encodeURIComponent(repId), {
        method: "PATCH",
        body: JSON.stringify({ status, action, resolution_note: note }),
      });
      if (!resp.ok) {
        showStatus(await readErrorMessage(resp), true);
        return;
      }
      window.location.reload();
    }
  });
})();
