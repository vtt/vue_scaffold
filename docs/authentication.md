# Authentication

Sessions, password reset, API tokens, single sign-on, sign-in pages for an app's own pages, and apps that already have users. Back to the [README](../README.md).

## Authentication

Who may sign in, and how: the gem's users, sessions and sign-in, single
sign-on ([below](#single-sign-on)), and API tokens for an app's API. What
a signed-in user may then do is [Authorization](authorization.md#authorization).

- **Login:** the scaffold's login dialog posts to `/admin/sessions` (under
  the mount path); an app's own pages use the [sign-in pages](#sign-in-pages-for-the-apps-own-pages).
  Signing in gives the browser a new session (no session fixation); the
  old session's sockets reconnect with it. Passwords are stored with `has_secure_password` (bcrypt). Repeated
  failures lock the account for a while (`session_lockout_attempts`,
  `session_lockout_expiry`). A login nobody has locks the same way, after
  the same failures, and so does a user without a password (single sign-on
  only), so neither the answer, its timing nor the lockout tells which
  logins exist (counted in `Rails.cache`, by the name's digest). Immutable
  users are the exception (below): they lock by IP address, so from a
  second address an immutable login answers where an unknown one stays
  locked.
- **The profile** (the navbar's name) is the user's own record, shown and
  saved by its own command (`GET`/`PUT <mount path>/users/profile`, always
  the signed-in user's record, never another's). Nobody changes their own
  Login, Enabled, Immutable or Force password change, by any path: the
  profile, the Users screen, a batch, an import or an audit restore (site
  admins included: those are for someone else to set; a site admin may
  still untick their own Admin, unless they are the last site admin: the
  last one is never unticked, disabled, made immutable or deleted, not even
  by an import). Their own password changes on the profile only, and a new
  one (any text, spaces too) needs the current one (wrong ones count
  towards the lockout, as at sign-in), so someone at an unlocked screen
  can't lock the user out; a user without one (single sign-on only) sets
  one after [Confirm it's you](#confirm-its-you). Forgotten, it's *Reset
  your password* (or a site admin or group manager sets one: they're never
  asked for it).
- <a id="confirm-its-you"></a>**Confirm it's you.** Connecting a single
  sign-on account, and a first password, need a sign-in or a confirmation
  in the last 10 minutes. Otherwise the open dialog asks, in place of the
  form (which keeps what was typed): a user with a password, the password
  (only that: the stronger check); a user without one, a sign-in through an
  account they connected before, which asks the provider for a fresh
  sign-in (`prompt=login`, `max_age=0`; a sign-in at the provider older
  than the attempt, by its `auth_time`, confirms nothing, and so does any
  other account). Nobody is signed out; the session stays as it is (`POST
  <mount path>/sessions/confirm`; a wrong password counts towards the
  lockout, a right one clears the count). The links that start a connect
  or a confirmation carry a token of the session's own, so a link from
  another site can't start or chain them. Not while simulating, nor for
  immutable users.
- **Password rules:** a new password has at least
  `session_password_minimum_length` characters (8) and, by
  `session_password_complexity`: `0` nothing more, `1` letters and digits
  (the default), `2` upper and lower case letters and digits, `3` those and
  a symbol. Only spaces is never a password. The rules hold for whoever
  sets one, site admins included (not for seeds or the console, which run
  without a user), and the forms that ask for one say them.
- **A new password signs the user out elsewhere.** Changing their own
  password ends the user's other sessions (this one stays); a password set
  by someone else (an admin, a group manager) ends all of them.
- **Password reset:** after a failed login the dialog offers "Reset your
  password". The user gives their login and email, and a token is emailed
  (valid `session_reset_password_expiry` minutes; turned off with
  `session_reset_password_enabled`). Entering it lets them set
  a new password, which signs them in, signs them out of every other
  session, and emails a notice. A token guessed
  wrong `session_lockout_attempts` times stops working; a new one can be
  asked for after `session_lockout_expiry`.
  An IP address that types a login and email that don't belong together
  `session_lockout_attempts` times gets no more resets (429, "Too many
  attempts") until `session_lockout_expiry` has passed, so someone who knows
  a login can't try email after email. The counts are kept in `Rails.cache`:
  give production a cache shared by its processes (Solid Cache, Redis) for
  one count per address across them; with the null store, each process
  counts on its own.
- **One-time passwords (TOTP):** while setting a new password (a reset, or a
  change an admin forced), a user can turn on one-time passwords. They scan
  the QR code with an authenticator app and type a code from it, which proves
  the app is set up before it's required. The secret is made on the server.
  The app files it under the site's title (`site_title`), with the
  environment added outside production ("Postgrid (staging)",
  `VueScaffold.otp_issuer`), so a staging account never looks like the real one.
  From then on, logging in asks for a code after the password. Each code
  works once, and wrong codes count towards the lockout. A password reset
  also asks for a code, so access to the user's email alone isn't enough,
  and it can't replace the secret. A user who lost their phone asks an admin
  to tick *Force password change* on the Users screen, which clears the
  one-time password; they set a new password (and can turn one-time
  passwords on again) at their next login.
  `session_mfa_required` makes them required: `0` nobody (the default), `1`
  site admins, `2` also group managers and group admins, `3` every user.
  Immutable users are never asked (shared accounts keep none). A user it
  covers who has none sets one up at their next sign-in, wherever it
  happens: the dialog, the sign-in pages, after a single sign-on (unless
  the provider reports a second factor of its own, `amr`), or while
  setting a new password, where it can't be skipped. The secret offered at
  sign-in is that session's own (someone else holding the password sees
  another, and can't have the user enroll theirs), and turning a one-time
  password on emails the user.
- **Single sign-on:** any OpenID Connect provider, configured in a few
  lines. See [Single sign-on](#single-sign-on).
- **Immutable users:** service accounts (a kiosk, a shared screen) that only
  site admins see and change. A site admin ticks **Immutable** on the Users
  screen (the field shows only to site admins); the list shows their logins
  in red, and site admins' in blue (no Admin or Immutable columns: both are
  in the search's further options). An immutable user is never a
  site admin: ticking Immutable unticks and disables Admin (and Force
  password change: they change and reset no password of their own; only
  site admins set it), and a save with both is refused. Other users don't see them,
  in Users, Memberships or Sessions, and can't edit, delete or add them to
  groups; only site admins put them in groups. In their groups they hold
  what the groups grant, like any user, but they have no access to the
  platform's own screens (Users, their own record included, so no profile;
  Groups, Memberships, Permissions, Sessions): the navbar shows their name,
  which opens no profile. They have no preferences: the theme, language and
  list layouts they choose last only for the session (each sign-in starts
  from the site's). They sign in with their password only, never with
  single sign-on (no account connects to them, by email or an app's
  `sso_user`), and their password follows none of
  `session_password_complexity` and its minimum length (never all spaces,
  though). They
  can't reset their password, and their sessions never time out, expire
  or lock. Wrong passwords never lock their account either (an attacker
  could lock a kiosk out): they count against the IP address that typed
  them, which gets no more tries at immutable users for
  `session_lockout_expiry` after `session_lockout_attempts` of them.
  Nobody connects a single sign-on account to them.
- **Sessions:** each login is a `Session` record, listed on the Sessions
  screen. Everyone sees and logs out their own sessions, on every device.
  Others' sessions show as their users do on the Users screen: group
  managers and admins see everyone's but immutable users', members those of
  the users of their groups. Group managers and admins also log out the
  sessions of the users they may edit. Visitors' sessions, and logging out
  anyone, are site admins'.
  Logging out, deleting a session or disabling a user closes that
  user's open WebSockets immediately. Idle sessions time out.
  `VueScaffold::SessionsCleanupJob` deletes sessions not written for longer
  than `session_expiry` (immutable users' stay). Run it daily: Skiplock
  schedules it by its `CRON` (with replication, once for the cluster
  instead: `vs_cluster_cron`); with another scheduler, enqueue it daily or
  run `bin/rails vue_scaffold:sessions:cleanup`.
- **API tokens:** a user's API token is reset from the Users screen (Security
  menu; shown once). The app's API signs requests in with it by including
  `VueScaffold::ApiAuthentication`:

  ```ruby
  class Api::V1::BaseController < ActionController::API
    include VueScaffold::ApiAuthentication

    def index
      render json: Project.authorized_query(current_api_user).pluck(:name)
    end
  end
  ```

  Each request sends `Token-Login` and `Token-Key` headers, and optionally
  `Token-Operator` (who uses the token: the audit trail shows
  `login (operator)` with the API path). `current_api_user` is the user.
  Wrong tokens are audited ("Wrong API token") and, after
  `session_lockout_attempts` of them, lock the login for API use (not for
  signing in on the site) for `session_lockout_expiry`. Refused requests
  answer 403.
- **Emails:** login, password reset and password change notices are sent
  through `config.parent_mailer`; so are a sign-in method connected or
  removed (a one-time password turned on among them), and an email changed
  (to the address it had: resets now go to the new one, by whoever changed
  it).

The settings these use (lockout, timeouts, password length, password reset)
are on the Configurations screen: see [Settings](reference.md#settings-the-configurations-screen).

---

## Sign-in pages for the app's own pages

The scaffold's screens sign in with their dialog, in front of the screen,
which stays where it was. An app's own pages (plain controllers and views)
have no dialog: they require a signed-in user with one line, and the gem's
sign-in pages (plain HTML, no Vue) send the user back once signed in.

```ruby
class ApplicationController < ActionController::Base
  include VueScaffold::RequestContext
  include VueScaffold::OriginCheck
  include VueScaffold::Authentication   # every action from here on needs a signed-in user
end

class PagesController < ApplicationController
  allow_unauthenticated_access only: %i[home about]   # these are open to anyone
end
```

- **Not signed in** (or the session idled out): a page goes to the sign-in
  page, then back to it; a form sent goes there too, then back to the page
  it came from (the form is not sent again); JSON and XHR requests get 401.
  Only a path of this site is ever gone back to.
- **In views:** `current_user` (a `VueScaffold::User`) and `signed_in?`.
  Sign-in and sign-out links:

  ```erb
  <% if signed_in? %>
    <%= button_to 'Sign out', vue_scaffold_logout_path(return_to: request.path), method: :delete %>
  <% else %>
    <%= link_to 'Sign in', vue_scaffold_login_path(return_to: request.path) %>
  <% end %>
  ```

- **The pages**, under the mount path (`/admin/login`, ...), with the login
  dialog's rules (lockout, one-time passwords, login notices, the audit
  trail): sign in; the one-time password, for users who have one; a new
  password an admin forced (with one-time password setup, its QR code made
  on the server); a password reset (the token emailed, then a new password);
  single sign-on, when set up (the whole page goes to the provider and back);
  and sign-out (`POST` or `DELETE /admin/logout`, `?return_to=` a path).
- **Where they live:** `config.login_path`. By default (nil) the pages are
  under the mount path, as above. A path of the app's own puts them there:

  ```ruby
  VueScaffold.config.login_path = '/login'   # /login, /login/code, /login/password, /login/reset, /login/remember, ...
  ```

  Their route names stay (`vue_scaffold_login_path`, ...), so the redirect
  when not signed in, password-reset emails and every link follow. Sign-out
  (`/admin/logout`), the JSON endpoints and the single sign-on return address
  (`/admin/sessions/authorize`) stay under the mount path: providers keep the
  address they were registered with. It must be a path of the site
  (`ArgumentError` when the routes are drawn otherwise).
- **After signing in** with no page to go back to: `config.after_login_path`
  (a path, or a proc called with the controller; `/` by default).
- **The scaffold's screens are unchanged**: the gem's own controllers never
  send to the sign-in pages, even when they inherit the app's
  `ApplicationController`, and neither does a controller that includes
  `VueScaffold::Controller` (an app's scaffold HTTP routes check each
  model's permissions themselves).

### Making the pages look like the app

From least to most:

- **The site's color theme** (`site_theme`): the pages take it by default.
- **The site's icon** (`site_icon` setting, else `config.favicon`): the
  pages' tab icon. With neither, browsers ask for `/favicon.ico`.
- **The site's logo** (`site_logo` setting, else `config.logo`): at the top
  of the card, in place of the lock (`.vs-login-logo`).
- **The app's layout**: `config.login_layout = 'application'` shows the
  pages inside it (default `'vue_scaffold/login'`, a page of its own that
  needs none of the app's assets). The pages set `content_for :title`. To
  keep the gem's look inside the app's layout, render its styles in the
  layout's `<head>`: `<%= render 'vue_scaffold/logins/style' %>`; or leave
  them out and style the pages' classes in the app's CSS: `.vs-login` (the
  card), `.vs-login-header`, `.vs-login-body`, `.vs-field`, `.vs-help`,
  `.vs-alert`, `.vs-notice`, `.vs-button`, `.vs-links`, `.vs-or`, `.vs-qr`,
  `.vs-key`.
- **The app's own views**: a file at the same path in the app wins over the
  gem's. `bin/rails generate vue_scaffold:login_views` copies them all
  (`--only style frame` for some) to `app/views/vue_scaffold/logins/` and
  `app/views/layouts/vue_scaffold/login.html.erb`:
  - `_style.html.erb`: the CSS (its colors are `--vs-login-*` variables);
  - `_frame.html.erb`: the card every page sits in (title, site, messages);
  - `new`, `code`, `password`, `reset`: the pages. Keep their forms' field
    names and actions; the rest (markup, wording, extra links) is the app's.

---

## Staying signed in on a device

Off until a site turns it on: set **`session_trusted_device_days`** (Settings;
0, the default, is off) to the days a remembered device may go unused, 30
say. Then, after every sign-in (a password, a one-time password, a passkey,
single sign-on, a password reset), the user is asked once
**"Stay signed in on this device?"**: by the sign-in pages
(`/login/remember`), and by the login dialog the app shows (an installed
app opens on it; a session that ended shows it too). The dialog asks the
same endpoint as JSON (the `vs-session-remember` meta tag): `GET` answers
`{ offer:, days: }` by the pages' rule (devices on, a sign-in just now and
not by a device, this browser not remembered for the user yet, not asked
yet this session), and `POST remember=1|0` answers 204.

- **Yes:** the browser gets a random token in an HttpOnly, SameSite=Lax cookie
  (`vs_device`; Secure over HTTPS) that the page's scripts can't read; the
  server keeps only its SHA-256, with the device's name (its browser,
  system and kind, as its User-Agent says: "Chrome 131 on Android 14
  (phone)", `VueScaffold::UserAgent`), where it was remembered from, and when and where it was last used
  (`VueScaffold::TrustedDevice`, `admin.trusted_devices`).
- **Not now:** nothing is kept; the question comes back at the next sign-in.

A request with no session (or one timed out) and a valid token gets a new
session, with no password or code (`VueScaffold::Authentication`; the
session's `auth` is `device`), recorded as *A remembered device signed in
(Chrome 131 on Android 14 (phone))*. That entry, like *Stayed signed in on
a device (…)*, keeps the device as its browser described it then, in the
site's default language: `meta` holds `device` (that text), `browser`,
`system`, `kind`, the `user_agent` as sent, and the `device_id`.
The login dialog, its socket's session over, tries this first
(`POST /login/resume`, the `vs-session-resume` meta tag) and only asks when
there is no remembered device.

A device stops working when it goes unused for longer than the setting, and
it is removed:

- when the user signs out on it, or the app has the browser forget it
  (`DELETE /login/remember`: 204, the session goes on);
- on a new password, a one-time password turned on or off, the user disabled
  or made immutable: every device of theirs;
- when the user signs out of every other session: every other device (this
  one stays);
- by the user (their profile lists their *Remembered devices*) or a site
  admin (any user's);
- by the daily cleanup (`VueScaffold::SessionsCleanupJob`) once expired.

Immutable (kiosk) users are never asked; a locked user, or one who must
change their password, never resumes with a device. A remembered device
skips the one-time password: that is what remembering it means, so the
page warns to choose it only on a device that is the user's own.

## Passkeys

A passkey (WebAuthn) signs a person in with their device's own check
(fingerprint, face or PIN) instead of a password and code. The device keeps
the private key; the server keeps the credential's id, its public key and
signature counter, and the device it was made on (`VueScaffold::Passkey`,
`admin.passkeys`). Nothing to configure: the site is the relying party (its
host the passkey's id, its origin the only one accepted, `site_title` the
name the device shows), with the `webauthn` gem.

**Signing in.** The sign-in pages, the login dialog and an app's own screen
show **Sign in with a passkey** where the browser can use passkeys, and the
pages' login field offers them in its autofill (`autocomplete="username
webauthn"`). Every ceremony requires the device's own check (user
verification), so a passkey is two factors by itself: signing in with one
asks no one-time code, even for a user who has one or must
(`session_mfa_required`); a password sign-in still asks it. A disabled or
locked user is refused; a kiosk (immutable) user signs in with a password
only. The trail records *Signed in with a passkey (Chrome 131 on Android 14
(phone))*: the device as its browser describes it then, fixed (`meta`:
`device`, `browser`, `system`, `kind`, `user_agent`, plus `passkey`, the
passkey's own name, and `passkey_id`).

**Adding one.** A signed-in user adds their own, once they've confirmed it's
them (signed in or confirmed in the last 10 minutes: `POST /sessions/confirm`
otherwise): the profile's **Add a passkey**, or an app's screen. Each is
named after the device it was made on; the user is emailed, and the trail
records *Passkey added (…)*. A device asked again for one it has says so.
The device's name comes from the browser's client hints where it gives them
(Chrome, Edge, Brave: Windows 11 apart from 10, macOS's version, the model,
the real brand), else from its User-Agent (`VueScaffold::UserAgent.describe(agent, hints)`;
the browser side's `deviceHints()` sends them with each passkey request). A
phone that sends a desktop's User-Agent (Brave, or Desktop site) is told by
its touch screen. Names are for people to read, never a security check.

**Confirming it's them.** Wherever a sensitive change asks *Confirm it's
you* (adding a passkey, connecting an account, a first password), a user
with a passkey can confirm with it, instead of their password or a
provider's sign-in: their own passkeys only, confirmed for the same 10
minutes (`POST /sessions/passkey_confirm_options`, then
`POST /sessions/passkey_confirm { credential }`: 200 `{ confirmed: true }`,
403 refused, 423 locked; `passkeyConfirm()` in the browser).

**A password not remembered.** Changing one's password asks the current
one, or, left empty, *Confirm it's you* another way: a passkey, or a
connected account's provider (offered to users with a password too, for
this). Confirmed in the last 10 minutes, the new password needs no current
one.

**Removing one.** The profile lists a user's passkeys (each its device and
when it was added), each removable there; Security › Passkeys lists them
too (site admins: everyone's) to remove; the user is emailed, the trail records *Passkey
removed (…)*. Removing a user removes their passkeys.

**Endpoints** (JSON, under the mount path), for an app's own screens; the
ceremony in the browser is the gem's `frontend/passkeys.js`
(`import { passkeySignIn, passkeyRegister, passkeysSupported, passkeyAutofill } from 'vue_scaffold/passkeys.js'`):

| Request | Answer |
| --- | --- |
| `POST /sessions/passkey_options` | the options for `navigator.credentials.get` |
| `POST /sessions/passkey { credential }` | 200 signed in `{ login, name, redirect }`; 403 refused (unknown, forged, expired), 406 disabled, 423 locked |
| `POST /sessions/passkey_register_options` | the options for `navigator.credentials.create`; 401 `{ confirm: true }` to confirm first; 403 nobody signed in, a simulation, a kiosk user |
| `POST /sessions/passkey_register { credential }` | 200 `{ passkeys }`; 401 confirm first; 422 `{ error }` refused |
| `POST /sessions/passkey_confirm_options` | the options for confirming it's them (their own passkeys); 404 none |
| `POST /sessions/passkey_confirm { credential }` | 200 `{ confirmed: true }`; 403 refused, 423 locked |

Passkeys need HTTPS (browsers allow `http://localhost` only) and belong to
the host they were made on: a site moved to another host needs new ones.

## Single sign-on

Users can sign in through your organization's identity provider instead of
(or as well as) a password. VueScaffold speaks **OpenID Connect**, the
standard that Microsoft Entra ID (Office 365), Google, Okta, Auth0,
Keycloak, Authentik and most other providers implement.

### Setting it up

**1. Register your app with the provider.** You get a *client ID* and a
*client secret*. Register this redirect URI (where the provider sends users
back after they sign in):

```
https://admin.example.com/admin/sessions/authorize
```

**2. Keep the secret in your credentials** (`bin/rails credentials:edit`):

```yaml
sso:
  client_id: 1a2b3c...
  client_secret: s3cr3t...
```

**3. Configure the provider** in `config/initializers/vue_scaffold.rb`:

```ruby
VueScaffold.configure do |config|
  config.sso = VueScaffold::SSO::OpenIDConnect.new(
    issuer: 'https://login.example.com',   # the provider's issuer URL
    client_id: Rails.application.credentials.sso[:client_id],
    client_secret: Rails.application.credentials.sso[:client_secret]
  )
end
```

That's all. The login dialog now shows **Connect with single sign-on**
(change the text on the Translations screen, key `security.texts.sso_connect`).
Nothing else is needed: no extra gem, and the routes come with
`vue_scaffold`.

The issuer URL for some common providers:

| Provider | `issuer:` |
| --- | --- |
| Microsoft Entra ID (Office 365), one tenant | `https://login.microsoftonline.com/<tenant id>/v2.0` |
| Google | `https://accounts.google.com` |
| Okta | `https://<your domain>.okta.com` (or `.../oauth2/default`) |
| Auth0 | `https://<your tenant>.auth0.com/` |
| Keycloak | `https://<host>/realms/<realm>` |

If you're unsure, the provider's documentation lists a "discovery document"
or "OpenID configuration" URL: the issuer is that URL without
`/.well-known/openid-configuration`.

**Several providers.** Give them by key, in the order the login dialog and
the sign-in pages list them, each with its link text (`label:`, a Symbol
translated on the Translations screen, or a String):

```ruby
config.sso = {
  microsoft: VueScaffold::SSO::OpenIDConnect.new(issuer: 'https://login.microsoftonline.com/<tenant id>/v2.0',
                                                 client_id: ..., client_secret: ...,
                                                 label: :'sso.microsoft',         # "Sign in with Microsoft"
                                                 signup: true, accept_unverified_email: true),
  google: VueScaffold::SSO::OpenIDConnect.new(issuer: 'https://accounts.google.com',
                                              client_id: ..., client_secret: ...,
                                              label: :'sso.google')
}
```

Each sign-in is checked against the provider it started with: a provider
answers for its own issuer only. An `OpenIDConnect` provider refuses a token
from another issuer; a [provider of your own](#your-own-provider) that
declares no `issuer` can't name another provider's, and signs in only the
users it linked itself. Register the same redirect URI with each
(`<mount path>/sessions/authorize`). A provider's `signup`,
`accept_unverified_email`, `link_email` and `email_claim` take over the
`sso_*` settings of the same names (which apply to providers that don't set
them): trust one company's tenant for sign-up, not a public provider. A
user may connect one account of each provider (a work and a personal one).
Without `label:`, the link reads **Connect with single sign-on**.

**Each server's own providers: `config/sso.yml`.** Servers usually differ:
a provider's test instance on staging, the real one in production. Leave
`config.sso` unset and give each server a `config/sso.yml` (not checked in;
check in a `config/sso.yml.example`, and have the deploy link the file like
`database.yml`). The gem reads it once, at the first use after boot (a
change takes a restart). No file: no single sign-on. ERB is allowed, so
secrets can stay in the credentials:

```yaml
vis:                                         # the provider's key
  issuer: https://identity.example.org
  client_id: <%= Rails.application.credentials.dig(:vis, :client_id) %>
  client_secret: <%= Rails.application.credentials.dig(:vis, :client_secret) %>
  scope: openid email                        # default: openid email profile
  redirect_uri: https://%{host}/admin/sessions/authorize   # %{host}: the request's
  label: sso.vis                             # a translation key, or the text itself
  icon: /images/sso/vis.png
  link_email: email                          # and signup, accept_unverified_email,
                                             # email_claim: this server's defaults
  keep_claims: [oid]                         # claims kept on the connected account
```

`keep_claims` keeps the named claims on the account a person signs in or
connects with (its `data["claims"]`, refreshed at each sign-in), for the
app to find the account by them: Entra ID's `oid` is the person's id in
its directory (Microsoft Graph's user id).

`config.sso_identity_used = ->(identity) { ... }` is called each time an
account signs in or is connected, after its claims are kept: the moment to
fetch what the app keeps from it (postgrid copies the person's Office 365
photo as their picture). Keep it quick, queuing a job for anything slow; an
error in it is logged and never fails the sign-in.

The settings are `OpenIDConnect.new`'s. A key it doesn't know stops the
app with the list of known ones, so a typo is caught rather than ignored.
`config.sso_file` names another file; `config.sso`, when set, is used
instead.

**A frontend of your own, stricter than the defaults.** An app with its own
client (not the gem's pages) can show only some providers, and behave more
strictly for sign-ins started from it:

```ruby
class MailController < ApplicationController
  include VueScaffold::Authentication
  vs_sso providers: %w[vis], signup: false, link_email: false
end
```

`signup`, `link_email` and `accept_unverified_email` take only `false`: a
frontend never loosens the defaults, which stay what the whole site is open
to (an account connected anywhere signs in everywhere). A provider this
server's file hasn't is not shown. In that controller, `vs_sso_providers`
gives the providers with sign-in links (back to the page signed in, or to
`failure_to:` with `?sso_error=`), and `vs_sso_link_path(key)` where
connecting an account starts. The links name the frontend; the gem keeps it
with the attempt and reads its options from the controller, never from the
request.

**An empty user's account taken over.** With `config.sso_adopt_empty_users`,
connecting an account that another, empty user holds (one a first sign-in
made and nobody gave anything: no password, other account, membership,
token, nor any row pointing at them) moves the account to the person
connecting, and deletes the empty user. `config.sso_user_empty` adds the
app's own check (`->(user) { ... }`, false keeps them), and
`config.sso_user_empty_ignore` names tables whose rows are bookkeeping.
Anything failing counts as not empty: a refusal, never a deletion.

### What happens when someone signs in

1. The login dialog opens `/admin/sessions/sso` (under the mount path) in a
   popup. The server starts the
   sign-in (a random *state*, a *nonce* and a PKCE code verifier, kept in the
   session for ten minutes) and redirects to the provider.
2. The user signs in at the provider, which sends the browser back to
   `/admin/sessions/authorize` (under the mount path) with a one-time code.
3. The server checks that the callback carries the state it started (so a
   link someone else sends you cannot sign you in as them, and a used link
   cannot be replayed), and exchanges the code for an ID token, proving the
   PKCE verifier.
4. The ID token's signature is verified against the provider's published
   keys (fetched again when the provider rotates them), and so are its
   issuer, audience (your client ID), expiry and nonce. Unsigned and
   HMAC-signed tokens are refused.
5. A user is found for the token's claims (see below), signed in, and the
   sign-in is written to the audit trail ("Login via single sign-on
   (<provider>)"; a user made by it, "New user via single sign-on
   (<provider>)"): the provider's label as it is then, in the site's
   default language, kept in the entry's meta (`provider`, with its key
   `provider_key`), so the entry reads the same if the label changes later. The popup tells the login dialog,
   which carries on where the user was.

When something goes wrong the dialog says so: the account is disabled, no
account uses this login, the user refused consent at the provider, or the
sign-in failed (an expired or forged callback, a token that doesn't check
out, the provider unreachable). The next attempt asks the provider for a
fresh login (`prompt=login`), so the user can pick another account. Details
of a failure go to `config.logger` at debug level.

The provider's endpoints come from its discovery document, so the server
needs to reach the issuer URL over HTTPS. It is fetched when someone first
uses single sign-on and cached for an hour.

### Which user signs in

A provider account is identified by its **issuer and subject** (the ID
token's `iss` and `sub`), never by its email. Each account linked to a user
is a **sign-in method** (`VueScaffold::Identity`, table `admin.identities`):
an account belongs to one user, ever, and a user has at most one per
provider (a work account and a personal one, from two providers). Single
sign-on signs in the user an account is linked to. Emails change and can be
put on an account by its organization's admins; the subject can't. (The
user's email is their primary contact address, for resets and notices:
several users may share one. The login identifies the user.)

**Linking.** Nothing links an account by itself:

- **The user connects it.** Signed in, they choose **Connect single sign-on**
  (one per provider) in their profile, sign in at the provider, and come
  back linked: they prove both identities. Connecting needs a sign-in in the
  last 10 minutes or [Confirm it's you](#confirm-its-you), so someone at an
  unlocked screen can't add their own account. The connect
  belongs to that one attempt at the provider: given up halfway, it leaves
  nothing behind (a later sign-in in that browser is a sign-in, never a
  connect). Not while simulating a user, and not for immutable users. An account
  already linked to another user is refused, and so is a second account of
  a provider the user has one of.
- **New users** (`config.sso_signup = true`, below) are created linked to the
  account they signed up with.
- **Existing users, by a column you name** (an app whose users exist before
  single sign-on): an account linked to nobody is linked to the one enabled
  user whose column holds its email and who has no account of that provider
  yet (with the email rules below); several users with that email: none.

**Disconnecting.** The user disconnects their own accounts from the profile
(**Disconnect single sign-on**), but never their last way in: they keep a
password or another account. Site admins see every user's sign-in methods
(the user's Properties) and remove any. Removing one ends the sessions
signed in with it. Every account connected or removed is audited on the
user and emailed to them.

```ruby
config.sso_link_email = :email            # or your users' own column: :office365_email
```

The email of an account is the token's **`email`** claim (case doesn't
matter), **when the provider says it is verified** (`email_verified:
true`). One marked unverified is never used; one without `email_verified`
is refused unless you accept it:

```ruby
config.sso_accept_unverified_email = true
```

Accept it only when the issuer is your organization alone (one tenant):
Microsoft Entra ID sends no `email_verified`, and an admin of any tenant can
put any email on an account, so with a multi-tenant issuer (`/common`)
another organization could be linked to your users. Claims other than
`email` (`preferred_username`, ...) carry no verification: name them only
with a single-tenant issuer too.

**Another claim.** Some providers put the address you want in another claim,
or return several (a personal address in `email`, a work address in
`office365_email`, ...). Name the claim, or several to try in order:

```ruby
config.sso_email_claim = 'office365_email'
config.sso_email_claim = %w[office365_email email]   # the first one present
```

**One-time passwords.** A user who has one gives it after single sign-on
too (the login dialog asks for it, as do the sign-in pages), unless the
provider says it asked for a second factor itself: its `amr` claim names
one (`mfa`, `hwk`, `swk`, `fpt`, `sc`, Entra ID's `ngcmfa`, ...). Not
`otp`: some providers say it for a sign-in by an emailed or texted code
alone (a real second step says `mfa` too).
So users who turned on MFA at the provider aren't asked twice, and those
who didn't give their local code. The `amr` a sign-in carried goes to
`config.logger` at debug level (to check what your provider sends: some,
like older Entra ID v2.0 tokens, send none, and then the code is asked).

**New users.** An account linked to nobody is refused, unless you allow
sign-up:

```ruby
config.sso_signup = true
```

A user created this way is linked to the account, and gets its email, a
login from the part before `@` (with a number added when taken), and the
name from the `name` (or `full_name`) claim. They have no
permissions until an admin adds them to groups. Only turn this on when the
provider admits only people you trust (one company's tenant, for example).
With a provider anyone can register with, like Google, keep it off or
decide yourself with `sso_user`.

**Your own rule.** For full control, give a lambda that returns the user to
sign in, or `nil` to refuse. It receives the verified claims and the request:

```ruby
# linked users, only from your domain
config.sso_user = ->(claims, request) {
  next nil unless claims['email'].to_s.downcase.end_with?('@example.org')
  VueScaffold::Identity.find_by(issuer: claims['iss'], subject: claims['sub'])&.user
}
```

Match by the account (`iss` and `sub`), never by an email alone. With
`sso_user` set, `sso_email_claim`, `sso_link_email` and `sso_signup` aren't
used.

### Provider options

```ruby
VueScaffold::SSO::OpenIDConnect.new(
  issuer: '...', client_id: '...', client_secret: '...',
  scope: 'openid email profile',   # the default; some providers offer only 'openid'
  redirect_uri: ->(request) { "https://#{request.host}/admin/sessions/authorize" }, # default: this host, under the mount path
  token_auth: :basic,              # :basic or :post: how the secret is sent (default: what the provider lists)
  params: { hd: 'example.org' },   # extra authorization parameters (Google: your Workspace domain)
  leeway: 60,                      # seconds of clock difference tolerated
  label: :'sso.microsoft',         # the login screens' link text (a Symbol: translated)
  icon: '/images/sso/microsoft.svg', # an image beside the label on the login screens (any URL; none by default)
  signup: nil, accept_unverified_email: nil, link_email: nil, email_claim: nil # this provider's own (nil: config.sso_*)
)
```

- **`icon`**: the provider's logo on its sign-in button, as an image URL (an
  SVG in the app's `public/` works on both the client's dialog and the sign-in
  pages). The gem ships no logos: use each provider's own, by its brand rules.
- **`scope`**: what the provider is asked for. `email` is usually needed for
  the `email` claim. Use only scopes the provider lists (`scopes_supported` in
  its discovery document); a provider that sends all its claims for `openid`
  alone may refuse others.
- **`redirect_uri`**: set it when the URL the provider must use differs from
  the one the app sees (behind a proxy that changes the host or scheme). It
  must match what you registered with the provider exactly.

### Your own provider

For a provider that doesn't speak OpenID Connect (plain OAuth 2, SAML through
a bridge, ...), set `config.sso` to any object with these two methods:

```ruby
class MySSO
  # Where the popup goes: the provider's login page. attempt carries
  # state, nonce, code_verifier, code_challenge, redirect_uri and prompt;
  # send the state (it comes back on the callback and is checked for you).
  def authorize_url(request, attempt)
    "https://login.example.com/authorize?" + {
      client_id: '...', redirect_uri: attempt.redirect_uri, state: attempt.state, response_type: 'code'
    }.to_query
  end

  # The callback's code turned into the user's claims: a Hash with at least
  # "iss" and "sub" (the account an identity links), and the email claim
  # for sign-ups. Raise VueScaffold::SSO::Error, or return nil, to refuse.
  def claims(code, request, attempt)
    # exchange the code, verify what you got, return its claims
  end

  # Optional: the redirect URI (default https://<host>/<mount path>/sessions/authorize).
  def redirect_uri(request) = "https://#{request.host}/admin/sessions/authorize"

  # Optional: the issuer its tokens carry. Declared, a sign-in whose "iss"
  # differs is refused; otherwise it signs in only the users it linked
  # itself, and never with another provider's issuer.
  def issuer = 'https://login.example.com'
end
```

Providers written for earlier versions of the gem, with
`authorize_url(request)` and `token(code, request)` (an object whose
`params['id_token']` is the JWT), still work when the token carries `iss`
and `sub` (an account with neither links to nobody). The state is added to their URL
and checked for you, and the token's expiry is checked. Its signature isn't
(it came straight from the provider's token endpoint over HTTPS), so prefer
`OpenIDConnect` when the provider supports it.

### Notes

- Signing out of the app doesn't sign the user out of the provider.
- A user can have both a password and single sign-on.
- `/admin/sessions/authorize` (under the mount path) is also reachable with
  a locale prefix (`/en/admin/sessions/authorize`). Register the one you use.
- In tests, stub the provider's discovery document, keys and token endpoint
  (WebMock, for example), or set `config.sso` to a small fake object with the
  two methods above.

---

## Integrating an app with existing users

`VueScaffold::User` is the app's user model: sign-in, password resets,
one-time passwords, single sign-on, groups and permissions all go through it.
An app that already has a `users` table moves its people into
`admin.users` once, then builds on the gem's model. It doesn't keep two user
tables linked.

The steps, in order:

1. [Migrate the existing users](#1-migrate-the-existing-users) into
   `admin.users`, and point the app's references at them.
2. [Keep the `User` name](#2-keep-the-user-name) in the app's code
   (optional).
3. [Add the app's own columns and logic](#3-add-the-apps-own-columns-and-logic)
   to `VueScaffold::User`.

### 1. Migrate the existing users

Do it in one migration, timestamped after the gem's
(`20261201040000_create_vue_scaffold_schema`), so the gem's tables exist when
it runs. The gem's ids are UUIDs, so every column that refers to a user (a
`user_id`, `author_id`, ...) changes type as well. A temporary `legacy_id`
column on `admin.users` maps each old id to the new one.

```ruby
class MoveUsersToVueScaffold < ActiveRecord::Migration[8.1]
  REFERENCES = { posts: :author_id, orders: :user_id }   # every column that refers to public.users

  def up
    add_column 'admin.users', :phone, :string            # the app's own columns that stay
    add_column 'admin.users', :legacy_id, :bigint
    add_index 'admin.users', :legacy_id, unique: true

    # login, name and email are required, and login and email are unique.
    execute <<~SQL
      INSERT INTO admin.users (legacy_id, login, name, email, password_digest, admin, enabled, phone, created_at, updated_at)
      SELECT id, COALESCE(username, email), COALESCE(full_name, email), lower(email), encrypted_password,
             is_admin, locked_at IS NULL, phone, created_at, updated_at
      FROM public.users
    SQL

    REFERENCES.each do |table, column|
      add_column table, :"#{column}_uuid", :uuid
      execute <<~SQL
        UPDATE #{table} t SET #{column}_uuid = u.id FROM admin.users u WHERE u.legacy_id = t.#{column}
      SQL
      remove_column table, column                          # drops its index and foreign key
      rename_column table, :"#{column}_uuid", column
      add_index table, column
      add_foreign_key table, 'admin.users', column: column
    end

    remove_column 'admin.users', :legacy_id
    rename_table 'public.users', 'legacy_users'           # drop it once everything checks out
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end
end
```

What to look out for:

- **Passwords.** bcrypt hashes copy straight into `password_digest`, and
  everyone signs in with the password they had. This covers
  `has_secure_password` (`password_digest`) and Devise's default
  (`encrypted_password`), but not Devise with a `pepper`. Other schemes
  (Argon2, SHA, ...) can't be copied. Leave `password_digest` empty and set
  `force_password_change`, and people use *Reset your password* at their
  first login. With [single sign-on](#single-sign-on) and
  `config.sso_link_email`, a user's first sign-in links them by email and
  needs no password at all.
- **Polymorphic references.** Rewrite the type as well as the id:
  `UPDATE notes SET owner_type = 'VueScaffold::User' WHERE owner_type = 'User'`.
- **Site admins.** `admin` is a site admin, who is never restricted. Other
  roles become groups and permissions (see [Authorization](authorization.md#authorization)),
  set up on the screens or in a seed after the move.
- **The old sign-in.** Remove the app's own authentication (Devise, a
  `SessionsController`, a `current_user` helper). Controllers that include
  the gem's request context get `current_user`, which returns the signed-in
  `VueScaffold::User`. Everyone signs in again after the switch.
- **Code that used the old model.** Move its associations and methods into
  the `UserExtensions` concern (step 3), and delete `app/models/user.rb`.

### 2. Keep the `User` name

To keep writing `User` in the app's code (`User.find`, `User.where`, ...),
set `alias_user` in `config/initializers/vue_scaffold.rb`:

```ruby
VueScaffold.configure do |config|
  config.alias_user = 'User'
end
```

The gem defines `User = VueScaffold::User` once the app's code can load, and
again after every reload in development (each reload makes a new
`VueScaffold::User`). A plain `User = VueScaffold::User` line in an
initializer fails at boot with `uninitialized constant`, because the gem's
models can't load while initializers run. If the app still has a `User` of
its own (an `app/models/user.rb`), the gem stops with an error rather than
replace it. Delete that file once its code has moved (see below).

Any of the gem's models gets a short name the same way, with
`config.aliases` (each name the app's choice; a model by its short name or
its full one; the same checks as `alias_user`):

```ruby
VueScaffold.configure do |config|
  config.aliases = { 'Group' => :group, 'Membership' => :membership, 'Audit' => 'VueScaffold::Audit' }
end
```

Pick names the app and its gems don't use already (`Session`, `Permission`,
`Language` and `Audit` are common ones): a name already defined stops the
boot with an error rather than replace it.

The alias is only a second name. Stored types stay `VueScaffold::User` (audit
entries, comments, polymorphic columns), and the screen, its URL (`/admin/users`)
and translations (`activerecord.models.user`) are the same with or without
it.

Associations still name the class in full:

```ruby
belongs_to :author, class_name: 'VueScaffold::User'
belongs_to :user, class_name: 'VueScaffold::User'   # also when the name is :user
```

Rails looks up an association's class by name and refuses one whose own name
is different, so `class_name: 'User'` (or a bare `belongs_to :user`) fails
with `Missing model class User`. Use the alias in code (`User.find`,
`User.where(...)`, `is_a?(User)`), not in association declarations.

### 3. Add the app's own columns and logic

The app adds columns to `admin.users` with ordinary migrations:

```ruby
class AddPhoneToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column 'admin.users', :phone, :string
    add_reference 'admin.users', :department, foreign_key: true   # public.departments
  end
end
```

Its own associations, validations, callbacks and methods go in a concern,
included from a `to_prepare` block (the one the initializer already has).
Override `vs_config` there to show the new columns on the Users screen. Call
`super` and add to what the gem defines rather than replacing it:

```ruby
# app/models/concerns/user_extensions.rb
module UserExtensions
  extend ActiveSupport::Concern

  included do
    belongs_to :department, optional: true
    has_many :posts, foreign_key: :author_id, inverse_of: :author
    validates :phone, format: { with: /\A\+?[\d\s-]+\z/ }, allow_blank: true
  end

  class_methods do
    def vs_config
      super.tap do |config|
        config[:list][:columns] += [ :phone, :department ]
        config[:show][:columns] += [ :phone, :department ]
        config[:create][:columns] += [ :phone, :department ]
        config[:create][:groups].first[:columns] += [ :phone, :department ]
      end
    end
  end

  def display_name = "#{name} (#{department&.name || 'no department'})"
end
```

```ruby
Rails.application.config.to_prepare do
  VueScaffold.configure do |config|
    config.alias_user = 'User'
  end
  VueScaffold::User.include UserExtensions
end
```

New columns are audited, exported and restored like the gem's own. A column
that holds a secret goes in `secrets` too
(`config[:secrets] += [ :pin_digest ]`); see
[Secrets: kept out of the trail](audit.md#secrets-kept-out-of-the-trail). Leave the
gem's columns, validations and callbacks as they are. Sign-in, the
authorization rules and the Users screen depend on them.
