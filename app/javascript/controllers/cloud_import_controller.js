import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static values = { provider: String, name: String, base: String }
  static targets = [ "start", "error", "announcement", "list", "confirmation", "selectedName",
    "selectedSize", "confirmButton", "boxDialog", "boxCancel" ]

  connect() {
    this.connected = true
    this.onMessage = this.receiveAuthorization.bind(this)
    window.addEventListener("message", this.onMessage)
    this.refresh()
  }

  disconnect() {
    this.connected = false
    window.removeEventListener("message", this.onMessage)
    window.clearTimeout(this.timer)
  }

  async request(path, method = "GET", data = null) {
    const csrf = document.querySelector('meta[name="csrf-token"]')?.content
    const headers = { "Accept": "application/json", "Content-Type": "application/json" }
    if (csrf) headers["X-CSRF-Token"] = csrf
    const response = await fetch(`${this.baseValue}${path}`, {
      method,
      headers,
      body: data ? JSON.stringify(data) : undefined
    })
    if (!response.ok) {
      const body = await response.json().catch(() => ({}))
      throw new Error(body.error || `The ${this.nameValue} request failed. Please try again.`)
    }
    return response.status === 204 ? null : response.json()
  }

  showError(error) {
    this.errorTarget.textContent = error.message
  }

  async authorize() {
    this.errorTarget.textContent = ""
    this.popup = window.open("", `databank-${this.providerValue}`, "popup,width=700,height=700")
    if (!this.popup) {
      this.showError(new Error("Allow pop-up windows for this site to authorize the import."))
      return
    }
    try {
      const result = await this.request("/authorize", "POST")
      this.popup.location.assign(result.authorization_url)
    } catch (error) {
      this.popup.close()
      this.showError(error)
    }
  }

  async receiveAuthorization(event) {
    if (event.origin !== window.location.origin || event.source !== this.popup ||
        event.data?.type !== `databank-${this.providerValue}-authorized`) return
    this.popup = null
    try {
      const config = await this.request("/picker")
      const id = this.providerValue === "box" ? await this.pickBox(config) : await this.pickGoogle(config)
      if (!id) {
        await this.request("/authorization", "DELETE")
        this.restoreFocus()
        return
      }
      const file = await this.request("/preview", "POST", { file_id: id })
      this.selectionId = file.selection_id
      this.selectedNameTarget.textContent = file.name
      this.selectedSizeTarget.textContent = `${file.size.toLocaleString()} bytes`
      this.confirmationTarget.showModal()
      this.confirmButtonTarget.focus()
    } catch (error) {
      this.showError(error)
      this.restoreFocus()
    }
  }

  async confirm() {
    this.confirmButtonTarget.disabled = true
    try {
      await this.request("/imports", "POST", { selection_id: this.selectionId })
      this.confirmationTarget.close()
      await this.refresh()
    } catch (error) {
      this.confirmationTarget.close()
      this.showError(error)
    } finally {
      this.confirmButtonTarget.disabled = false
    }
  }

  cancelSelection() {
    if (this.confirmationTarget.open) this.confirmationTarget.close()
    this.request("/authorization", "DELETE").catch(error => this.showError(error))
  }

  restoreFocus() {
    ;(this.startTarget.disabled ? this.listTarget : this.startTarget).focus()
  }

  async refresh() {
    window.clearTimeout(this.timer)
    try {
      const imports = await this.request("/imports")
      if (!this.connected) return
      const active = imports.some(item => item.status === "queued" || item.status === "importing")
      const focused = document.activeElement
      this.startTarget.disabled = active
      this.renderImports(imports)
      if (focused === this.startTarget && active) this.listTarget.focus()
      this.timer = window.setTimeout(() => this.refresh(), active ? 5000 : 15000)
    } catch (error) {
      if (!this.connected) return
      this.startTarget.disabled = true
      this.showError(error)
      this.timer = window.setTimeout(() => this.refresh(), 15000)
    }
  }

  renderImports(imports) {
    const activeElement = document.activeElement
    const focusId = this.listTarget.contains(activeElement) ? activeElement.id : null
    const previousStates = this.states || {}
    const nextStates = {}
    const messages = []
    const fragment = document.createDocumentFragment()
    imports.forEach(item => {
      const state = `${item.name}:${item.status}:${item.error || ""}`
      nextStates[item.id] = state
      if (previousStates[item.id] !== state) messages.push(`${item.name}: ${item.status}. ${item.error || ""}`)
      const row = document.createElement("li")
      const label = document.createElement("span")
      label.textContent = `${item.name}: ${item.status}. ${item.error || ""} `
      row.append(label)
      if (item.status === "queued" || item.status === "importing") {
        const progress = document.createElement("progress")
        progress.max = item.size
        progress.value = item.bytes_downloaded
        progress.setAttribute("aria-label", `Download progress for ${item.name}`)
        row.append(progress, document.createTextNode(` ${item.bytes_downloaded.toLocaleString()} of ${item.size.toLocaleString()} bytes `))
        row.append(this.actionButton(item, "Cancel", "DELETE", `/imports/${item.id}`))
      } else {
        if (item.status === "complete") {
          const link = document.createElement("a")
          link.href = window.location.pathname
          link.textContent = "Reload to show the imported file"
          row.append(link, document.createTextNode(" "))
        }
        row.append(this.actionButton(item, "Clear notice", "DELETE", `/imports/${item.id}/notice`))
      }
      fragment.append(row)
    })
    this.listTarget.replaceChildren(fragment)
    this.states = nextStates
    if (messages.length) this.announcementTarget.textContent = messages.join(" ")
    if (focusId) {
      const replacement = document.getElementById(focusId)
      if (replacement) replacement.focus()
      else this.restoreFocus()
    }
  }

  actionButton(item, text, method, path) {
    const button = document.createElement("button")
    button.type = "button"
    button.className = "idb-button-secondary"
    button.id = `cloud-${this.providerValue}-${item.id}-${text.replace(" ", "-")}`
    button.textContent = text
    button.setAttribute("aria-label", `${text} for ${item.name}`)
    button.addEventListener("click", async () => {
      button.disabled = true
      try {
        await this.request(path, method)
        await this.refresh()
      } catch (error) {
        button.disabled = false
        this.showError(error)
      }
    })
    return button
  }

  loadAsset(tag, attributes) {
    return new Promise((resolve, reject) => {
      const asset = document.createElement(tag)
      Object.assign(asset, attributes)
      const timeout = window.setTimeout(() => { asset.remove(); reject(new Error("The file selector timed out.")) }, 15000)
      asset.onload = () => { window.clearTimeout(timeout); resolve() }
      asset.onerror = () => { window.clearTimeout(timeout); asset.remove(); reject(new Error("The file selector could not be loaded.")) }
      document.head.appendChild(asset)
    })
  }

  async pickGoogle(config) {
    if (!window.gapi) await this.loadAsset("script", { src: "https://apis.google.com/js/api.js" })
    await new Promise((resolve, reject) => window.gapi.load("picker", {
      callback: resolve, onerror: () => reject(new Error("The Google selector could not be loaded.")),
      timeout: 15000, ontimeout: () => reject(new Error("The Google selector timed out."))
    }))
    return new Promise(resolve => {
      const view = new google.picker.DocsView(google.picker.ViewId.DOCS).setIncludeFolders(false).setSelectFolderEnabled(false)
      const picker = new google.picker.PickerBuilder().setAppId(config.app_id).setDeveloperKey(config.api_key)
        .setOAuthToken(config.access_token).setOrigin(window.location.origin).addView(view)
        .setTitle("Select one file to import into Illinois Data Bank")
        .setCallback(result => {
          if (result.action === google.picker.Action.PICKED || result.action === google.picker.Action.CANCEL) {
            picker.dispose()
            resolve(result.action === google.picker.Action.PICKED ? result.docs[0].id : null)
          }
        }).build()
      picker.setVisible(true)
    })
  }

  async pickBox(config) {
    if (!window.Box?.FilePicker) {
      await Promise.all([
        this.loadAsset("link", { rel: "stylesheet", href: "https://cdn01.boxcdn.net/platform/elements/26.3.0/en-US/picker.css" }),
        this.loadAsset("script", { src: "https://cdn01.boxcdn.net/platform/elements/26.3.0/en-US/picker.js" })
      ])
    }
    return new Promise((resolve, reject) => {
      const dialog = this.boxDialogTarget
      const picker = new window.Box.FilePicker()
      const cancel = event => { event?.preventDefault(); finish(null) }
      const finish = (id, error) => {
        picker.hide()
        dialog.close()
        dialog.removeEventListener("cancel", cancel)
        this.boxCancelTarget.removeEventListener("click", cancel)
        if (error) reject(error); else resolve(id)
      }
      picker.addListener("choose", files => {
        if (files.length !== 1 || files[0].type !== "file") finish(null, new Error("Choose one ordinary Box file."))
        else finish(files[0].id)
      })
      picker.addListener("cancel", cancel)
      dialog.addEventListener("cancel", cancel)
      this.boxCancelTarget.addEventListener("click", cancel)
      dialog.showModal()
      document.getElementById("box-picker-title").focus()
      try {
        picker.show("0", config.access_token, { container: "#box-picker-container", maxSelectable: 1,
          autoFocus: true, canUpload: false, canSetShareAccess: false, canCreateNewFolder: false })
      } catch {
        finish(null, new Error("The Box selector could not be opened."))
      }
    })
  }
}
