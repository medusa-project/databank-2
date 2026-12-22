import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static values = { provider: String, success: Boolean }

  connect() {
    if (this.successValue && window.opener) {
      window.opener.postMessage({ type: `databank-${this.providerValue}-authorized` }, window.location.origin)
      window.close()
    }
  }
}
