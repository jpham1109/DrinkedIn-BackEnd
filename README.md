# Kinpour — API

> Every order is a good order.

Kinpour is a cocktail discovery app and personal recipe library built around
an editorially curated catalog. Visitors browse cocktails and cocktail
families; members save the drinks they like and follow the bartenders and
creators behind them.

Kinpour is in active development ahead of its first public launch. It is not
publicly launched yet.

This repository holds the Rails JSON API. The React web client lives in the
companion repository,
[DrinkedIn-FrontEnd](https://github.com/jpham1109/DrinkedIn-FrontEnd). The
repository and some internal identifiers, such as database names, still carry
the project's earlier name, DrinkedIn.

## Features

**Implemented**

- A cocktail catalog organised into cocktail families (categories), with
  creator attribution: a linked Kinpour member, an external name, or
  explicitly unknown.
- A publication lifecycle. Cocktails are drafts until an editor publishes
  them, and only published cocktails are public.
- Editor-only catalog management: create, update, publish, unpublish and
  delete.
- Accounts with session authentication: sign up, log in, log out, view and
  update your own account.
- Likes on published cocktails, and follows between members.
- Cocktail images and member avatars. Uploads are validated, resized in a
  background job, and served according to who is allowed to see them.

**Planned / in progress**

- Web-client editorial tools; see the frontend repository.
- A mobile client. The API keeps a bearer-token (JWT) authentication path for
  it, alongside the web session.

## Tech stack

| Area | Technology |
| --- | --- |
| Language and framework | Ruby 3.3.0, Rails 7.0 (API-only) |
| Database | PostgreSQL (14.2 in local Docker Compose) |
| Background jobs | GoodJob, running in a separate worker process |
| File storage | Active Storage: local disk in development, AWS S3 in production |
| Image processing | libvips through `image_processing` and `ruby-vips` |
| Serialisation | Active Model Serializers |
| Authentication | Cookie sessions with CSRF protection; `bcrypt` passwords; JWT reserved for a future mobile client |
| Quality | RSpec, FactoryBot, RuboCop, Brakeman |
| Local environment | Docker Compose |
| Hosting | Render |

## Architecture

```
app/
├── controllers/
│   ├── concerns/
│   │   ├── authenticates_request.rb   current_user, require_login, require_editor
│   │   ├── api_responses.rb           { data: … } / { error: … } JSON envelope
│   │   ├── cocktail_lookup.rb         Lookup plus "published, or viewer is an editor"
│   │   ├── image_delivery.rb          Private image delivery
│   │   └── editor_cache_control.rb    no-store responses for editors
│   ├── cocktails/images_controller.rb, users/avatars_controller.rb
│   └── sessions, users, cocktails, categories, likes, follows, csrf_tokens, health, …
├── models/          User, Cocktail, Category, Like, Follow, … plus image attachment rules
├── serializers/     Public, account-only and nested JSON shapes
└── jobs/            ProcessImageVariantJob
config/              Routes, environments, CORS, session store, Active Storage services
db/                  schema.rb, migrations, idempotent seeds.rb
lib/                 Development sample-data task and its safety guard, storage health task
spec/                Request, model, job and lib specs
bin/                 docker-entrypoint, wait-for-migrations
```

Every response uses the same JSON envelope: `{ "data": … }` on success and
`{ "errors": [ { "code", "message", "field"? } ] }` on failure. The main routes, from
[`config/routes.rb`](config/routes.rb):

| Area | Routes |
| --- | --- |
| Session | `GET /csrf_token`, `POST /signup`, `POST /login`, `DELETE /logout`, `GET /me`, `PATCH /me`, `DELETE /me` |
| Catalog | `GET /cocktails`, `GET /cocktails/:id`, and `GET /categories` plus `GET /categories/:id` |
| Editorial | `POST /cocktails`, `PATCH`/`DELETE /cocktails/:id`, `POST /cocktails/:id/publish`, `POST /cocktails/:id/unpublish` |
| Social | `GET`/`POST /likes`, `DELETE /likes/:id`; `POST /follows`, `DELETE /follows/:id` |
| Media | `GET /cocktails/:id/image[/original]`, `GET /users/:id/avatar[/original]` |
| Health | `GET /up` |

The repository also contains older bar, workplace and favourite resources
that the current web client doesn't use.

### Authentication and CSRF

- The web client authenticates with an HttpOnly Rails cookie session.
  `reset_session` runs on login, signup and logout, so each one starts a fresh
  session and a new CSRF secret.
- Every state-changing request must carry a token from `GET /csrf_token` in
  the `X-CSRF-Token` header. A missing or invalid token gets a 422
  `csrf_invalid` response. If the requester also isn't logged in, it gets a
  401 `authentication_required` instead.
- CORS allows one origin, `CLIENT_URL`, with credentials.
- The session cookie is `SameSite=Lax` in development. In production, where
  the web client and the API are on different sites, it is
  `SameSite=None; Secure`.
- A bearer-token (JWT) path also exists for a future mobile client. Requests
  that authenticate this way skip the CSRF check, because they carry no
  cookie.

### Authorization and publication

- `require_login` protects member actions, and `require_editor` protects
  catalog management. `editor` is a server-controlled flag that the API never
  accepts as a request parameter.
- A cocktail is a **draft** until it has `published_at`. Only editors can see
  drafts.
  - Non-editors get a 404 for a draft, not a 403, so its existence isn't
    revealed.
  - Drafts are left out of lists and nested associations (a member's
    cocktails and likes) for non-editors.
  - Responses that include drafts are marked `Cache-Control: private,
    no-store`.
- Publishing is checked by model validations. A published cocktail must have
  a complete recipe and exactly one form of creator attribution.
- A published cocktail can't be deleted; it has to be unpublished first. A
  cocktail with likes can't be deleted either.
- Publish, unpublish, update and delete each run under a row lock, so two
  requests can't race.
- Only published cocktails can be liked. Only members who submitted or are
  credited with a published cocktail can be followed.

### Media delivery

- Uploads must be JPEG, PNG or WebP, and smaller than 5 MB.
- After upload, `ProcessImageVariantJob` builds a resized WebP variant on the
  worker.
- Images are always requested through the API's own routes, which apply the
  same visibility rules as the record they belong to:
  - a draft cocktail's image is visible only to editors
  - a member's avatar is visible only when they have published work, or to
    themselves, to editors and to the people they follow
- Image responses are `private, no-store`.
  - **Development:** the API streams files from local disk.
  - **Production:** it redirects to a short-lived signed URL for the private
    S3 object.

## Local development

Local development runs entirely in Docker Compose, using
[`docker-compose.yml`](docker-compose.yml) and the
[`Dockerfile`](Dockerfile). You don't need Ruby, PostgreSQL or libvips on
your machine.

| Service | Purpose | Host port |
| --- | --- | --- |
| `web` | Rails server | `3010` (container port 3000) |
| `worker` | `bundle exec good_job start` (image processing) | — |
| `db` | PostgreSQL 14.2 | `5432` |

### Prerequisites

- Docker Desktop, or another Docker Engine with Compose v2.
- Host ports 3010 and 5432 free. Stop any local PostgreSQL that is using
  5432.
- For the full test suite, the development `config/master.key`; see
  [Rails credentials](#rails-credentials).

### 1. Configure the environment

```sh
git clone https://github.com/jpham1109/DrinkedIn-BackEnd.git
cd DrinkedIn-BackEnd
cp .env.example .env
```

The defaults in [`.env.example`](.env.example) work locally as they are:

| Variable | Local default | Purpose |
| --- | --- | --- |
| `POSTGRES_HOST`, `POSTGRES_DB`, `POSTGRES_USER`, `POSTGRES_PASSWORD` | `db`, `DrinkedIn_BackEnd_development`, `postgres`, `postgres` | Local database (used by both Compose and Rails) |
| `RAILS_MASTER_KEY` | empty | Only needed if `config/master.key` isn't present |
| `HOST_URL` | `localhost:3010` | Host used to build absolute image URLs |
| `CLIENT_URL` | `http://localhost:3030` | The web client's origin, for CORS |
| `AWS_*` | empty | Production S3 only. Development stores files on local disk |

### 2. Start the stack

```sh
docker compose up --build
```

When the `web` container starts the Rails server, its entrypoint
([`bin/docker-entrypoint`](bin/docker-entrypoint)) runs `db:create` and
`db:prepare`. This creates the development and test databases and applies
migrations. Check that it's up:

```sh
curl http://localhost:3010/up   # {"data":{"status":"ok"}}
```

The `worker` service runs GoodJob and must be running for image uploads to
be processed. Development uses the same GoodJob adapter as production, in
`external` mode, so jobs never run inside the web process.

### 3. Seed reference data

```sh
docker compose exec web bin/rails db:seed
```

[`db/seeds.rb`](db/seeds.rb) creates only the foundational reference data,
the cocktail families (categories), with `find_or_create_by!`. It never
deletes or overwrites anything and is safe to run repeatedly; production runs
it on every deploy.

### 4. Optional: load sample data (destructive)

For a populated catalog with sample members, published cocktails, images and
one editor account:

```sh
docker compose exec -e CONFIRM_RESET=yes web bin/rails dev:reset_sample_data
```

> **Warning:** this **deletes every user, cocktail, like and follow** in your
> development database, then loads the sample set. Only use it on a database
> whose contents you don't need.

The task refuses to run unless all four guards in
[`lib/dev_sample_data_guard.rb`](lib/dev_sample_data_guard.rb) pass:

1. the environment is `development`
2. the resolved database, host and port match an allowlist
3. the live connection's server port matches
4. `CONFIRM_RESET=yes` is set

The sample accounts are defined in
[`lib/tasks/dev_sample_data.rake`](lib/tasks/dev_sample_data.rake).

To check Active Storage health afterwards (missing blob files and variant
records):

```sh
docker compose exec web bin/rails storage:verify
```

### Rails credentials

[`config/credentials.yml.enc`](config/credentials.yml.enc) is committed, but
the key that decrypts it, `config/master.key`, is git-ignored and not part of
a clone. It holds the signing key for the bearer-token (JWT) path.

- **Without it,** the API boots and the web client's whole session-based
  flow works, but the bearer-token code path and the specs that use it fail.
- **To run the full test suite,** get the development key from the
  maintainer and save it as `config/master.key`, or pass it as
  `RAILS_MASTER_KEY` in `.env`.
- **Production** uses its own key, set as a secret on the hosting platform.

Never commit a key.

## Tests and code quality

Run everything inside the `web` container:

```sh
docker compose exec web bundle exec rspec       # test suite
docker compose exec web bundle exec rubocop     # style and lint
docker compose exec web bundle exec brakeman    # security static analysis
```

- **RSpec** uses the `DrinkedIn_BackEnd_test` database, which the entrypoint
  creates. `maintain_test_schema!` keeps it up to date, and each example runs
  in a transaction.
- **Brakeman** reads its reviewed exceptions from
  [`config/brakeman.ignore`](config/brakeman.ignore).
- **RuboCop** currently reports offenses that already exist on `main`. New
  code shouldn't add to them.

## Deployment (Render)

[`render.yaml`](render.yaml) is a Render Blueprint with three resources:

| Resource | Type | Role |
| --- | --- | --- |
| API | Web Service (Docker) | Runs Puma. Health check `GET /up`, which also checks the database |
| Worker | Background Worker (same image) | Runs [`bin/wait-for-migrations`](bin/wait-for-migrations), then `good_job start` |
| Database | Managed PostgreSQL | Provides `DATABASE_URL` to both services |

**Migrations have a single owner, the web service.** Its pre-deploy command,
`bundle exec rails db:prepare && bundle exec rails db:seed`, runs once per
release before new instances take traffic.

- The entrypoint detects Render (`RENDER` is set) and skips its own
  `db:prepare` there.
- The worker never migrates. It waits until there are no pending migrations,
  giving up after about five minutes, so it can't race the web service on a
  first deploy.

**Configuration on Render:**

- Set `RAILS_ENV` and `RACK_ENV` to `production`, and `RAILS_LOG_TO_STDOUT`.
- Set these as secret dashboard values, never in the repository:
  `RAILS_MASTER_KEY`, `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and
  `AWS_BUCKET`. Set `AWS_REGION` too.
- `HOST_URL` (the API's own host) is required at boot.
- `CLIENT_URL` must be exactly the deployed web client's origin.

**Deploy order:** deploy the API first. The web client compiles the API's URL
into its build.

## Related repositories

- **Web client:**
  [DrinkedIn-FrontEnd](https://github.com/jpham1109/DrinkedIn-FrontEnd).
  React 17, Redux Toolkit and RTK Query, Tailwind CSS v4.
