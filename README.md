# caravana-action

A GitHub Action that deploys an app to [Caravana](https://github.com/Cosmic-Chimps/caravana), a
self-hosted PaaS on Nomad. Your workflow builds and pushes the image; this step tells Caravana to
run it, waits until the app is healthy, prints the deploy's warnings, and fails the workflow with
Caravana's reason if the deploy fails or is reverted. It can also promote the deployment to another
environment (for example staging to production).

It is a client of Caravana's public HTTP API, written as one shell script (`caravana-deploy.sh`,
curl and jq only), so you can run the same script from other CI systems.

## Quick start

Build and push the image, then deploy the digest that was just pushed:

```yaml
name: Release
on:
  push:
    branches: [main]

jobs:
  deploy:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      packages: write
    steps:
      - uses: actions/checkout@v7

      - uses: docker/login-action@v4
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - id: build
        uses: docker/build-push-action@v7
        with:
          context: .
          push: true
          tags: ghcr.io/${{ github.repository }}:latest

      - uses: Cosmic-Chimps/caravana-action@v1
        with:
          url: https://caravana.example.com
          token: ${{ secrets.CARAVANA_TOKEN }}
          app: web
          image: ghcr.io/${{ github.repository }}@${{ steps.build.outputs.digest }}
```

To build for several platforms, add `docker/setup-buildx-action@v4` before the build step and set
`platforms` on `docker/build-push-action`.

Add `CARAVANA_TOKEN` to the repository's secrets (see the next section). The `app` is the app's ID
in Caravana. An app in project `default`, environment `production` has its bare name as its ID;
any other has `<project>--<environment>--<name>`. Instead of `app` you can give `project`,
`environment` and `name`, and the action works the ID out.

With `image`, only that image changes: the app's other settings (ports, environment, domains,
secrets, memory) stay as stored in Caravana. Without `image`, the stored app is deployed again and
its tags are looked up again.

## Deploy tokens

Give the workflow a token that can deploy one app and nothing else, so a leaked secret cannot reach
your other apps or Caravana's settings.

- In Caravana, open Settings, then API tokens, and create a token with "Only for one app" (the
  project and the app's name), or open the app's Configure page and choose "Create a deploy token
  for this app".
- The token is shown once. Store it as a repository (or environment) secret.
- A deploy token covers that app name in every environment of its project. It can read the app and
  its deployments, deploy it, create it without deploying, and preview and run promotions between
  its environments. Every other request answers 403.
- Deploy tokens arrived in Caravana 0.8.1. On an older Caravana, use a full API token until you
  upgrade.

A full API token works too, but give CI the narrow one.

## First deploy with a definition file

An app that does not exist yet, or was created without services, needs a definition. Commit a
JSON file holding the app, for example `deploy/caravana-app.json`:

```json
{
  "source": {"kind": "image"},
  "services": [
    {
      "name": "web",
      "image": "ghcr.io/acme/web:latest",
      "ports": [{"name": "http", "containerPort": 8080}],
      "domains": [{"host": "web.example.com", "port": "http"}],
      "health": {"path": "/healthz"}
    }
  ]
}
```

Then pass it, together with the image:

```yaml
      - uses: Cosmic-Chimps/caravana-action@v1
        with:
          url: https://caravana.example.com
          token: ${{ secrets.CARAVANA_TOKEN }}
          app: web
          definition: deploy/caravana-app.json
          image: ghcr.io/${{ github.repository }}@${{ steps.build.outputs.digest }}
```

The file is used only when the app is missing or has no definition. After that, the app stored in
Caravana is the truth and the file is ignored (with a notice in the log), so edits you make in the
Caravana console are never overwritten. See Caravana's `api/openapi.yaml` for every field of an app.

## Staging first, then production

Deploy to a staging environment, then promote the same healthy deployment (the same image digests)
to production. Put the promotion in a second job that uses a GitHub environment with required
reviewers, so someone approves it:

```yaml
jobs:
  staging:
    runs-on: ubuntu-latest
    steps:
      # ... build and push as above ...
      - uses: Cosmic-Chimps/caravana-action@v1
        with:
          url: https://caravana.example.com
          token: ${{ secrets.CARAVANA_TOKEN }}
          project: shop
          environment: staging
          name: web
          image: ghcr.io/${{ github.repository }}@${{ steps.build.outputs.digest }}

  production:
    needs: staging
    runs-on: ubuntu-latest
    environment: production   # protection rules and required reviewers go here
    steps:
      - uses: Cosmic-Chimps/caravana-action@v1
        with:
          url: https://caravana.example.com
          token: ${{ secrets.CARAVANA_TOKEN }}
          project: shop
          environment: staging
          name: web
          promote: production
```

The second job gives `promote` and no `image` (and no `definition`), so it deploys nothing: it asks
Caravana to promote the source app's newest healthy deployment to `production`, and waits for that
promotion. Production runs exactly the image digests that staging's deployment pinned. If that
deployment is not healthy, Caravana refuses (for example `deployment_not_healthy`) and the step
fails with its message. The `production` app must already exist in the project. To promote in the
same job right after deploying, add `promote: production` to the staging step instead.

In that case the outputs `deployment-id`, `status` and `job-version` are empty and `promotion-id`
and `promotion-status` are set.

## A static site

A landing page, an exported docs folder or a front end's `dist/` doesn't need an image. Build it in
the workflow and give the folder (or one `.html` file, or a `.zip`) as `site`:

```yaml
name: Site
on:
  push:
    branches: [main]

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7

      - uses: actions/setup-node@v6
        with:
          node-version: 22
          cache: npm

      - run: npm ci
      - run: npm run build

      - uses: Cosmic-Chimps/caravana-action@v1
        with:
          url: https://caravana.example.com
          token: ${{ secrets.CARAVANA_TOKEN }}
          project: shop
          environment: staging
          name: landing
          site: dist
          single-page: true   # a router in the browser takes every path
          site-domain: www.example.com
          promote: production
```

Caravana keeps the site in one of its backup destinations and serves it with Caddy, so the
installation needs a backup destination, and Caravana 0.24 or later. The first upload makes the app,
served at `site-domain` when it is given; later uploads replace the site and keep the app's other
settings. Each upload is a deploy like an image's: it can be rolled back and promoted. At most
50 MB once packed.

A deploy token for the app may upload new versions of the site. Making the app (the first upload)
and changing `single-page` or `site-destination` need an API token with maintain on the app's
place. `site-destination` names the backup destination to keep the site in; left empty, Caravana
picks the one the site already uses, else the project's, else the installation's default.

`site-domain` (Caravana 0.25 or later) is a host name, like `www.example.com`, which Caravana
lowercases. A site that doesn't have that domain gains it, beside its other domains and never in
place of one; a site that has it changes nothing, so the same step can run on every push. Only the
upload that makes the app or adds the domain needs maintain on the app's environment; with a deploy
token, the person who made the token needs it.

When Caravana refuses, the step fails with its message, writes it in the job summary, and adds what
to do:

- `site_refused`: an entry of the site is not allowed (a link, a path that climbs out of the site,
  a file too large). The message names it. Fix it and run again.
- `no_backup_destination`: add a backup destination in Caravana (Settings > Backup storage).
- `site_store_unavailable`: the backup destination didn't take the archive. Check it in Caravana
  and run again.
- `site_archive_missing`: the archive a redeploy or promotion needs is no longer kept (Caravana
  keeps only the newest versions'). Upload the site again with `site`.
- `not_a_site`: the app serves something else than a static site. Use another name.
- `domain_taken`: another app has the host in `site-domain`. Remove it there or choose another.
- `dns_record_exists`: the host is under a DNS zone connected to Caravana, and its record points
  elsewhere. Change or remove the record, or choose another host.
- `not_allowed` for the field `domain`: adding the domain needs maintain on the app's environment,
  and the token's person has less.

## A preview for every pull request

With `preview: true` the action gives each pull request its own environment, `pr-<number>`, and
its own copy of the app in it. The image is the one your CI built for the pull request; Caravana
only runs it. When the pull request closes, the preview is removed.

```yaml
on:
  pull_request:
    types: [opened, synchronize, reopened, closed]

permissions:
  contents: read
  packages: write
  pull-requests: write   # for the comment

jobs:
  preview:
    runs-on: ubuntu-latest
    steps:
      # ... on opened, synchronize and reopened: build and push the image as above ...
      - uses: Cosmic-Chimps/caravana-action@v1
        with:
          url: https://caravana.example.com
          token: ${{ secrets.CARAVANA_TOKEN }}   # a deploy token for shop/web
          preview: true
          project: shop
          name: web
          image: ghcr.io/${{ github.repository }}@${{ steps.build.outputs.digest }}   # not needed on closed
          preview-domain: pr-{pr}-web.example.com
          preview-secrets: |
            DB_PASSWORD=${{ secrets.PREVIEW_DB_PASSWORD }}
```

What it does, for pull request 12:

- **opened, synchronize, reopened.** It opens environment `pr-12` in the project (one that exists is
  fine; Caravana's limit of open previews refuses a new one with `preview_limit`, and the step fails
  with its message). If the preview app `shop--pr-12--web` already exists, it deploys the new image into
  it as stored. Otherwise it copies the app of `preview-from` (default `staging`,
  `shop--staging--web`) and deploys that with these changes: the image on the service; the domain
  `preview-domain` (`{pr}` is the number) on that service, and no other domain; no `backup` and no
  `published` ports; and a value for each plain secret from `preview-secrets` (a preview can't read
  staging's secrets). A secret with no value there ends the step before anything is created, naming
  it; a line for a secret the app doesn't have is a warning. Without `preview-domain` the preview has
  no domain at all. The step waits until the preview is healthy.
- **closed.** It deletes the preview app, then the environment. An environment that still holds
  another app's preview stays (a notice); the other app's own close removes it.
- **The comment.** The pull request gets one comment per app, found by a marker and edited on every
  push: the address, the status, the commit and, when there is a domain, a reminder that Caravana
  may ask for the project's preview password (user `team`). On close it says "Preview closed and
  removed." A refused comment call is a warning, not a failure. `github-token` needs
  `pull-requests: write`; set it empty for no comment.
- **Forks.** GitHub gives pull requests from forks no secrets, so there is no token and no preview:
  the step ends with a notice and succeeds.
- Other pull request actions (`labeled` and so on) end with a notice and succeed.

With `preview: true`, `project` and `name` are required, `image` is required except on `closed`, and
`app`, `environment`, `promote` and `definition` are refused. `service` says which service gets the
image and the domain when the app has several. `wait` must be `true`.

A deploy token for `shop`/`web` is enough: Caravana lets it open and close preview environments
(`pr-<number>`) of its own project and delete its own app there, and nothing else. Needs a Caravana
with previews (API 0.54).

## Inputs

| Input | Required | Default | What it does |
| --- | --- | --- | --- |
| `url` | yes | | Your Caravana address, for example `https://caravana.example.com`. |
| `token` | yes | | An API token or a deploy token (`cvat_...`). Use a secret. |
| `app` | one of | | The app ID. |
| `project`, `environment`, `name` | one of | | The app's place, instead of `app`. All three are needed. |
| `image` | no | | The image to deploy, best pinned by digest. Without it, the stored app is deployed again. |
| `service` | no | | Which service gets the image. Needed when the app has more than one. |
| `definition` | no | | Path to a JSON file holding the app. Used when the app is missing or has no definition. |
| `site` | no | | A static site to upload instead of an image: an `.html` file, a `.zip`, a `.tar.gz`, or a folder (packed into a tar.gz). See [A static site](#a-static-site). Refuses `image`, `definition` and `preview`. |
| `single-page` | no | | With `site`: `true` serves `/index.html` for every path the site has no file for, `false` turns that off. Empty keeps the app's choice. |
| `site-destination` | no | | With `site`: the name of the Caravana backup destination to keep the site in. Empty lets Caravana choose: the one the site already uses, else the project's, else the installation's default. Changing it needs a token with maintain, not a deploy token. |
| `site-domain` | no | | With `site`: a host the site is served at, like `www.example.com`. A new site is made with it; a site that doesn't have it yet gains it, beside its other domains; one it has changes nothing. Needs Caravana 0.25 or later, and a token whose person has maintain on the app's environment when the domain is added. |
| `wait` | no | `true` | Wait for the deployment to end. `false` prints the deployment ID and finishes. |
| `timeout` | no | `600` | Seconds to wait for a deployment (and again for a promotion). Caravana carries on after a timeout. |
| `promote` | no | | An environment of the app's project to promote to. With `image` or `definition`, the deployment is made first and promoted once healthy; alone, nothing is deployed and the newest healthy deployment is promoted. Needs `wait: true`. |
| `fail-on-superseded` | no | `false` | Fail the step when a newer deploy replaced this one. Caravana's newest deploy wins, so by default the older step passes. |
| `preview` | no | `false` | `true` gives the pull request its own preview (see [A preview for every pull request](#a-preview-for-every-pull-request)). Needs `project` and `name`; refuses `app`, `environment`, `promote` and `definition`. |
| `preview-from` | no | `staging` | The environment whose app is copied into a new preview. |
| `preview-domain` | no | | The preview's host, with `{pr}` for the pull request number: `pr-{pr}-web.example.com`. Empty: the preview has no domain. |
| `preview-secrets` | no | | Lines `NAME=value`: the values of the copied app's plain secrets. Each value is masked in the log. |
| `github-token` | no | the workflow's token | For the pull request comment. Empty: no comment. |

What happens, in order: the action reads the app; with only `promote` it goes straight to the promotion. Otherwise it sends the deploy (a new definition, the stored
app with the new image and `If-Match` so a concurrent edit is not overwritten, or an empty body to
redeploy); follows the deployment every 5 seconds until it is `healthy`, `failed`, `reverted` or
`superseded`; then promotes if asked. If the app changed between the read and the deploy (412
`app_changed`), it reads again and retries once.

## Outputs

| Output | What it holds |
| --- | --- |
| `app-id` | The app ID the step deployed. |
| `deployment-id` | The deployment's ID. |
| `job-version` | The Nomad job version of the deployment. |
| `status` | `healthy`, `failed`, `reverted`, `superseded`, or the last status seen when waiting stopped. |
| `promotion-id` | The promotion's deployment ID, when `promote` is set. |
| `promotion-status` | The promotion's final status, when `promote` is set. |
| `mode` | What the step did: `define` (the app got its definition from `definition`), `replace-image`, `redeploy` (as stored), `promote-only`, or in preview mode `preview` or `preview-closed`. The job summary says it too. |
| `preview-environment` | The preview's environment, `pr-<number>`, in preview mode. |
| `preview-url` | The preview's address (`https://<host>`) in preview mode; empty without a domain. |

The step also writes a table to the job summary (status, deployment, job version, image digests,
commit), prints Caravana's warnings as `::warning::` lines, and reports failures as `::error::` lines
naming the input to check or Caravana's `code: message`.

## What it sends

Each deploy and promotion carries where it came from, so Caravana can show "from CI: abc1234 on
main by ana" in the app's history and in notifications. Each header is sent only when its source
is set and valid; none is required.

| Header | Value |
| --- | --- |
| `Caravana-Origin-Commit` | `GITHUB_SHA` |
| `Caravana-Origin-Ref` | `GITHUB_REF`, for example `refs/heads/main`; in preview mode `refs/heads/GITHUB_HEAD_REF`, the pull request's branch |
| `Caravana-Origin-Actor` | `GITHUB_ACTOR` |
| `Caravana-Origin-Run` | `GITHUB_SERVER_URL/GITHUB_REPOSITORY/actions/runs/GITHUB_RUN_ID` (https only) |
| `Caravana-Origin-Repository` | `GITHUB_REPOSITORY` |

Nothing else about your repository or workflow is sent.

## Security notes

- The token is masked in the log (`::add-mask::`) before anything else runs, and is never printed.
- The token reaches curl on its standard input, as a config line, so it never appears on a command
  line or in a process list. It goes only to the `url` you gave: a `Location` header naming another
  host is not followed with the token.
- A token containing characters a Caravana token never has (quotes, spaces, line breaks) is
  refused, so it cannot alter curl's configuration.
- Use `pull_request`, not `pull_request_target`, for previews of pull requests from forks you don't
  trust: `pull_request_target` runs with your secrets, so building and previewing a fork's code there
  hands it your tokens.
- In preview mode the GitHub token and every value of `preview-secrets` are masked too. The GitHub token
  goes to curl on standard input like the Caravana token, and only to `GITHUB_API_URL` (a next page of
  comments on another host is not followed). The values reach Caravana in the deploy request and
  nowhere else: not a command line, the outputs, the job summary or the comment.
- Use `https://`. A plain `http://` address (other than localhost) works but prints a warning.
- Use a deploy token for one app, not a full API token.
- Pin the action to a commit SHA if you want to review updates, for example
  `Cosmic-Chimps/caravana-action@<sha>` instead of `@v1`.

## Requirements

- Caravana 0.7.0 or later (API 0.17, which says whether an app is defined yet). Deploying and
  promoting work there with a full API token.
- Caravana 0.8.1 or later (API 0.19) for deploy tokens (a token for one app) and for the deploy's
  origin (commit, ref, actor, run) being recorded and shown; an older Caravana ignores the
  origin headers.
- Caravana with previews (API 0.54) for `preview: true`.
- Caravana 0.24.0 or later (API 0.75) and a backup destination for `site`.
- Caravana 0.25.0 or later (API 0.78) for `site-domain`.
- A runner with bash, curl and jq. GitHub-hosted Linux and macOS runners have all three.

## Development

```sh
bash test/run.sh        # runs the script against test/fake_caravana.py (Python 3, standard library only)
shellcheck caravana-deploy.sh test/run.sh
```

### Releasing

A release is made from GitHub: Actions › Release › Run workflow, on `main`, with the version (for
example `1.4.0`). Once CI passes, the workflow creates the tag `v1.4.0` on main's commit and its
GitHub Release (notes generated by GitHub), and moves `v1` to it. Don't create or push tags by
hand.

A version older than the newest release of its major is refused. Running an existing version again
makes no new tag; it only creates its release if missing and makes sure `v1` points at the newest
1.x.y. A breaking change means `2.0.0`, which starts `v2` and leaves `v1` alone.

The workflow doesn't update the Marketplace listing. If the action is published there, that is a
manual tick when editing the release.

## License

MIT. See `LICENSE`.
