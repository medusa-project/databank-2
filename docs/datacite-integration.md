# Illinois Data Bank integration with DataCite

Illinois Data Bank registers DOIs with DataCite, providing metadata to support finding datasets and associated resources.

Illinois Data Bank has a dedicated prefix range, and manages DOIs within that range.

## Configuration

DataCite settings are loaded through `IdbConfig` under the `doi` key.

Environment variables:

- `DATACITE_API_BASE_URL`
- `DATACITE_USERNAME`
- `DATACITE_PASSWORD`
- `DATACITE_STRICT` (`true` or `false`, default `false`)

Environment-specific behavior in this app:

- `development` / `test`: values come from environment variables.
- `demo` / `production`: credentials are preferred, with environment variable fallback.

Credentials keys used in `demo` and `production`:

- `datacite.api_base_url` (or `datacite.endpoint` as fallback)
- `datacite.username`
- `datacite.password`
- `datacite.strict`

Related application URL setting:

- `app.url` (used to build the dataset URL sent to DataCite)

## Usage in the Publish Flow

DOI minting and DataCite registration happen during dataset publish.

Implementation path:

- `DatasetsController#publish` calls `Doi::IdentifierService#mint_for_publish!`.
- If the dataset already has an identifier, that identifier is reused and its DataCite record is created or updated.
- If no identifier exists, a DOI is generated using `Dataset#generate_doi`.
- DataCite registration is attempted only when all three values are present:
  - `doi.api_base_url`
  - `doi.username`
  - `doi.password`

If DataCite is not configured:

- publish continues,
- generated DOI is used locally,
- no registration request is sent.

If DataCite is configured and registration fails:

- with `doi.strict=true`: publish raises and fails.
- with `doi.strict=false`: warning is logged, publish continues with generated DOI.

Note on draft workflow:

- `DatasetsController#request_review` may set an identifier for drafts when blank.
- DataCite registration still occurs only in `publish`, not in `request_review`.

## DataCite Request Payload

The app sends JSON:API requests to:

- `POST {doi.api_base_url}/dois` for a new identifier.
- `PUT {doi.api_base_url}/dois/{doi}` for an existing identifier.

Headers:

- `Content-Type: application/vnd.api+json`
- Basic auth using `doi.username` and `doi.password`

Payload fields currently sent:

- `doi`: generated or existing DOI
- `event`: `publish` or `register` when a state transition is needed
- `url`: `{app.url}/datasets/{dataset.key}`
- `titles[0].title`: dataset title
- `publisher`: dataset publisher, defaulting to `Illinois Data Bank`
- `publicationYear`: release year, published year, or current year, in that order
- `types.resourceTypeGeneral`: `Dataset`
- creators, contacts, related identifiers, keywords, license, descriptions, funding, release date, and version where available

The JSON payload follows DataCite's current schema; the app does not select an XML schema version. Metadata embargoes are registered with placeholder metadata. Metadata suppression replaces descriptive fields with redacted values; permanent suppression also hides a findable DOI. Unsuppression restores the dataset metadata.

When a dataset with a metadata embargo is published, a job is scheduled for its release date. Changing that date schedules another check; each job rechecks the current embargo and hold state before updating DataCite. Previously published embargoed datasets need their own release jobs scheduled when deploying this feature. Job execution requires the Solid Queue worker and configured DataCite credentials.

## Operational Notes

- Registration is synchronous in the web request path for publish.
- A successful publish also queues ingest and Globus jobs, but DOI registration is handled before those jobs are queued.
- Response status outside 2xx from DataCite is treated as a failure.

## Verification and Troubleshooting

Quick checks:

1. Confirm config is present in the target environment (`doi.api_base_url`, `doi.username`, `doi.password`).
2. Confirm `app.url` points to the externally reachable dataset URL base.
3. Publish a dataset and verify:
   - identifier assigned in app,
   - expected strict/non-strict behavior on DataCite errors.

Common failure modes:

- Missing DataCite credentials: registration skipped.
- Incorrect API base URL: request failures or 404/401 responses.
- Invalid credentials: 401/403 from DataCite.
- Strict mode enabled with DataCite outage: publish fails fast.

## Offline Tests

Run the DOI service specs without making requests to DataCite:

```sh
RAILS_ENV=test bundle exec rspec spec/services/doi
```

The client specs replace `Net::HTTP.start` with an HTTP double and check request
methods, paths, authentication, JSON:API payloads, HTTP errors, and timeouts.
Identifier and suppression service specs use a verifying DataCite client double
and prohibit `Net::HTTP.start`, so configured registration, strict/non-strict
failures, and metadata hide/republish behavior are tested without network calls
or real credentials.

Request contracts follow the DataCite guides for
[creating DOIs](https://support.datacite.org/docs/api-create-dois) and
[updating DOIs](https://support.datacite.org/docs/updating-metadata-with-the-rest-api).
These offline tests verify the application's current payloads, not acceptance by
the live API.

## Manual Verification

Confirm the demo system uses the DataCite test environment, then inspect the DOI's metadata and state in Fabrica after publication, suppression, and restoration.
