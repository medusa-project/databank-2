import { Controller } from "@hotwired/stimulus";

// Resets header mobile menu state after every Turbo navigation.
// Prevents the drawer staying open when Turbo replaces <body> content.
export default class extends Controller {
  static MOBILE_BREAKPOINT = "(max-width: 991px)";

  connect() {
    document.addEventListener("turbo:load", this.resetMenu);
    this.boundSyncHeaderMode = this.syncHeaderMode;
    window.addEventListener("resize", this.boundSyncHeaderMode);
    this.watchHeaderState();
  }

  disconnect() {
    document.removeEventListener("turbo:load", this.resetMenu);
    window.removeEventListener("resize", this.boundSyncHeaderMode);
    if (this.headerObserver) {
      this.headerObserver.disconnect();
      this.headerObserver = null;
    }
  }

  resetMenu = () => {
    const header = document.querySelector("ilw-header, il-header");
    if (!header) {
      return;
    }

    // Keep the desktop header expanded and the mobile header compact.
    if (!window.matchMedia(this.constructor.MOBILE_BREAKPOINT).matches) {
      this.enforceDesktopHeader(header);
      return;
    }

    header.setAttribute("compact", "");
    if (typeof header.closeMenu === "function") {
      header.closeMenu();
      return;
    }

    if (header.tagName.toLowerCase() === "il-header") {
      header.expanded = false;
    }
  };

  watchHeaderState() {
    const header = document.querySelector("ilw-header, il-header");
    if (!header) {
      return;
    }

    this.syncHeaderMode();

    if (this.headerObserver) {
      this.headerObserver.disconnect();
    }

    this.headerObserver = new MutationObserver(() => {
      this.syncHeaderMode();
    });

    this.headerObserver.observe(header, {
      attributes: true,
      attributeFilter: ["compact", "menu"],
    });
  }

  syncHeaderMode = () => {
    const header = document.querySelector("ilw-header, il-header");
    if (!header) {
      return;
    }

    if (window.matchMedia(this.constructor.MOBILE_BREAKPOINT).matches) {
      header.setAttribute("compact", "");
      header.removeAttribute("menu");
      header.removeAttribute("expanded");
      return;
    }

    this.enforceDesktopHeader(header);
  };

  enforceDesktopHeader(header) {
    // Header components sometimes keep mobile/drawer state during navigation.
    // Remove those states so desktop always shows inline nav links.
    header.removeAttribute("compact");
    header.removeAttribute("menu");
    header.removeAttribute("expanded");
  }
}
