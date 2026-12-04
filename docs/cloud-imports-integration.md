# Google Drive and Box imports

This is a curator-only pilot. Curators can copy one ordinary file at a time
per provider into an editable draft. Files must be nonempty and at most
150GB. Duplicate dataset filenames are rejected. Drive native
documents, folders, shortcuts and Shared Drives are not supported; Box folders,
links and Box Notes are not supported. The imported file is an independent copy.
Only completed imports create dataset files.

## Configuration

Add credentials using `bin/rails credentials:edit --environment ENVIRONMENT`;
do not commit decrypted credentials or send secrets in chat:

```yaml
:google:
  client_id: ...
  client_secret: ...
  api_key: ...
  project_number: ...
:box:
  client_id: ...
  client_secret: ...
  enterprise_id: ...
```

For Google, enable the Drive and Picker APIs in the same project, register the
site origin and `https://HOST/integrations/google_drive/callback` on a Web
OAuth client, and configure the `https://www.googleapis.com/auth/drive.file`
scope. Restrict the Picker API key to the Picker API and authorized origins.
Use the numeric Google project number, not the project ID. Find it in the
Google Cloud console under **IAM & Admin > Settings**, or on the project's
dashboard under **Project info**. Testing-mode apps require test users;
production use may require Google verification.

For Box, configure user OAuth with the `root_readwrite` scope and register
`https://HOST/integrations/box/callback`. Box requires this scope to download
content. The integration does not write to Box, and gives the browser a
downscoped `base_picker` token rather than the server's refresh token.
Institutional approval may be required.
`enterprise_id` may remain in the credentials but is not used by this user
OAuth flow. Add the application origin to the Box app's CORS allowed origins.

Run `bundle install` and `bin/rails db:prepare` to prepare both the primary
and queue databases, precompile assets and restart the application and Solid
Queue workers (`bin/jobs` or the Puma Solid Queue plugin). Cloud import jobs
use Solid Queue independently of the application's other job adapters. Workers
must consume the default queue.
The cleanup job in `config/recurring.yml` must run hourly in every deployed
environment; schedule `CloudImportCleanupJob.perform_later` hourly if the
environment does not run the production recurring schedule. The web and
worker processes must share a stable `secret_key_base`. Configure proxy/access
logs not to record OAuth callback query strings.

Credentials are encrypted server-side and expire after 24 hours; they are
cleared earlier when no active import needs them. Imports waiting beyond the
authorization lifetime are failed by the cleanup job. Status and cancellation
are available on the dataset edit page.

## Storage and operations

Box requires S3-backed draft storage. Drive supports S3 or filesystem draft
storage. S3 uploads stream verified ranges through resumable multipart uploads;
configure the bucket to abort incomplete multipart uploads after one day.
Filesystem Drive transfers stage in `<storage.tmpdir>/cloud-imports`, resume
from the last persisted offset, and require the remaining file size plus 10 GB
free. Ensure this directory is private, writable, and shared by workers that
may retry the same import. Insufficient staging space fails the import.
One cloud transfer runs at a time across workers, using a PostgreSQL advisory
lock. Failed and cancelled transfers remove staging data and abort multipart
uploads; operational monitoring should investigate failed jobs or cleanup.

Before expanding the pilot, verify real OAuth consent, picker keyboard and
screen-reader access, cancellation, duplicate filenames, permissions, and
production-like large transfers with disposable data. Automated tests use
mocked provider responses and do not establish live provider behavior.
