import { Controller } from "@hotwired/stimulus";

export default class extends Controller {
  static targets = ["modal"];
  static values = { url: String };

  updateTotal() {
    const checkboxes = document.querySelectorAll(
      'input[name="selected_files[]"]:checked',
    );
    const button = document.getElementById("request-download-button");
    button.disabled = checkboxes.length === 0;

    // Update button text with count
    const allCheckboxes = document.querySelectorAll(
      'input[name="selected_files[]"]',
    );
    const countSpan = document.getElementById("custom-download-count");
    if (countSpan) {
      countSpan.textContent = `(${checkboxes.length})`;
    }
  }

  toggleSelectAll(event) {
    const isChecked = event.target.checked;
    const checkboxes = document.querySelectorAll(
      'input[name="selected_files[]"]',
    );

    checkboxes.forEach((checkbox) => {
      checkbox.checked = isChecked;
    });

    this.updateTotal();
  }

  requestDownload() {
    const checkboxes = document.querySelectorAll(
      'input[name="selected_files[]"]:checked',
    );
    const webIds = Array.from(checkboxes)
      .map((cb) => cb.value)
      .join("~");

    if (!webIds) {
      alert("Please select at least one file");
      return;
    }

    if (!this.hasUrlValue) {
      console.error("Could not find dataset download URL");
      alert("Unable to request a download link. Please reload the page.");
      return;
    }

    const button = document.getElementById("request-download-button");
    button.disabled = true;
    const buttonLabel = button.querySelector("#custom-download-label");
    if (buttonLabel) buttonLabel.textContent = "Generating download link...";

    const downloadUrl = new URL(this.urlValue, window.location.origin);
    downloadUrl.searchParams.set("web_ids", webIds);
    fetch(downloadUrl, {
      method: "GET",
      headers: {
        Accept: "application/json",
      },
    })
      .then((response) => response.json())
      .then((data) => {
        button.disabled = false;
        if (buttonLabel)
          buttonLabel.textContent =
            "Get Custom Zip and Download Link for Selected";

        if (data.status === "ok") {
          this.showDownloadLink(data.url, data.total_size);
        } else {
          alert(`Error: ${data.error || "Could not generate download link"}`);
        }
      })
      .catch((error) => {
        button.disabled = false;
        if (buttonLabel)
          buttonLabel.textContent =
            "Get Custom Zip and Download Link for Selected";
        console.error("Download request failed:", error);
        alert("Error requesting download link. Please try again.");
      });
  }

  showDownloadLink(url, totalSize) {
    const linkResult = document.getElementById("download-link-result");
    const fileSize = document.getElementById("download-file-size");
    const modal = document.getElementById("download-link-modal");

    if (linkResult) {
      linkResult.innerHTML = `<a href="${url}" target="_blank" rel="noopener">Click here to download your zip file</a>`;
    }

    if (fileSize && totalSize) {
      const humanSize = this.formatBytes(totalSize);
      fileSize.textContent = `Total size: ${humanSize}`;
    }

    if (modal) {
      modal.setAttribute("aria-hidden", "false");
      modal.style.display = "flex";

      // Capture focus in the modal
      const closeButton = modal.querySelector("button");
      if (closeButton) {
        // Small delay to ensure display is applied
        setTimeout(() => closeButton.focus(), 50);
      }

      // Bind keyboard handler for Escape key
      this.modalKeyHandler = (e) => {
        if (e.key === "Escape") {
          this.closeModal();
        }
      };
      document.addEventListener("keydown", this.modalKeyHandler);
    }
  }

  closeModal() {
    const modal = document.getElementById("download-link-modal");
    if (modal) {
      modal.setAttribute("aria-hidden", "true");
      modal.style.display = "none";

      // Remove keyboard handler
      if (this.modalKeyHandler) {
        document.removeEventListener("keydown", this.modalKeyHandler);
        this.modalKeyHandler = null;
      }

      // Return focus to the button that opened the modal
      const button = document.getElementById("request-download-button");
      if (button) {
        button.focus();
      }
    }
  }

  formatBytes(bytes) {
    if (bytes === 0) return "0 bytes";

    const k = 1024;
    const sizes = ["bytes", "KB", "MB", "GB"];
    const i = Math.floor(Math.log(bytes) / Math.log(k));

    return Math.round((bytes / Math.pow(k, i)) * 100) / 100 + " " + sizes[i];
  }
}
