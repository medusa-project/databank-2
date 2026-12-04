const { test, expect } = require("@playwright/test");
const AxeBuilder = require("@axe-core/playwright").default;

test("curator can confirm and cancel a Drive import with keyboard-accessible controls", async ({ page }) => {
  await page.addInitScript(() => {
    window.gapi = { load: (_name, options) => options.callback() };
    class DocsView {
      setIncludeFolders() { return this; }
      setSelectFolderEnabled() { return this; }
    }
    class PickerBuilder {
      setAppId() { return this; }
      setDeveloperKey() { return this; }
      setOAuthToken() { return this; }
      setOrigin() { return this; }
      addView() { return this; }
      setTitle() { return this; }
      setCallback(callback) { this.callback = callback; return this; }
      build() {
        return {
          dispose() {},
          setVisible: () => setTimeout(() => this.callback({ action: "picked", docs: [{ id: "file-1" }] }), 0),
        };
      }
    }
    window.google = { picker: { DocsView, PickerBuilder, ViewId: { DOCS: "docs" }, Action: { PICKED: "picked", CANCEL: "cancel" } } };
  });
  let state = null;
  await page.route("**/cloud/google_drive/**", async (route) => {
    const url = new URL(route.request().url());
    const method = route.request().method();
    if (url.pathname.endsWith("/authorize")) {
      await route.fulfill({ json: { authorization_url: `${url.origin}/mock-cloud-oauth` } });
    } else if (url.pathname.endsWith("/picker")) {
      await route.fulfill({ json: { access_token: "mock", app_id: "123", api_key: "mock" } });
    } else if (url.pathname.endsWith("/preview")) {
      await route.fulfill({ json: { selection_id: "selection", name: "sample.csv", size: 5 } });
    } else if (url.pathname.endsWith("/authorization")) {
      await route.fulfill({ status: 204 });
    } else if (url.pathname.endsWith("/imports") && method === "POST") {
      state = { id: 42, name: "sample.csv", size: 5, status: "queued", bytes_downloaded: 0 };
      await route.fulfill({ status: 202, json: state });
    } else if (url.pathname.endsWith("/imports/42") && method === "DELETE") {
      state = { ...state, status: "cancelled", error: "The import was cancelled." };
      await route.fulfill({ json: state });
    } else {
      await route.fulfill({ json: state ? [state] : [] });
    }
  });
  await page.context().route("**/mock-cloud-oauth", (route) => route.fulfill({
    contentType: "text/html",
    body: '<script>window.opener.postMessage({type:"databank-google_drive-authorized"}, location.origin); window.close();</script>',
  }));
  const login = await page.request.post("/auth/developer/callback", {
    form: { email: "cloud-curator@example.test", name: "Cloud Curator", role: "curator" },
  });
  expect(login.ok()).toBeTruthy();
  await page.goto("/datasets/new");
  await page.locator("#owner-yes").check();
  await page.locator("#private-yes").check();
  await page.locator("#agree-yes").check();
  await page.getByRole("button", { name: "Submit", exact: true }).click();
  await expect(page).toHaveURL(/\/datasets\/[^/]+\/edit$/);
  const section = page.locator('[data-cloud-import-provider-value="google_drive"]');
  const start = section.getByRole("button", { name: "Import from Google Drive" });
  await expect(start).toBeEnabled();
  await start.focus();
  await page.keyboard.press("Enter");
  const dialog = page.getByRole("dialog", { name: "Confirm Google Drive import" });
  await expect(dialog).toBeVisible();
  await expect(dialog.getByRole("button", { name: "Start import" })).toBeFocused();
  expect((await new AxeBuilder({ page }).include('[role="dialog"], dialog[open]').analyze()).violations).toEqual([]);
  await page.keyboard.press("Escape");
  await expect(dialog).not.toBeVisible();
  await expect(start).toBeFocused();
  await page.keyboard.press("Enter");
  await expect(dialog).toBeVisible();
  await dialog.getByRole("button", { name: "Start import" }).click();
  await expect(section.getByRole("progressbar", { name: "Download progress for sample.csv" })).toBeVisible();
  await expect(start).toBeDisabled();
  await section.getByRole("button", { name: "Cancel for sample.csv" }).click();
  await expect(section.getByRole("list", { name: "Google Drive import notifications" }).getByText(/sample.csv: cancelled/)).toBeVisible();
  await expect(start).toBeEnabled();
  expect((await new AxeBuilder({ page }).include('[data-cloud-import-provider-value="google_drive"]').analyze()).violations).toEqual([]);
});
